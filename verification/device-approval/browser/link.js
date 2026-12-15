// DEV-07. Run against an empty test database. Copy only the virtual passkey,
// never the first browser's cookies, local trust view or MLS state.
const { readFile } = require("node:fs/promises");
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const checkHomeScreen = require("./home-screen");
const base = process.argv[2] || "http://localhost:8101";

async function open(browser, passkey) {
  const context = await browser.newContext({ viewport: { width: 390, height: 760 } });
  const page = await context.newPage();
  page.setDefaultTimeout(30000);
  const cdp = await context.newCDPSession(page);
  await cdp.send("WebAuthn.enable");
  const { authenticatorId } = await cdp.send("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: "internal", hasResidentKey: true,
      hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  });
  if (passkey) await cdp.send("WebAuthn.addCredential", { authenticatorId, credential: passkey });
  async function readPasskey() {
    const { credentials } = await cdp.send("WebAuthn.getCredentials", { authenticatorId });
    assert.equal(credentials.length, 1);
    return credentials[0];
  }
  return { page, readPasskey };
}

// A valid code can occupy only part of a phone photo. Exercise the actual
// signed payload with surrounding pixels, rotation and JPEG compression.
async function photograph(from, to) {
  const jpg = await from.locator("#device-link canvas").evaluate(async code => {
    const photo = document.createElement("canvas");
    photo.width = 3024;
    photo.height = 4032;
    const ctx = photo.getContext("2d");
    ctx.fillStyle = "#283940";
    ctx.fillRect(0, 0, photo.width, photo.height);
    ctx.translate(1580, 1900);
    ctx.rotate(0.12);
    ctx.drawImage(code, -225, -225, 450, 450);
    const blob = await new Promise(resolve => photo.toBlob(resolve, "image/jpeg", 0.84));
    return Array.from(new Uint8Array(await blob.arrayBuffer()));
  });
  await to.locator("#device-link input").setInputFiles({
    name: "photo.jpg", mimeType: "image/jpeg", buffer: Buffer.from(jpg),
  });
  await to.waitForFunction(() => {
    const dialog = document.querySelector("#device-link");
    return !dialog?.open || dialog.dataset.stage === "review" ||
      dialog.querySelector("[data-problem]:not([hidden])");
  });
  assert.equal(await to.locator("#device-link [data-problem]:visible").count(), 0, "read the photographed code");
  console.log("ok   read a rotated phone-sized JPEG");
}

async function returnApproval(first, next, clipboard) {
  if (clipboard) {
    await first.waitForSelector('[data-feedback="copied"]:visible');
    await transfer(first, next);
    await next.click("[data-link-paste]");
  } else {
    await next.click("[data-have-approval]");
    await photograph(first, next);
  }
}

// A contact QR has no authority on the device request screen.
async function rejectContact(peer, first) {
  await compare(peer);
  const png = await peer.locator("#contact-check canvas").evaluate(canvas => canvas.toDataURL());
  await finish(peer);
  await first.locator("#device-link input").setInputFiles({
    name: "contact.png", mimeType: "image/png", buffer: Buffer.from(png.split(",")[1], "base64"),
  });
  await first.waitForSelector('[data-problem="request"]:visible');
  assert.equal(await first.locator("#device-link").getAttribute("data-stage"), "approve");
  assert.equal(await first.locator("[data-link-submit]").isVisible(), false);
}

// The same passkey can start another session. A valid approval still belongs
// only to the browser whose pending key the trusted device signed.
async function rejectOtherApproval(browser, passkey, first) {
  const { page } = await open(browser, passkey);
  try {
    await page.goto(base + "/en/login", { waitUntil: "networkidle" });
    await page.click("#passkey-login-btn");
    await page.click("[data-show-qr]");
    await page.click("[data-have-approval]");
    const enrollments = [];
    page.on("request", request => {
      if (request.method() === "POST" && request.url().endsWith("/me/key_packages"))
        enrollments.push(request.method());
    });
    await scan(first, page);
    await page.waitForSelector('[data-problem="invalid"]:visible');
    assert.equal(enrollments.length, 0, "rejected before enrollment");
    console.log("ok   an approval for another pending key stays local and fails");
  } finally {
    await page.context().close();
  }
}

