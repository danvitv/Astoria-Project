// The input bar and the keyboard change the list's bottom inset, and the page
// answers with a short glide of scrollTop. A glide aimed at an offset computed
// from the content height *at the call* is wrong whenever the content is still
// moving — and it always is at a send (the reply streaming in) and where a
// reply finishes (the typing bubble collapsing under the message that replaces
// it). The list was then left a reply behind, with its follow switched off.
//
// These drive the real bridge because the failure is a timing one between two
// writers of scrollTop: the glide and the list's own bottom follow.
import { test, expect } from '@playwright/test';

const PAGE = '/assets/chat_webview/index.html';
const INSET = 60;
const REPLY = 'the reply keeps going '.repeat(260);

async function boot(page) {
  await page.goto(PAGE);
  await page.waitForFunction(() => !!window.bridge);
  await page.evaluate(() => {
    window.__M = (id, role, text, extra = {}) =>
      JSON.stringify({
        id,
        role,
        text,
        timestamp: 1767225600000,
        isUser: role === 'user',
        isAssistant: role !== 'user',
        isSystem: false,
        displayName: role === 'user' ? 'You' : 'Alice',
        isError: false,
        isHidden: false,
        isGenerating: false,
        isPostGenRunning: false,
        ...extra,
      });
    const msgs = [];
    for (let i = 0; i < 80; i++) {
      msgs.push(JSON.parse(window.__M(
        'm' + i,
        i % 2 ? 'user' : 'assistant',
        'message number ' + i + ' ' + 'lorem ipsum '.repeat(40),
      )));
    }
    window.bridge.setMessages(JSON.stringify(msgs));
  });
  await page.waitForFunction(() => {
    const c = window.bridge?.virtualList?.container;
    return !!c && window.bridge.virtualList.items.length > 0;
  });
  await page.evaluate((inset) => {
    const c = window.bridge.virtualList.container;
    window.bridge.setBottomPadding(inset, c.clientHeight);
  }, INSET);
  await page.waitForTimeout(400);
}

/// A send: the bubble, the typing placeholder, then ~900ms of streamed text.
/// [insetAtSend] is the inset change Flutter pushes with the send (the
/// composer gives a multi-line draft or an attachment preview back).
async function send(page, { insetAtSend = 0 }) {
  await page.evaluate(([inset, change, reply]) => {
    const c = window.bridge.virtualList.container;
    if (change) window.bridge.setBottomPadding(inset + change, c.clientHeight);
    window.bridge.requestScrollToBottomOnAppend();
    window.bridge.appendMessages(
      JSON.stringify([JSON.parse(window.__M('u1', 'user', 'the question'))]),
    );
    setTimeout(() => window.bridge.appendMessage(
      window.__M('__streaming__', 'assistant', '', { isTyping: true }),
    ), 40);
    for (let i = 1; i <= 18; i++) {
      setTimeout(() => window.bridge.updateMessage(
        window.__M('__streaming__', 'assistant', reply.slice(0, i * 300), { isTyping: true }),
      ), 100 + i * 50);
    }
  }, [INSET, insetAtSend, REPLY]);
  await page.waitForTimeout(2200);
}

/// The run settles while another inset change arrives [finishDelay] ms after
/// the bubble starts leaving.
async function finish(page, finishDelay) {
  await page.evaluate(([delay, inset, reply]) => {
    const c = window.bridge.virtualList.container;
    window.bridge.removeMessage('__streaming__');
    window.bridge.appendMessages(
      JSON.stringify([JSON.parse(window.__M('a2', 'assistant', reply))]),
    );
    if (delay >= 0) {
      setTimeout(() => window.bridge.setBottomPadding(inset + 24, c.clientHeight), delay);
    }
  }, [finishDelay, INSET, REPLY]);
  await page.waitForTimeout(2000);
}

/// How far the viewport top sits above the newest message's end, and whether
/// the list still follows.
const shape = (page) => page.evaluate(() => {
  const vl = window.bridge.virtualList;
  const c = vl.container;
  return {
    distance: Math.round(c.scrollHeight - c.scrollTop - c.clientHeight),
    pinned: vl._pinnedToBottom,
    scrollTop: Math.round(c.scrollTop),
  };
});

