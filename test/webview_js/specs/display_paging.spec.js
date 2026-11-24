import { test, expect } from '@playwright/test';

test('prepend keeps the reading anchor and reveals already-selected older IDs', async ({ page }) => {
  await page.setViewportSize({ width: 420, height: 720 });
  await page.goto('/assets/chat_webview/index.html');
  await page.waitForFunction(() => !!window.bridge);
  await page.evaluate(() => {
    window.__rows = Array.from({ length: 60 }, (_, i) => ({
      id: `row-${i}`, role: 'user', text: 'A line of history. '.repeat(20),
      isUser: true, timestamp: 1767225600000, messageIndex: i,
    }));
    window.bridge.setMessages(JSON.stringify(window.__rows.slice(40)));
  });
  await page.waitForTimeout(300);
  const result = await page.evaluate(() => {
    const bridge = window.bridge;
    bridge.setSelectionMode(true);
    bridge.renderer.selectionManager.selectOnly('row-45');
    bridge.selectMessagesAbove(window.__rows.map((row) => row.id));
    const selectedCount = bridge.renderer.selectionManager.getSelectedIds().length;
    const anchor = bridge.virtualList.captureAnchor({ messagesOnly: true });
    bridge.prependMessages(JSON.stringify(window.__rows.slice(20, 40)));
    const restored = bridge.virtualList.itemMap.get(anchor.id).el;
    return {
      selectedCount,
      restoredOffset: restored.getBoundingClientRect().top - bridge.virtualList.container.getBoundingClientRect().top,
      oldOffset: anchor.offset,
      index: bridge.virtualList.itemMap.get('row-20').el.dataset.messageIndex,
      selected: bridge.virtualList.itemMap.get('row-20').el.classList.contains('selected'),
      dateCount: bridge.virtualList.items.filter((item) => item.el.dataset.dateSeparator).length,
    };
  });
  expect(result.selectedCount).toBe(46);
  expect(result.index).toBe('20');
  expect(result.selected).toBe(true);
  expect(result.dateCount).toBe(1);
  expect(Math.abs(result.restoredOffset - result.oldOffset)).toBeLessThan(4);
});

test('a short non-scrolling page requests older rows on upward wheel intent', async ({ page }) => {
  await page.goto('/assets/chat_webview/index.html');
  await page.waitForFunction(() => !!window.bridge);
  const count = await page.evaluate(() => {
    const bridge = window.bridge;
    let requests = 0;
    bridge._sendToFlutter = (name) => { if (name === 'onLoadMore') requests++; };
    const scroller = bridge.virtualList.container;
    scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: 20 }));
    scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -60 }));
    scroller.dispatchEvent(new WheelEvent('wheel', { deltaY: -60 }));
    return requests;
  });
  expect(count).toBe(1);
});