async function checkPhotoRetry(page) {
  const input = page.locator("#device-link input");
  await input.setInputFiles({ name: "broken.png", mimeType: "image/png", buffer: Buffer.from("unreadable") });
  await page.waitForSelector('[data-problem="reader"]:visible');
  const blank = await page.evaluate(() => document.createElement("canvas").toDataURL().split(",")[1]);
  await input.setInputFiles({ name: "blank.png", mimeType: "image/png", buffer: Buffer.from(blank, "base64") });
  await page.waitForSelector('[data-problem="photo"]:visible');
  assert.equal(await page.locator("[data-link-submit]").isVisible(), false);
}

// The notice follows its parent's alignment, including on browsers that
// ignore justify-self in block layout. Measure the whole notice, not the text.
async function checkNotice(page) {
  const positions = await page.locator("#link-problem").evaluate(guide => {
    const notice = guide.querySelector(".ac-recovery");
    const mid = el => {
      const box = el.getBoundingClientRect();
      return box.x + box.width / 2;
    };
    const delta = () => mid(notice) - mid(document.querySelector("#link-title"));
    const center = delta();
    const align = guide.style.textAlign;
    guide.style.textAlign = "start";
    const start = delta();
    guide.style.textAlign = "end";
    const end = delta();
    guide.style.textAlign = align;
    return { center, start, end };
  });
  assert.ok(Math.abs(positions.center) < 1, "notice centered under the heading");
  assert.ok(positions.start < -1 && positions.end > 1, "notice follows its parent");
  const icon = page.locator('#link-problem [data-problem="missing"] [aria-hidden="true"] svg');
  assert.ok(await icon.isVisible(), "missing camera has an icon beside the label");
}