test('an inset change at send keeps the list on the streaming reply', async ({
  page,
}) => {
  await boot(page);
  await send(page, { insetAtSend: 24 });
  const streamed = await shape(page);
  expect(streamed.distance, 'the reply streamed in below the fold').toBe(0);
  expect(streamed.pinned, 'the glide was read as the reader leaving').toBe(true);

  await finish(page, 60);
  const after = await shape(page);
  expect(after.distance).toBe(0);
  expect(after.pinned).toBe(true);
});

test('the keyboard falling at a send keeps the list on the reply', async ({
  page,
}) => {
  await boot(page);
  await send(page, { insetAtSend: -24 });
  const streamed = await shape(page);
  expect(streamed.distance).toBe(0);
  expect(streamed.pinned).toBe(true);
});

test('a reader who takes the wheel mid-glide is left alone', async ({ page }) => {
  await boot(page);
  // A keyboard-sized inset: half its glide is still ahead when the reader
  // takes over, so a glide that kept writing would move the list by >100px.
  await page.evaluate((inset) => {
    const c = window.bridge.virtualList.container;
    window.bridge.setBottomPadding(inset + 300, c.clientHeight);
    setTimeout(() => c.dispatchEvent(new WheelEvent('wheel', { deltaY: -40, bubbles: true })), 60);
  }, INSET);
  await page.waitForTimeout(90);
  const taken = await shape(page);
  await page.waitForTimeout(250);
  const settled = await shape(page);
  expect(Math.abs(settled.scrollTop - taken.scrollTop),
      'the glide kept writing after the reader').toBeLessThan(2);
  // The synthetic wheel moved nothing, so there was nothing to detach from:
  // the follow stays on exactly as before the gesture.
  expect(settled.pinned).toBe(true);
});

test('a stale at-bottom flag does not drag a left-behind list to the end', async ({
  page,
}) => {
  await boot(page);
  // The flag the inset reconciler trusts only moves on a scroll event. Switch
  // the follow off without one — the state the glide used to leave behind —
  // and let a reply arrive above the parked viewport.
  await page.evaluate((reply) => {
    const vl = window.bridge.virtualList;
    vl._pinnedToBottom = false;
    window.bridge.appendMessages(
      JSON.stringify([JSON.parse(window.__M('u1', 'user', 'the question'))]),
    );
    window.bridge.appendMessage(
      window.__M('__streaming__', 'assistant', '', { isTyping: true }),
    );
    window.bridge.updateMessage(
      window.__M('__streaming__', 'assistant', reply, { isTyping: true }),
    );
  }, REPLY);
  await page.waitForTimeout(500);
  const before = await shape(page);
  expect(before.distance).toBeGreaterThan(500);

  await page.evaluate((inset) => {
    const c = window.bridge.virtualList.container;
    window.bridge.setBottomPadding(inset + 24, c.clientHeight);
  }, INSET);
  await page.waitForTimeout(900);
  const after = await shape(page);
  // Only the inset moves the list; it does not aim at the end.
  expect(Math.abs(after.scrollTop - before.scrollTop - 24)).toBeLessThan(3);
  expect(after.distance).toBeGreaterThan(500);
  expect(after.pinned).toBe(false);
});

test('a reader who scrolled up is not pulled down by an inset change', async ({
  page,
}) => {
  await boot(page);
  await page.evaluate(() => { window.bridge.virtualList.container.scrollTop -= 400; });
  await page.waitForTimeout(300);
  const before = await shape(page);
  expect(before.pinned).toBe(false);

  await page.evaluate((inset) => {
    const c = window.bridge.virtualList.container;
    window.bridge.setBottomPadding(inset + 24, c.clientHeight);
  }, INSET);
  await page.waitForTimeout(900);
  const after = await shape(page);
  expect(Math.abs(after.scrollTop - before.scrollTop - 24)).toBeLessThan(3);
});
