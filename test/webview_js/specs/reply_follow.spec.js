import { test, expect } from '@playwright/test';

// The optimistic send and stream use append/update. On completion, a durable
// transcript with newly materialized history takes ChatMessageSync's
// setMessages(..., true) branch rather than the incremental append branch.
const STREAMING_ID = '__streaming__';
const INSET = 60;
const REPLY = Array.from({ length: 24 }, (_, i) =>
  `Paragraph ${i + 1}. A reply with enough text to occupy several screens. `.repeat(5),
).join('\n\n');

async function streamReply(page) {
  await page.setViewportSize({ width: 640, height: 560 });
  await page.goto('/assets/chat_webview/index.html');
  await page.waitForFunction(() => !!window.bridge);
  await page.evaluate(async ({ streamingId, inset }) => {
    const b = window.bridge;
    window.makeMessage = (id, role, text, extra = {}) => ({
      id, role, text, timestamp: 1767225600000,
      isUser: role === 'user', isAssistant: role === 'assistant', isSystem: false,
      displayName: role === 'user' ? 'You' : 'Alice',
      isGenerating: false, isPostGenRunning: false, ...extra,
    });
    const history = Array.from({ length: 45 }, (_, i) => window.makeMessage(
      `m${i}`, i % 2 ? 'user' : 'assistant',
      `Message ${i}. ` + 'Earlier conversation. '.repeat((i % 5 + 1) * 8),
    ));
    const user = window.makeMessage('question', 'user', 'What happens next?');
    window.sentMessages = [...history, user];
    b.setMessages(JSON.stringify(history));
    b.setBottomPadding(inset, b.virtualList.container.clientHeight);
    await b.scrollToBottom();

    b.setSendPending(true);
    b.requestScrollToBottomOnAppend();
    b.appendMessages(JSON.stringify([user]));
    b.appendMessage(JSON.stringify(window.makeMessage(streamingId, 'assistant', '', {
      isTyping: true, isSendPending: true,
    })));
    b.setGenerating(true);
    b.setSendPending(false);
  }, { streamingId: STREAMING_ID, inset: INSET });
  await streamChunk(page, REPLY.slice(0, 160));
  await streamChunk(page, REPLY);
}

async function streamChunk(page, text) {
  await page.evaluate(({ id, text }) => window.bridge.updateMessage(JSON.stringify(
    window.makeMessage(id, 'assistant', text, { isTyping: true, isGenerating: true }),
  )), { id: STREAMING_ID, text });
  await page.waitForFunction(({ id, text }) =>
    window.bridge.virtualList.itemMap.get(id)?.el.dataset.rawText === text,
  { id: STREAMING_ID, text });
}

async function publishReply(page, replaceBatch) {
  await page.evaluate((id) => {
    // Dispatcher runs the busy falling edge before the queued durable diff.
    const b = window.bridge;
    b.setGenerating(false);
    b.setLastMessage('reply');
    b.removeMessage(id);
  }, STREAMING_ID);
  const landing = await page.evaluate(({ text, replaceBatch }) => {
    const b = window.bridge;
    const saved = window.makeMessage('reply', 'assistant', text, { isLast: true, tokens: 1234 });
    if (replaceBatch) b.setMessages(JSON.stringify([...window.sentMessages, saved]), true);
    else b.appendMessages(JSON.stringify([saved]));
    b.setLastMessage('reply');
    b.retireTypingPlaceholder(); // idle presentation reconciliation
    const c = b.virtualList.container;
    const last = c.querySelector('[data-message-id="reply"]');
    return {
      distance: c.scrollHeight - c.clientHeight - c.scrollTop,
      replyBottom: last && last.offsetTop - c.offsetTop + last.offsetHeight - c.scrollTop - c.clientHeight,
    };
  }, { text: REPLY, replaceBatch });
  await page.waitForFunction((id) => {
    const list = window.bridge.virtualList;
    return !list.hasMessage(id) && !list.isProgrammaticScrolling;
  }, STREAMING_ID, { timeout: 3500 });
  return landing;
}

const position = (page) => page.evaluate(() => {
  const list = window.bridge.virtualList;
  const c = list.container;
  return {
    distance: c.scrollHeight - c.clientHeight - c.scrollTop,
    following: list.followsBottom,
    anchor: list.captureAnchor({ messagesOnly: true }),
  };
});

for (const replaceBatch of [true, false]) {
  const path = replaceBatch ? 'durable batch replacement' : 'incremental durable append';
  test(`a parked reader stays on the reply through ${path}`, async ({ page }) => {
    await streamReply(page);
    expect(await position(page)).toMatchObject({ distance: 0, following: true });

    const landing = await publishReply(page, replaceBatch);
    const after = await position(page);
    expect.soft(after, 'after the reply settles').toMatchObject({ distance: 0, following: true });
    expect.soft(landing.distance, 'on the frame the durable reply lands').toBeLessThanOrEqual(1);
    expect(landing.replyBottom, 'the durable reply ends above the composer').toBeCloseTo(-INSET, 0);
  });

  test(`a reader inside a long reply keeps their place through ${path}`, async ({ page }) => {
    await streamReply(page);
    await page.mouse.move(320, 280);
    await page.mouse.wheel(0, -3200);
    await page.waitForFunction((id) => {
      const list = window.bridge.virtualList;
      return !list.followsBottom && list.captureAnchor({ messagesOnly: true })?.id === id;
    }, STREAMING_ID, { timeout: 3500 });
    const before = await position(page);

    await publishReply(page, replaceBatch);
    const after = await position(page);
    expect(after.following).toBe(false);
    expect(after.anchor?.id).toBe('reply');
    expect(Math.abs(after.anchor.offset - before.anchor.offset)).toBeLessThan(4);
  });
}

test('a durable batch preserves a reader above the reply; explicit navigation still works', async ({ page }) => {
  await streamReply(page);
  await page.mouse.move(320, 280);
  // The real WebView wheel handler scales pixel deltas by 0.3. Scroll back
  // through the long streamed reply and into the earlier conversation.
  await page.mouse.wheel(0, -14000);
  await page.waitForFunction(() => {
    const list = window.bridge.virtualList;
    return !list.followsBottom && /^m\d+$/.test(list.captureAnchor({ messagesOnly: true })?.id);
  }, null, { timeout: 3500 });
  const before = await position(page);
  await streamChunk(page, `${REPLY}\n\nMore streamed text.`);
  await publishReply(page, true);
  const after = await position(page);
  expect(after.following).toBe(false);
  expect(after.anchor?.id).toBe(before.anchor.id);
  expect(Math.abs(after.anchor.offset - before.anchor.offset)).toBeLessThan(4);

  await page.evaluate(() => window.bridge.scrollToMessage('m10', true));
  const target = page.locator('[data-message-id="m10"].message-flash-highlight');
  await expect(target).toBeInViewport();
});