// Use the real video element and worker without granting the test runner
// access to a physical camera. Only the synthetic request crosses contexts.
async function scanLive(from, to) {
  const button = to.locator("#device-link [data-camera]");
  const heading = to.locator("#link-title");
  const top = (await heading.boundingBox()).y;
  await to.evaluate(() => {
    // WebKit can replace the native wrapper between interactions.
    Object.defineProperty(navigator, "mediaDevices", { value: {}, configurable: true });
    navigator.mediaDevices.getUserMedia = async () => { throw new DOMException("Denied", "NotAllowedError"); };
  });
  await button.click();
  await to.waitForSelector('[data-problem="permission"]:visible');
  assert.ok(await to.locator("[data-retry-label]").isVisible());
  assert.equal(await to.locator("#link-guide [data-link-step]:visible").count(), 1);
  await to.evaluate(() => {
    navigator.mediaDevices.getUserMedia = async () => { throw new DOMException("Missing", "NotFoundError"); };
  });
  await button.click();
  await to.waitForSelector('[data-problem="missing"]:visible');
  await checkNotice(to);
  assert.ok(Math.abs((await heading.boundingBox()).y - top) < 1, "heading remains in place");
  assert.ok(await to.locator("[data-read-qr]:focus").count());
  await checkPhotoRetry(to);
  assert.ok(await to.locator("[data-read-qr]:focus + #link-problem [data-problem=photo]").isVisible());
  assert.ok(await to.locator("[data-image-retry]").isVisible());
  assert.equal(await to.locator("#device-link [data-problem]:visible").count(), 1);
  assert.ok(await button.isHidden());
  assert.ok(await to.locator("[data-link-paste]").isVisible());
  assert.ok(await to.locator("[data-read-qr]").isVisible());
  await to.click("[data-link-close]");
  await to.click(".ac-chat-details-trigger");
  await to.click("#link-device");
  assert.equal(await to.locator("#device-link [data-problem]:visible").count(), 0);
  await to.evaluate(() => {
    navigator.mediaDevices.getUserMedia = async () => { throw new DOMException("Interrupted", "AbortError"); };
  });
  await button.click();
  await to.waitForSelector('[data-problem="camera"]:visible');
  console.log("ok   permission denial and camera interruption give different recovery options");
  assert.ok(await to.locator("[data-link-paste]").isVisible());
  assert.ok(await to.locator("[data-read-qr]").isVisible());

  await to.evaluate(() => {
    const camera = document.createElement("canvas");
    camera.width = 960;
    camera.height = 720;
    const ctx = camera.getContext("2d");
    navigator.mediaDevices.getUserMedia = async ({audio, video}) => {
      if (audio || !video) throw new Error("expected video only");
      window.testStream = camera.captureStream(10);
      ctx.fillStyle = "#344";
      ctx.fillRect(0, 0, 960, 720);
      return window.testStream;
    };
    window.showCode = async src => {
      const photo = new Image();
      photo.src = src;
      await photo.decode();
      const stream = window.testStream;
      // Paint each new frame until the scanner releases the track.
      function paint() {
        if (!stream.active) return;
        ctx.drawImage(photo, 250, 130, 460, 460);
        requestAnimationFrame(paint);
      }
      paint();
    };
  });
  const preview = to.locator("#device-link video");
  async function start() {
    await button.click();
    await to.waitForFunction(() => document.querySelector("#device-link video")?.readyState >= 2);
  }
  async function stopped() {
    await to.waitForFunction(() => window.testStream.getVideoTracks()[0].readyState === "ended");
    assert.equal(await preview.evaluate(v => v.srcObject), null);
    assert.equal(await to.locator("#device-link [data-problem]:visible").count(), 0);
  }
  await start();
  await to.click("[data-link-back]");
  await stopped();
  await start();
  await to.evaluate(() => {
    Object.defineProperty(document, "hidden", {value: true, configurable: true});
    document.dispatchEvent(new Event("visibilitychange"));
    delete document.hidden;
  });
  await stopped();
  await start();
  await to.click("[data-link-close]");
  await stopped();
  await to.click(".ac-chat-details-trigger");
  await to.click("#link-device");
  await start();
  const src = await from.locator("#device-link canvas").evaluate(el => el.toDataURL());
  await to.evaluate(code => window.showCode(code), src);
  await to.waitForSelector('#device-link[data-stage="review"]');
  await stopped();
  console.log("ok   camera denial, back, close and scan to explicit review");
}

async function scan(from, to) {
  const download = from.waitForEvent("download");
  await from.click("[data-save-qr]");
  const image = await download;
  try {
    // Playwright stores downloads under extensionless names. Give WebKit
    // the same file type a photo picker supplies.
    await to.locator("#device-link input").setInputFiles({
      name: image.suggestedFilename(),
      mimeType: "image/png",
      buffer: await readFile(await image.path()),
    });
  } finally {
    await image.delete();
  }
}

// Independent Chromium contexts have independent clipboards. Transfer just
// the text the user copied. No device store or login state crosses over.
async function transfer(from, to) {
  const text = await from.evaluate(() => navigator.clipboard.readText());
  assert.ok(text);
  await to.evaluate(value => navigator.clipboard.writeText(value), text);
}

