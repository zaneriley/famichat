// Use the disposable CI browser database and the same virtual passkey
// throughout. The restart commands keep both the DB and signing keys.
const assert = require("node:assert/strict");
const { execFile } = require("node:child_process");
const { promisify } = require("node:util");
const { setTimeout: delay } = require("node:timers/promises");
const { chromium } = require("playwright");
const open = require("../../device-approval/browser/passkey");

const base = process.argv[2];
const chat = '#kitchen-table-chat[data-entry="ready"][data-channel-state="joined"]';
async function restart(page, arg) {
  const socket = page.waitForEvent("websocket", {
    predicate: ws => ws.url().includes("/live/websocket"),
    timeout: 60000,
  });
  await Promise.all([socket, promisify(execFile)(process.env.RESET, [arg])]);
  await page.waitForSelector(".phx-connected", { state: "attached" });
}

async function verify(browser) {
  const { page, readPasskey } = await open(browser);
  const context = page.context();
  await page.goto(base, { waitUntil: "networkidle" });
  await page.locator("input[type=text]").nth(0).fill("Scout");
  await page.locator("input[type=text]").nth(1).fill("Family");
  await page.locator("form button").first().click();
  await page.getByRole("button", { name: /passkey/i }).click();
  await page.getByRole("button", { name: /invite/i }).waitFor();
  await page.goto(base + "/en/");
  await page.waitForSelector(chat);
  const device = await page.locator(chat).getAttribute("data-device-id");
  await restart(page, "--age-access");
  await page.waitForSelector(chat);
  await page.goto(base + "/en/logout");
  await page.click("#passkey-login-btn");
  await page.waitForSelector(chat);
  assert.equal(await page.locator(chat).getAttribute("data-device-id"), device);
  const count = (await readPasskey()).signCount;
  console.log("ok   fresh restart and same passkey on the same device");

  const peer = await context.newPage();
  await peer.goto(base + "/ja/");
  await peer.waitForSelector(chat);
  await page.fill("#message-input", "First tab");
  await peer.fill("#message-input", "二つ目");
  // Only the fixture server issues access with twelve seconds remaining.
  await delay(13000);
  const copy = await browser.newContext();
  await copy.addCookies(await context.cookies());
  const installed = await copy.newPage();
  let renewals = 0;
  installed.on("request", r => { if (r.url().endsWith("/session/resume")) renewals++; });
  const visit = await installed.goto(base + "/en/");
  assert.ok((await visit.text()).includes('id="session-resume"'), "the server rendered only the recovery screen");
  await installed.waitForSelector("#link-passkey");
  assert.equal(await installed.locator("#message-input:visible").count(), 0);
  assert.equal(renewals, 0);
  await copy.close();
  console.log("ok   expired cookie without device keys leaves the original session intact");

  let prompts = 0;
  const responses = [];
  context.on("request", r => {
    if (/\/login$|\/passkeys\//.test(r.url())) prompts++;
  });
  context.on("response", r => {
    if (r.url().endsWith("/session/resume")) responses.push(r.status());
  });
  const resumed = context.waitForEvent("response", r => r.url().endsWith("/session/resume"));
  await Promise.all([restart(page, "--keep-data"), resumed]);
  for (const [tab, language, draft] of [[page, "en", "First tab"], [peer, "ja", "二つ目"]]) {
    await tab.waitForFunction(([selector, text]) =>
      document.querySelector(selector)?.querySelector("#message-input")?.value === text, [chat, draft]);
    assert.equal(new URL(tab.url()).pathname, "/" + language + "/");
    assert.equal(await tab.locator(chat).getAttribute("data-device-id"), device);
  }
  assert.equal(prompts, 0);
  assert.equal((await readPasskey()).signCount, count);
  assert.ok(responses.length >= 1 && responses.length <= 2);
  assert.ok(responses.every(status => status === 204));
  console.log("ok   two tabs resume with separate drafts, no sign-in, no new device");

  await page.goto(base + "/en/logout");
  await page.waitForSelector("#passkey-login-btn");
  await peer.waitForSelector("#passkey-login-btn");
  for (const tab of [page, peer]) {
    await tab.waitForFunction(() =>
      !Object.keys(sessionStorage).some(key => key.startsWith("famichat:draft:")));
  }
  // The tab that navigated to logout has a chat history entry. The
  // peer was redirected in place and may have only about:blank behind it.
  await page.goBack();
  await page.waitForSelector("#passkey-login-btn");
  assert.equal(await page.locator("#message-input").count(), 0);
  console.log("ok   sign-out wins across tabs and history navigation");
}

(async () => {
  const browser = await chromium.launch();
  try { await verify(browser); } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
