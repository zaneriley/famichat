// These are observations outside the page. A painted bubble alone cannot
// prove what the channel committed, nor can an ACK prove presentation.
const assert = require("node:assert/strict");

module.exports = async function positions(page, sql) {
  const [chat, person, device] = await page.locator('[phx-hook="MessageChannel"]').evaluate(el =>
    [el.dataset.conversationId, el.dataset.userId, el.dataset.deviceId]);
  for (const id of [chat, person, device]) assert.match(id, /^[0-9a-f-]{36}$/i);
  const read = () => JSON.parse(sql(`select json_build_object(
    'read', r.last_acked_seq, 'delivered', coalesce(d.delivered_seq,0),
    'latest', (select max(message_seq) from messages where conversation_id=r.conversation_id and kind='application'))
    from user_read_cursors r left join device_deliveries d
    on d.conversation_id=r.conversation_id and d.device_id='${device}' and d.user_id=r.user_id
    where r.conversation_id='${chat}' and r.user_id='${person}'`));
  const wait = async (field, expected) => {
    const until = Date.now() + 10000;
    let current;
    do {
      current = read();
      if (current[field] === expected) return current;
      await page.waitForTimeout(100);
    } while (Date.now() < until);
    assert.equal(current[field], expected, `${field} stalled at ${JSON.stringify(current)}`);
  };
  return {
    async pauseDownloadsOnReload() {
      await page.addInitScript(() => {
        const fetch = window.fetch.bind(window);
        const gate = new Promise(resolve => { window.releaseDownload = resolve; });
        window.fetch = async (url, init) => {
          if (window.holdDownload && /\/blobs\/[^/]+\/segments\//.test(String(url))) {
            window.waitingForDownload = true;
            await gate;
          }
          return fetch(url, init);
        };
      });
    },
    async hide() {
      await page.evaluate(() => {
        Object.defineProperty(document, "visibilityState", { configurable: true, value: "hidden" });
        document.dispatchEvent(new Event("visibilitychange"));
      });
    },
    async deliveredInBackground() {
      const { latest } = read();
      assert.ok(latest > 0);
      await wait("delivered", latest);
      assert.equal(read().read, 0);
      await page.bringToFront();
      await page.evaluate(() => {
        delete document.visibilityState;
        document.dispatchEvent(new Event("visibilitychange"));
      });
      await page.click("#message-input");
      await wait("read", latest);
      console.log("ok   the background receiver confirmed delivery and read only after presentation");
    },
    async markBehindDialog() {
      const { latest } = read();
      await wait("delivered", latest);
      await page.locator("#chat-mark-read").waitFor();
      assert.equal(read().read, 0);
      await page.click("#chat-mark-read");
      await wait("read", latest);
      console.log("ok   a covered chat stayed unread until explicit marking");
    },
    async holdOriginal(send) {
      const before = read().delivered;
      await page.evaluate(() => { window.holdDownload = true; });
      try {
        await send();
        assert.ok(await page.evaluate(() => window.waitingForDownload), "the original was never requested");
        const {latest} = read();
        assert.ok(latest > before + 1);
        // A later presented row proves the receive loop has crossed the
        // file. No successful durable confirmation may cross it yet.
        await page.bringToFront();
        await page.click("#message-input");
        await wait("read", latest);
        assert.equal(read().delivered, before);
      } finally {
        await page.evaluate(() => window.releaseDownload());
      }
      await wait("delivered", read().latest);
      console.log("ok   delivery waited for the original despite later text and reading");
    },
    async caughtUp() {
      const { latest } = read();
      await wait("delivered", latest);
    },
  };
};