async function pasteRequest(next, first) {
  for (const page of [next, first]) {
    await page.context().grantPermissions(["clipboard-read", "clipboard-write"]);
  }
  // If the browser blocks writing, the selected request remains copyable.
  await next.evaluate(() => Object.defineProperty(navigator, "clipboard", {
    value: undefined, configurable: true,
  }));
  await next.click("[data-link-copy]");
  const output = next.locator("[data-link-code]");
  await output.waitFor({ state: "visible" });
  assert.ok(await output.evaluate(el => el.readOnly && el.value.length > 0 &&
    el.selectionStart === 0 && el.selectionEnd === el.value.length));
  assert.ok(await next.locator("[data-use-code]").isHidden());
  assert.ok(await next.locator("[data-have-approval]").isVisible());
  await next.evaluate(() => { delete navigator.clipboard; });
  await next.click("[data-show-qr]");
  await next.click("[data-link-back]");
  await next.click("[data-link-copy]");
  await next.waitForSelector('[data-feedback="request"]:visible');
  await next.reload({ waitUntil: "networkidle" });
  await next.waitForSelector('#device-link[open][data-stage="return"]');
  await next.click("[data-link-paste]");
  await next.waitForSelector('[data-problem="return"]:visible');
  // A denied clipboard read must still leave the native paste path usable.
  await first.evaluate(() => Object.defineProperty(navigator, "clipboard", {
    value: undefined, configurable: true,
  }));
  await first.click("[data-link-paste]");
  const field = first.locator("[data-link-code]");
  await field.waitFor({ state: "visible" });
  assert.ok(await first.locator(".link-actions").isHidden());
  await first.click("[data-other-methods]");
  assert.ok(await first.locator("[data-link-paste]:focus").count());
  const originalSize = first.viewportSize();
  await first.setViewportSize({ width: 390, height: 350 });
  await first.click("[data-link-paste]");
  const continueFits = () => first.locator("[data-use-code]").evaluate(el => {
    const box = el.getBoundingClientRect();
    return box.top >= 0 && box.bottom <= window.innerHeight;
  });
  await first.waitForFunction(() => document.querySelector("#device-link").clientHeight <= 350);
  assert.ok(await continueFits(), "manual entry fits with a keyboard-sized viewport");
  assert.ok(await field.evaluate(el => {
    const clipboardData = new DataTransfer();
    clipboardData.setData("text/plain", "wrong");
    return el.dispatchEvent(new ClipboardEvent("paste", { clipboardData, bubbles: true, cancelable: true }));
  }), "native paste leaves the code editable");
  await field.fill("wrong");
  await first.click("[data-use-code]");
  assert.ok(await field.evaluate(el => document.activeElement === el && el.selectionStart === 0 &&
    el.selectionEnd === el.value.length && el.getAttribute("aria-invalid") === "true" &&
    el.getAttribute("aria-describedby") === el.nextElementSibling.id));
  assert.ok(await first.locator('[data-manual] [data-problem="request"]').isVisible());
  assert.ok(await continueFits(), "the correction keeps Continue in view");
  await first.setViewportSize(originalSize);
  await field.fill(await next.evaluate(() => navigator.clipboard.readText()));
  assert.equal(await field.getAttribute("aria-invalid"), null);
  await first.click("[data-use-code]");
  await first.evaluate(() => { delete navigator.clipboard; });
  await first.waitForSelector('#device-link[data-stage="review"]');
  await first.keyboard.press("Escape");
  await first.click(".ac-chat-details-trigger");
  await first.click("#link-device");
  await transfer(next, first);
  await first.click("[data-link-paste]");
}

async function send(page, text) {
  await page.fill("#message-input", text);
  await page.click("#send-message-button");
  await page.locator("#messages-list").getByText(text, { exact: true }).waitFor();
}

// ALPHA-02. No verification state comes from the server. Both sides must
// compare the same identities, but only the confirming browser is marked.
async function compare(page) {
  await page.click(".ac-chat-details-trigger");
  await page.locator("[data-check-person]").first().click();
  await page.waitForSelector("#contact-check [data-compare]:visible, #contact-check [data-result=failed]:visible");
  assert.equal(await page.locator("#contact-check [data-result=failed]").isVisible(), false, "device comparison failed");
  await page.click("[data-call] summary");
  const code = await page.locator("[data-fingerprint]").innerText();
  assert.match(code, /^(?:[0-9A-F]{4}\s){15}[0-9A-F]{4}$/);
  return code;
}

async function finish(page) {
  await page.click("[data-dismiss]");
  await page.waitForSelector("#chat-details[open]");
  await page.keyboard.press("Escape");
}

