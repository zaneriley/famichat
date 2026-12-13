// Real app, real HTTP responses. The first successful reply is withheld,
// then the duplicate acknowledgement is the only one seen by the sender.
const assert = require("node:assert/strict");
const interruptReceive = require("./interrupt");

function faults() {
  const send = window.fetch.bind(window);
  window.fetch = async (url, options) => {
    if (options?.method === "POST" && typeof url === "string") {
      if (window.holdFiles && url.endsWith("/blobs")) {
        window.reservationPaused = true;
        return new Promise(() => {}); // the reload drops this page
      }
      if (window.repeatPost && url.endsWith("/messages") &&
          JSON.parse(options.body).kind === "application") {
        window.repeatPost = false;
        const first = await send(url, options);
        const retry = await send(url, options);
        const original = (await first.json()).data?.payload;
        const repeated = (await retry.clone().json()).data?.payload;
        window.replies = [first.status, retry.status,
          original?.client_message_id === JSON.parse(options.body).client_message_id,
          !!original?.message_id && original.message_id === repeated?.message_id];
        return retry;
      }
    }
    return send(url, options);
  };
}

function compare(stored, visible, texts) {
  assert.ok(texts.length > 0);
  assert.equal(stored.length, texts.length);
  assert.ok(stored.every(row => row.id && Number.isSafeInteger(row.seq)));
  assert.equal(new Set(stored.map(row => row.id)).size, texts.length);
  assert.deepEqual(visible, stored.map((row, i) => ({ ...row, text: texts[i] })));
}

// UX-14. A short viewport leaves the buttons on the last line of the draft.
// Check the mounted LiveView and the actual field sizing in both engines.
async function checkComposer(page) {
  const original = page.viewportSize();
  const size = { width: 375, height: 354 };
  const measure = () => page.evaluate(() => {
    const rect = selector => document.querySelector(selector).getBoundingClientRect();
    const area = rect(".ac-input-area");
    return {
      edges: [area.left, innerWidth - area.right, innerHeight - area.bottom],
      buttons: [rect("#attach-button").bottom, rect("#send-message-button").bottom],
      solid: getComputedStyle(document.querySelector(".ac-input-area")).backgroundColor !== "rgba(0, 0, 0, 0)",
    };
  });
  await page.setViewportSize(size);
  await page.waitForFunction(() => Math.abs(document.querySelector(".ac-chat").clientHeight - innerHeight) <= 1);
  await page.fill("#message-input", "One");
  const single = await measure();
  await page.fill("#message-input", "One\nTwo\nThree");
  const multi = await measure();
  for (const row of [single, multi]) {
    assert.ok(row.solid && row.edges.every(gap => Math.abs(gap) <= 1), "composer meets the viewport edges");
    assert.ok(row.buttons.every(bottom => bottom > 0 && bottom <= size.height), "controls stay visible");
  }
  assert.deepEqual(multi.buttons, single.buttons, "typing more lines must not move the controls");
  await page.fill("#message-input", "");
  await page.setViewportSize(original);
}

async function run(a, b, sql, checkDelivery) {
  await a.addInitScript(faults);
  await a.reload({ waitUntil: "networkidle" });
  for (const page of [a, b]) {
    await page.locator(".phx-connected").first().waitFor({ state: "attached" });
  }
  const send = async (page, text, peer) => {
    await page.fill("#message-input", text);
    await page.click("#send-message-button");
    if (peer) await peer.locator("#messages-list").getByText(text, { exact: true }).waitFor();
  };
  await checkComposer(a);
  await send(a, "hi from ann", b);
  await send(b, "hi from ben", a);
  await a.evaluate(() => { window.repeatPost = true; });
  await send(a, "one reply", b);
  await a.waitForFunction(() => !!window.replies);
  assert.deepEqual(await a.evaluate(() => window.replies), [201, 200, true, true]);
  console.log("ok   repeated POST acknowledged the same message");

  await b.evaluate(interruptReceive);
  await send(a, "across a restart");
  await b.waitForFunction(() => window.receiveAborted === true);
  await b.reload({ waitUntil: "networkidle" });
  await b.locator("#messages-list").getByText("across a restart", { exact: true }).waitFor();
  console.log("ok   recovered the interrupted receive");

  await checkDelivery(a, b);
  const texts = ["hi from ann", "hi from ben", "one reply", "across a restart",
    "the file first", "then this text", "small text after refusal"];
  const stored = JSON.parse(sql("select json_agg(json_build_object('seq',message_seq,'id',client_message_id) order by message_seq) from messages where kind='application'"));
  for (const page of [a, b]) {
    await page.reload({ waitUntil: "networkidle" });
    const slots = page.locator("#messages-list [data-encrypted-seq]");
    await slots.filter({ hasText: texts.at(-1) }).waitFor();
    await page.waitForFunction(() => [...document.querySelectorAll("#messages-list [data-encrypted-seq]")]
      .every(s => s.textContent.trim().length > 0));
    const visible = await slots.evaluateAll(nodes => nodes.map(slot => ({
      seq: Number(slot.dataset.encryptedSeq),
      id: slot.closest("[data-client-id]")?.dataset.clientId,
      text: (slot.querySelector(".ac-attachment-caption") ?? slot).textContent.trim(),
    })));
    compare(stored, visible, texts);
    assert.equal(await page.locator("#outbox [data-client-id]").count(), 0);
  }
  console.log("ok   both reloaded histories match all seven stored rows");
}

module.exports = { run, faults };
if (require.main === module) {
  const rows = [{ seq: 1, id: "a" }, { seq: 2, id: "b" }];
  const view = rows.map(row => ({ ...row, text: row.id }));
  const texts = ["a", "b"];
  compare(rows, view, texts);
  for (const broken of [[view[0]], [view[0], view[0]], [...view].reverse()]) {
    assert.throws(() => compare(rows, broken, texts), assert.AssertionError);
  }
  console.log("ok   rejected missing, duplicate and reordered rows");
}
