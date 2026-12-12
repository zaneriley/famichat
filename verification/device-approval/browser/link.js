// DEV-07. Run against an empty test database. Copy only the virtual passkey,
// never the first browser's cookies, local trust view or MLS state.
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const base = process.argv[2] || "http://localhost:8101";

async function open(browser, credential) {
  const context = await browser.newContext({ viewport: { width: 390, height: 760 } });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);
  const cdp = await context.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: "internal", hasResidentKey: true,
      hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  });
  if (credential) await cdp.send("WebAuthn.addCredential", { authenticatorId, credential });
  return { page, credentials: () => cdp.send("WebAuthn.getCredentials", { authenticatorId }) };
}

async function scan(from, to) {
  const png = await from.locator("#device-link canvas").evaluate(async (canvas) =>
    Array.from(new Uint8Array(await (await new Promise(r => canvas.toBlob(r))).arrayBuffer())));
  await to.locator("#device-link input").setInputFiles({
    name: "scan.png", mimeType: "image/png", buffer: Buffer.from(png),
  });
  await to.waitForFunction(() => document.querySelector("[data-link-code]").value.length > 0);
  await to.click("[data-link-submit]");
}

async function send(page, text) {
  await page.fill("#message-input", text);
  await page.click("#send-message-button");
  await page.locator("#messages-list").getByText(text, { exact: true }).waitFor();
}

async function check(browser) {
  const { page: first, credentials } = await open(browser);
  await first.goto(base, { waitUntil: "networkidle" });
  await first.locator("input[type=text]").nth(0).fill("Mum");
  await first.locator("input[type=text]").nth(1).fill("The Rileys");
  await first.locator("form button").first().click();
  await first.getByRole("button", { name: /passkey/i }).click();
  await first.getByRole("button", { name: /invite/i }).click();
  const invite = (await first.locator("input[type=text]").first().inputValue()).replace(/^https?:\/\/[^/]+/, base);
  await first.goto(base + "/en", { waitUntil: "networkidle" });
  const { page: peer } = await open(browser);
  await peer.goto(invite, { waitUntil: "networkidle" });
  await peer.locator("#username").fill("Grandpa");
  await peer.locator("form button").first().click();
  await peer.getByRole("button", { name: /passkey/i }).click();
  await peer.waitForSelector("#message-input");
  await peer.goto(base + "/en", { waitUntil: "networkidle" });
  await first.reload({ waitUntil: "networkidle" });
  await send(first, "Before linking");
  await peer.locator("#messages-list").getByText("Before linking").waitFor();
  const { page: next } = await open(browser, (await credentials()).credentials[0]);
  await next.goto(base + "/en/login", { waitUntil: "networkidle" });
  const refusal = next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 409);
  await next.click("#passkey-login-btn");
  assert.equal((await (await refusal).json()).error.code, "approval_required");
  await next.waitForSelector("#device-link[open]");
  console.log("ok   signed in, waiting for device approval");
  await first.click(".ac-chat-details-trigger");
  await first.click("#link-device");
  await scan(next, first);
  await first.waitForSelector('[data-link-step="response"]:visible');
  const accepted = next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 201);
  await scan(first, next);
  await accepted;
  await next.waitForSelector("#device-link[open]", { state: "detached" });
  console.log("ok   both QR codes scanned and the server verified the signature");
  // Approval authorizes the next group commit. The new browser's first
  // successful send proves that the group has actually admitted it.
  await next.waitForSelector("#link-waiting", { state: "hidden" });
  await send(next, "Joined");
  await peer.locator("#messages-list").getByText("Joined", { exact: true }).waitFor();
  await send(peer, "After linking");
  await next.locator("#messages-list").getByText("After linking").waitFor();
  assert.equal(await next.locator("#messages-list").getByText("Before linking").count(), 0);
  await next.reload({ waitUntil: "networkidle" });
  await send(next, "From my new device");
  await peer.locator("#messages-list").getByText("From my new device").waitFor();
  await first.locator("#messages-list").getByText("From my new device").waitFor();
  console.log("ok   new messages only, three browsers agree after restart");
}

(async () => {
  const browser = await chromium.launch();
  try { await check(browser); } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