async function comparePair(first, peer) {
  const codes = await Promise.all([compare(first), compare(peer)]);
  assert.ok(codes[0] === codes[1], "comparison codes differ");
  for (const page of [first, peer]) await page.click("[data-call] summary");
  const png = await peer.locator("#contact-check canvas").evaluate(async canvas =>
    Array.from(new Uint8Array(await (await new Promise(resolve => canvas.toBlob(resolve))).arrayBuffer())));
  const photo = first.locator("#contact-check input");
  const check = () => photo.setInputFiles({
    name: "contact.png", mimeType: "image/png", buffer: Buffer.from(png),
  });
  await check();
  await first.waitForSelector('[data-result="matched"]:visible');
  // Hide the page after the replacement read starts, before any worker reply.
  await photo.evaluate(input => input.addEventListener("change", () => {
    Object.defineProperty(document, "hidden", { value: true, configurable: true });
    document.dispatchEvent(new Event("visibilitychange"));
    delete document.hidden;
  }, { once: true }));
  await check();
  await first.waitForSelector('[data-result="unchecked"]:visible');
  assert.equal(await first.locator('[data-result="matched"]').isVisible(), false);
  assert.equal(await first.locator("[data-match]").isVisible(), false);
  assert.ok(await photo.isEnabled());
  console.log("ok   cancelling a replacement photo clears the previous match");
  await check();
  await first.waitForSelector('[data-result="matched"]:visible');
  await first.click("[data-match]");
  await first.waitForSelector('[data-result="checked"]:visible');
  assert.ok(await peer.locator('[data-result="unchecked"]').isVisible());
  await peer.click("[data-differ]");
  await peer.waitForSelector('[data-result="different"]:visible');
  await Promise.all([finish(first),finish(peer)]);
  await peer.reload({waitUntil:"networkidle"});
  await peer.waitForSelector("#contact-warning:visible");
  await peer.fill("#message-input", "Hold this draft");
  await peer.click("#send-message-button");
  assert.equal(await peer.inputValue("#message-input"), "Hold this draft");
  assert.ok(await compare(peer) === codes[0], "code changed after reload");
  await peer.waitForSelector('[data-result="paused"]:visible');
  await peer.click("[data-match]");
  await peer.waitForSelector('[data-result="checked"]:visible');
  await finish(peer);
  await peer.waitForSelector("#contact-warning",{state:"hidden"});
  console.log("ok   independent comparison, local confirmation, pause, reload and recheck");
}

// iOS can copy Safari cookies at install without copying IndexedDB. A session
// by itself must never grant access to messages or replace the original keys.
async function checkCookieOnlyLaunch(browser, original) {
  const installed = await browser.newContext();
  try {
    await installed.addCookies(await original.context().cookies());
    const page = await installed.newPage();
    await page.goto(base, { waitUntil: "networkidle" });
    await page.locator("#device-warning:visible, #link-waiting:visible").first().waitFor();
    assert.equal(await page.getByText("Before linking", { exact: true }).count(), 0);
  } finally {
    await installed.close();
  }
  await original.reload({ waitUntil: "networkidle" });
  await original.locator("#messages-list").getByText("Before linking").waitFor();
  console.log("ok   copied cookies without device keys leave history on the original browser");
}

async function check(browser) {
  const { page: first, readPasskey } = await open(browser);
  const upload = page => page.waitForResponse(r =>
    r.url().endsWith("/me/key_packages") && r.request().method() === "POST");
  const firstUpload = upload(first);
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
  await checkHomeScreen(peer);
  await peer.locator("#username").fill("Grandpa");
  await peer.locator("form button").first().click();
  // The composer renders before key enrollment finishes. Navigating away
  // then can cancel it. Confirm both real uploads before comparing identities.
  const [firstResponse, peerResponse] = await Promise.all([
    firstUpload,
    upload(peer),
    peer.getByRole("button", { name: /passkey/i }).click(),
  ]);
  assert.equal(firstResponse.status(), 201, "first device enrollment");
  assert.equal(peerResponse.status(), 201, "peer device enrollment");
  console.log("ok   both initial devices enrolled");
  await peer.goto(base + "/en", { waitUntil: "networkidle" });
  // Open the comparison while the initial roster is still in flight.
  let release;
  const ready = new Promise(resolve => { release = resolve; });
  const holdRoster = async route => { await ready; await route.continue(); };
  await first.route("**/roster", holdRoster);
  await first.reload({ waitUntil: "domcontentloaded" });
  await Promise.all([
    comparePair(first, peer),
    first.waitForSelector("#contact-check[open]").then(() => release()),
  ]);
  console.log("ok   identity check opened before the roster arrived");
  await first.unroute("**/roster", holdRoster);
  await send(first, "Before linking");
  await peer.locator("#messages-list").getByText("Before linking").waitFor();
  await peer.reload({waitUntil:"networkidle"});
  await peer.locator("#messages-list").getByText("Before linking").waitFor();
  await checkCookieOnlyLaunch(browser, first);
  await peer.click(".ac-chat-time:visible");
  await peer.waitForSelector('#chat-times[aria-pressed=true]', {state:"attached",timeout:5000});
  await peer.click(".ac-chat-details-trigger");
  await peer.click("#chat-times");
  await peer.waitForSelector('#chat-times[aria-pressed=false]', {state:"attached",timeout:5000});
  await peer.keyboard.press("Escape");
  console.log("ok   message time and chat details toggle the same setting");
  const { page: next, readPasskey: readNextPasskey } = await open(browser, await readPasskey());
  const decoderRequests = [];
  next.on("request", request => {
    if (/\/js\/qr(?:_worker\.js|\/)/.test(request.url())) decoderRequests.push(request.url());
  });
  await next.goto(base + "/en/login", { waitUntil: "networkidle" });
  const refusal = next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 409);
  await next.click("#passkey-login-btn");
  assert.equal((await (await refusal).json()).error.code, "approval_required");
  await next.waitForSelector("#device-link[open]");
  console.log("ok   signed in, waiting for device approval");
  await first.click(".ac-chat-details-trigger");
  await first.click("#link-device");
  const clipboard = process.argv.includes("--clipboard");
  if (clipboard) {
    await pasteRequest(next, first);
  } else {
    await next.click("[data-show-qr]");
    assert.equal(decoderRequests.length, 0, "displaying a request loads no decoder");
    await rejectContact(peer, first);
    await checkPhotoRetry(first);
    await scan(next, first);
    await first.waitForSelector('#device-link[data-stage="review"]');
    await first.click("[data-link-back]");
    await photograph(next, first);
    await first.click("[data-link-back]");
    await scanLive(next, first);
  }
  // Neither input method can approve a device until its owner confirms.
  await first.waitForSelector('#device-link[data-stage="review"]');
  assert.equal(await first.locator("[data-link-output]").isVisible(), false);
  await first.click("[data-link-submit]");
  await first.waitForSelector('#device-link[data-stage="response"]');
  if (!clipboard) await rejectOtherApproval(browser, await readNextPasskey(), first);
  await Promise.all([
    next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 201),
    returnApproval(first, next, clipboard),
  ]);
  await first.click("[data-link-close]");
  await next.waitForSelector("#device-link[open]", { state: "detached" });
  console.log("ok   signed approval via", clipboard ? "clipboard" : "QR");
  // Approval authorizes the next group commit. The new browser's first
  // successful send proves that the group has actually admitted it.
  await next.waitForSelector("#link-waiting", { state: "hidden" });
  await send(next, "Joined");
  await peer.locator("#messages-list").getByText("Joined", { exact: true }).waitFor();
  // A linked device changes the verified set. A fresh comparison is needed.
  await peer.waitForSelector("#contact-warning:visible");
  await first.waitForSelector("#contact-warning:visible");
  assert.ok(await compare(first) === await compare(peer), "codes differ after linking");
  for (const page of [first,peer]) {
    await page.waitForSelector('[data-result="changed"]:visible');
    await page.click("[data-match]");
    await page.waitForSelector('[data-result="checked"]:visible');
    await finish(page);
    await page.waitForSelector("#contact-warning",{state:"hidden"});
  }
  console.log("ok   device change required a new comparison on both browsers");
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
