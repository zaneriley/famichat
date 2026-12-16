// DEV-07. Run against an empty test database. The phone path starts with
// an empty authenticator. Direct routes separately exercise synced passkeys.
const { readFile } = require("node:fs/promises");
const { chromium } = require("playwright");
const assert = require("node:assert/strict");
const checkHomeScreen = require("./home-screen");
const base = process.argv[2] || "http://localhost:8101";

const open = require("./passkey");

async function openProfile(page) {
  await page.getByRole("button", { name: "My profile" }).click();
  const menu = page.locator("#personal-menu");
  await menu.getByRole("button", { name: "Sign out" }).waitFor();
  await menu.getByRole("button", { name: "Sign in on another device" }).click();
}

async function openReader(page) {
  await openProfile(page);
  await page.getByRole("button", { name: "I have a FamiChat linking code" }).click();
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
    // Block programmatic clipboard reads. One native paste must finish
    // the return, without requiring a second confirmation.
    await next.evaluate(() => Object.defineProperty(navigator, "clipboard", {
      value: undefined, configurable: true,
    }));
    await next.click("[data-link-paste]");
    const field = next.locator("[data-link-code]");
    await field.waitFor({ state: "visible" });
    await field.press("ControlOrMeta+v");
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

async function pendingLogin(page) {
  await page.goto(base + "/en/login", { waitUntil: "networkidle" });
  const refusal = page.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 409);
  await page.click("#passkey-login-btn");
  assert.equal((await (await refusal).json()).error.code, "approval_required");
  await page.waitForSelector("#device-link[open]");
}

// This newer request is already pending when the original one is approved.
async function rejectOtherApproval(page, first) {
  await page.click("[data-show-qr]");
  await page.click("[data-have-approval]");
  let uploads = 0;
  const count = request => {
    if (request.method() === "POST" && request.url().endsWith("/me/key_packages")) uploads++;
  };
  page.on("request", count);
  await scan(first, page);
  await page.waitForSelector('[data-problem="invalid"]:visible');
  page.off("request", count);
  assert.equal(uploads, 0, "rejected before enrollment");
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
async function cameraStream(to) {
  await to.evaluate(() => {
    if (!navigator.mediaDevices) Object.defineProperty(navigator, "mediaDevices", {value:{}, configurable:true});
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
}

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
  await openReader(to);
  assert.equal(await to.locator("#device-link [data-problem]:visible").count(), 0);
  await to.evaluate(() => {
    navigator.mediaDevices.getUserMedia = async () => { throw new DOMException("Interrupted", "AbortError"); };
  });
  await button.click();
  await to.waitForSelector('[data-problem="camera"]:visible');
  console.log("ok   permission denial and camera interruption give different recovery options");
  assert.ok(await to.locator("[data-link-paste]").isVisible());
  assert.ok(await to.locator("[data-read-qr]").isVisible());

  await cameraStream(to);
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
  await openReader(to);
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
  assert.ok(await next.locator("[data-return-guide=clipboard]").isVisible());
  assert.equal(await next.locator("[data-return-guide=qr]").isVisible(), false);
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
  await openReader(first);
  await transfer(next, first);
  await first.click("[data-link-paste]");
}

// The journey ends when another family member sees the photograph.
async function sendPhoto(page, peer) {
  const jpeg = await page.evaluate(() => {
    const canvas = document.createElement("canvas");
    canvas.width = 320;
    canvas.height = 240;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "#207b62";
    ctx.fillRect(0, 0, 320, 240);
    ctx.fillStyle = "#fde599";
    ctx.fillRect(60, 60, 200, 120);
    return canvas.toDataURL("image/jpeg").split(",")[1];
  });
  await page.setInputFiles("#attach-input", {
    name: "postcard.jpg", mimeType: "image/jpeg", buffer: Buffer.from(jpeg, "base64"),
  });
  await page.click("#send-message-button");
  const image = peer.locator("#messages-list img.ac-attachment-picture");
  await image.waitFor();
  const size = await image.evaluate(async img => {
    await img.decode();
    return [img.naturalWidth, img.naturalHeight];
  });
  assert.deepEqual(size, [320, 240]);
  console.log("ok   new browser sent a photo that the other member could open");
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
async function checkCookieOnlyLaunch(page, original) {
  await page.context().addCookies(await original.context().cookies());
  await page.goto(base, { waitUntil: "networkidle" });
  await page.waitForSelector("#link-passkey");
  assert.equal(await page.locator("#message-input").isVisible(), false);
  assert.equal(await page.locator('[href$="/logout"]:visible').count(), 0);
  await page.click("#entry-actions a:first-child");
  await page.waitForSelector("#link-passkey");
  assert.equal(await page.getByText("Before linking", { exact: true }).count(), 0);
  await original.reload({ waitUntil: "networkidle" });
  await original.locator("#messages-list").getByText("Before linking").waitFor();
  console.log("ok   copied cookies without keys offer separate sign-in, even on retry");
}

async function checkFirstPaint(page) {
  const chat = page.locator("#kitchen-table-chat");
  const theme = await chat.getAttribute("data-appearance") === "cutout" ? "meadow" : "cutout";
  await page.click('[aria-controls="appearance-picker"]');
  await page.locator('#appearance-picker input[name=style][value="' + theme + '"]').check();
  await page.click('#appearance-picker button[type="submit"]');
  assert.equal(await chat.getAttribute("data-appearance"), theme);
  let release;
  const ready = new Promise(resolve => { release = resolve; });
  const hold = async route => { await ready; await route.continue(); };
  await page.route("**/js/app.js*", hold);
  try {
    await page.reload({ waitUntil: "commit" });
    await page.waitForSelector("#entry-check");
    const visible = await page.locator(".ac-chat-header:visible, #message-input:visible, #passkey-login-btn:visible").count();
    assert.equal(visible, 0, "server paint leaked a theme, composer or sign-in");
    await page.evaluate(() => {
      window.paints = [];
      const sample = () => {
        const chat = document.querySelector("#kitchen-table-chat");
        if (document.querySelector(".ac-chat-header")?.getClientRects().length)
          window.paints.push(chat.dataset.appearance);
        if (window.paints.length < 3) requestAnimationFrame(sample);
      };
      requestAnimationFrame(sample);
    });
  } finally {
    release();
  }
  await page.waitForFunction(() => window.paints.length === 3);
  await page.unroute("**/js/app.js*", hold);
  assert.deepEqual(await page.evaluate(() => window.paints), [theme, theme, theme]);
  await page.click('[aria-controls="appearance-picker"]');
  assert.equal(await page.locator("#appearance-picker input[name=style]:checked").inputValue(), theme);
  await page.keyboard.press("Escape");
  console.log("ok   deferred script, saved picker choice on the first visible chat frame");
}

// UX-14. Compare rendered relationships in root lines so locale and text
// enlargement can change the absolute gaps without changing the grouping.
async function checkSignIn(page) {
  for (const lang of ["en", "ja"]) {
    await page.goto(base + "/" + lang + "/login");
    await page.waitForSelector("#passkey-login-btn");
    for (const [width, scale] of [[360, 1], [320, 2]]) {
      await page.setViewportSize({width, height: 660});
      const result = await page.locator(".ac-page").evaluate((card, scale) => {
        const root = document.documentElement;
        root.style.fontSize = scale * 100 + "%";
        const line = parseFloat(getComputedStyle(root).lineHeight);
        const blocks = [...card.querySelectorAll("h1, p, button")];
        const rects = blocks.map(el => el.getBoundingClientRect());
        return {
          gaps: rects.slice(1).map((r, i) => (r.top - rects[i].bottom) / line),
          fits: root.scrollWidth <= root.clientWidth &&
            blocks.every(el => el.scrollWidth <= el.clientWidth + 1),
        };
      }, scale);
      const label = lang + " sign-in at " + width + " × " + scale;
      assert.ok(result.fits, label + " overflow");
      // Public registration adds a setup link under the help text.
      const expected = result.gaps.length === 5 ? [0.25, 1, 0.25, 1, 0.25] : [0.25, 1, 0.25, 1];
      assert.equal(result.gaps.length, expected.length, label);
      result.gaps.forEach((gap, i) => {
        assert.ok(Math.abs(gap - expected[i]) < 0.05, label + " gaps " + result.gaps);
      });
    }
  }
}

// UX-14. Labels and names can wrap. A short screen may scroll vertically,
// but each action must still be reachable without sideways scrolling.
async function checkProfile(page, lang) {
  await page.setViewportSize({width: 320, height: 400});
  await page.evaluate(() => { document.documentElement.style.fontSize = "200%"; });
  await page.locator("#open-profile").click();
  const menu = page.locator("#personal-menu[open]");
  const errors = await menu.evaluate(async dialog => {
    const chat = dialog.closest(".ac-chat");
    const name = dialog.querySelector("#profile-name bdi");
    const saved = [name.textContent, chat.dataset.appearance, dialog.dir];
    const errors = [];
    try {
      name.textContent = "花子Alexandra".repeat(3);
      for (const theme of chat.querySelectorAll(".appearance-options input")) {
        if (!theme.value) continue;
        chat.dataset.appearance = theme.value;
        for (const dir of ["ltr", "rtl"]) {
          dialog.dir = dir;
          await document.fonts.ready;
          const label = theme.value + " " + dir;
          if (dialog.scrollWidth > dialog.clientWidth + 1) errors.push(label + " overflow");
          for (const button of dialog.querySelectorAll("button")) {
            button.scrollIntoView({block: "center", behavior: "instant"});
            const r = button.getBoundingClientRect();
            const hit = document.elementFromPoint(r.left + r.width / 2, r.top + r.height / 2);
            if (!button.contains(hit) || Math.min(r.width, r.height) < 44)
              errors.push(label + " unreachable " + button.outerText);
          }
        }
      }
    } finally {
      [name.textContent, chat.dataset.appearance, dialog.dir] = saved;
      if (!saved[2]) dialog.removeAttribute("dir");
    }
    return errors;
  });
  await page.keyboard.press("Escape");
  assert.deepEqual(errors, [], lang + " profile: " + errors.join(", "));
}

async function checkTypography(page) {
  for (const lang of ["en", "ja"]) {
    await page.goto(base + "/" + lang, { waitUntil: "networkidle" });
    await page.locator("#messages-list").getByText("From my new device").waitFor();
    assert.equal(await page.locator("html").getAttribute("lang"), lang);
    for (const [width, scale] of [[320, 1], [390, 1.5], [768, 2], [320, 2]]) {
      await page.setViewportSize({width, height: 740});
      await page.evaluate(size => {
        document.documentElement.style.fontSize = size * 100 + "%";
      }, scale);
      const errors = await page.locator(".ac-chat").evaluate(chat => {
        const errors = [];
        const saved = chat.dataset.appearance;
        const read = node => {
          const style = getComputedStyle(node);
          return [parseFloat(style.fontSize), parseFloat(style.lineHeight)];
        };
        const root = read(document.documentElement);
        for (const theme of ["meadow", "cutout", "homelab", "plain"]) {
          chat.dataset.appearance = theme;
          const check = (pass, detail) => { if (!pass) errors.push(theme + " " + detail); };
          const input = chat.querySelector("#message-input");
          const body = [...chat.querySelectorAll("#messages-list .ac-chat-bubble .text-md")].find(el => el.clientHeight);
          const [size, line] = read(body);
          const draft = read(input);
          const [meta, subline] = read(chat.querySelector(".ac-chat-heading p"));
          check(size === draft[0] && line === draft[1], "draft and message differ");
          check(size >= root[0] && meta >= root[0] * 0.81 && meta < size, "type scale");
          check(Math.abs(line / size - root[1] / root[0]) < 0.01, "body leading");
          check(subline > meta * 1.3 && subline < line, "metadata leading");
          check(input.clientHeight >= line - 1 && input.clientWidth > 0, "clipped input");
          const control = chat.querySelector("#send-message-button");
          check(input.clientHeight <= Math.max(line, control.offsetHeight) + 1, "empty prompt wrapped");
          check(input.scrollWidth <= input.clientWidth + 1, "empty prompt clipped");
          check(body.scrollWidth <= body.clientWidth + 1, "message overflow");
          for (const selector of [".ac-chat-header", "#message-form"]) {
            const el = chat.querySelector(selector);
            check(el.scrollWidth <= el.clientWidth + 1, selector + " overflow");
          }
        }
        chat.dataset.appearance = saved;
        return errors;
      });
      assert.deepEqual(errors, [], lang + " at " + width + " × " + scale + " " + errors.join(", "));
    }
    await checkProfile(page, lang);
  }
  console.log("ok   English and Japanese type, four appearances, up to 200% text at 320px");
}

async function directExchange({ browser, first, next, peer, chatControls, decoderRequests, clipboard, readNextPasskey }) {
  await next.keyboard.press("Escape");
  await next.waitForSelector("#link-needed button");
  assert.equal(await chatControls.count(), 0, "cancel exposed the chat");
  await next.click("#link-needed button");
  await next.waitForSelector('#device-link[open][data-stage="request"]');
  console.log("ok   no chat before approval, dismiss and resume linking");
  // The cookie-only launch reloaded the trusted browser above.
  if (clipboard) {
    await openReader(first);
  }
  assert.equal(await first.locator("#device-link").getAttribute("data-stage"), "approve");
  assert.equal(await first.locator("[data-link-submit]").isVisible(), false);
  console.log("ok   opening the trusted screen and signing in grant no access");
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
  let other;
  // Neither input method can approve a device until its owner confirms.
  await first.waitForSelector('#device-link[data-stage="review"]');
  assert.equal(await first.locator("[data-link-output]").isVisible(), false);
  if (!clipboard) {
    ({ page: other } = await open(browser, await readNextPasskey()));
    await pendingLogin(other);
    assert.equal(await first.locator("#device-link").getAttribute("data-stage"), "review");
  }
  await first.click("[data-link-submit]");
  await first.waitForSelector('#device-link[data-stage="response"]');
  if (other) await rejectOtherApproval(other, first);
  // The trusted browser may go offline after signing. Hold delivery of
  // the group invitation independently of the successful HTTP response.
  const welcomes = "**/welcomes?*";
  const offline = route => route.abort();
  if (clipboard) await next.route(welcomes, offline);
  await Promise.all([
    next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 201),
    returnApproval(first, next, clipboard),
  ]);
  await first.click("[data-link-close]");
  await next.waitForSelector("#device-link[open]", { state: "detached" });
  console.log("ok   signed approval via", clipboard ? "clipboard" : "QR");
  if (clipboard) {
    await next.waitForSelector("#link-waiting");
    assert.equal(await next.locator("#entry-actions a:visible").count(), 0,
      "a successful approval offered retry or sign-out");
    assert.equal(await chatControls.count(), 0, "approval alone revealed the chat");
    assert.ok(await next.getByRole("heading", { name: "Device approved" }).isVisible());
    assert.equal(await next.locator("#link-waiting a:visible").count(), 0);
    await next.reload({waitUntil:"domcontentloaded"});
    await next.waitForSelector("#link-waiting");
    assert.equal(await next.locator("#entry-actions a:visible").count(), 0,
      "a successful approval offered retry or sign-out");
    assert.equal(await chatControls.count(), 0, "reload bypassed group admission");
    await next.waitForSelector("#link-waiting summary");
    await next.click("#link-waiting summary");
    assert.equal(await chatControls.count(), 0);
    assert.ok(await next.locator("#link-waiting details a").isVisible());
    await next.unroute(welcomes, offline);
    console.log("ok   waiting for group access survives a reload");
  }
  return other;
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
  const [firstResponse, peerResponse] = await Promise.all([
    firstUpload,
    upload(peer),
    peer.getByRole("button", { name: /passkey/i }).click(),
  ]);
  assert.equal(firstResponse.status(), 201, "first device enrollment");
  assert.equal(peerResponse.status(), 201, "peer device enrollment");
  console.log("ok   both initial devices enrolled");
  await peer.goto(base + "/en", { waitUntil: "networkidle" });
  // The invitation creates a new conversation. Save the preference for that thread.
  await first.reload({waitUntil:"networkidle"});
  await checkFirstPaint(first);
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
  await peer.click(".ac-chat-time:visible");
  await peer.waitForSelector('#chat-times[aria-pressed=true]', {state:"attached",timeout:5000});
  await peer.click(".ac-chat-details-trigger");
  await peer.click("#chat-times");
  await peer.waitForSelector('#chat-times[aria-pressed=false]', {state:"attached",timeout:5000});
  await peer.keyboard.press("Escape");
  console.log("ok   message time and chat details toggle the same setting");
  const numbers = process.argv.includes("--numbers");
  if (numbers) {
    await first.setViewportSize({width: 390, height: 700});
    assert.equal(await first.getByRole("button", { name: "Devices" }).count(), 0);
    assert.equal(await first.locator("#chat-details #link-device, #chat-details [phx-click=sign-out]").count(), 0);
    await openProfile(first);
    await first.waitForSelector('#device-link[data-stage="guide"]');
    assert.equal(await first.locator("[data-camera]:visible, [data-link-paste]:visible").count(), 0);
    assert.equal(await first.locator("[data-number-found]").isVisible(), false);
  } else {
    await openReader(first);
  }
  const fresh = await open(browser, numbers ? undefined : await readPasskey());
  const { page: next, readPasskey: readNextPasskey } = fresh;
  const decoderRequests = [];
  next.on("request", request => {
    if (/\/js\/qr(?:_worker\.js|\/)/.test(request.url())) decoderRequests.push(request.url());
  });
  const clipboard = process.argv.includes("--clipboard");
  if (clipboard) await checkCookieOnlyLaunch(next, first);
  else await next.goto(base + "/en/login", { waitUntil: "networkidle" });
  if (numbers) {
    await next.setViewportSize({ width: 1180, height: 780 });
    await fresh.useTestPhone(first);
    const nearby = next.getByRole("button", { name: "Use a nearby phone" });
    await nearby.click();
    await next.locator("#signin-options [role=alert]").getByText(/Bluetooth/).waitFor();
    assert.equal(await next.locator("#message-input").count(), 0);
    assert.equal(await first.locator("#review-device:visible").count(), 0);
    assert.equal(await fresh.passkeyCount(), 0);
  }
  // Hold the actual approval decision. A passkey and a joined channel
  // must never put the chat on screen while enrollment is unresolved.
  let resume;
  const decision = new Promise(resolve => { resume = resolve; });
  const endpoint = "**/me/key_packages";
  const hold = async route => {
    if (route.request().method() === "POST") await decision;
    await route.continue();
  };
  await next.route(endpoint, hold);
  const requested = next.waitForRequest(r => r.method() === "POST" && r.url().endsWith("/me/key_packages"));
  const refusal = next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 409);
  await next.click(numbers ? "#phone-login-btn" : clipboard ? "#link-passkey" : "#passkey-login-btn");
  await requested;
  const chatControls = next.locator(".ac-chat-header:visible, #messages-list:visible, #message-input:visible");
  const exposed = await chatControls.count();
  resume();
  assert.equal((await (await refusal).json()).error.code, "approval_required");
  await next.unroute(endpoint, hold);
  assert.equal(exposed, 0, "chat flashed before approval");
  await next.waitForSelector("#device-link[open]");
  if (clipboard) {
    const device = page => page.locator("#kitchen-table-chat").getAttribute("data-device-id");
    assert.notEqual(await device(next), await device(first));
    await first.reload({waitUntil: "networkidle"});
    await first.locator("#messages-list").getByText("Before linking").waitFor();
  }
  let other;
  if (numbers) {
    const number = page => page.locator("#device-link [data-digits]:visible");
    async function compareNumbers(entry) {
      await first.click(entry);
      await first.waitForSelector('#device-link[data-stage="found"]');
      assert.equal(await number(first).count(), 0, "review cannot claim the request");
      await first.getByRole("button", {name: "Compare numbers"}).click();
      await first.waitForSelector('#device-link[data-stage="compare-trusted"]');
      await next.waitForSelector('#device-link[data-stage="compare-new"]');
      const digits = await number(first).innerText();
      assert.match(digits, /^[0-9]{3} [0-9]{3}$/);
      assert.equal(await number(next).innerText(), digits);
      assert.equal(await chatControls.count(), 0);
    }
    await next.setViewportSize({width: 320, height: 568});
    // The old screen is already open. It has to follow the new device
    // into QR and back without relying on a banner behind its modal.
    const stage = (page, name) => page.waitForSelector('#device-link[open][data-stage="' + name + '"]');
    await stage(first, "found");
    await stage(next, "starting");
    const secondTab = await next.context().newPage();
    await secondTab.goto(base + "/en/");
    await secondTab.waitForSelector("[data-other-tab]:visible");
    assert.equal(await secondTab.locator("#device-link[open], #message-input:visible").count(), 0);
    await secondTab.close();
    assert.ok(await next.getByRole("button", {name:"Copy request"}).isVisible());
    assert.ok(await next.locator("[data-help]").isVisible());
    assert.equal(await first.locator("[data-show-qr]").isVisible(), false);
    await next.getByRole("button", {name:"Show QR code"}).click();
    await stage(next, "live-qr");
    await stage(first, "camera-found");
    assert.equal(await next.locator("[data-save-qr]:visible, [data-link-copy]:visible").count(), 0);
    assert.equal(await first.locator("[data-read-qr]:visible, [data-link-paste]:visible").count(), 0);
    const actionStyle = selector => first.locator(selector).evaluate(el => {
      const style = getComputedStyle(el);
      return [style.color, style.backgroundColor, style.backgroundImage];
    });
    assert.deepEqual(await actionStyle("[data-camera]"), await actionStyle("[data-number-found]"));
    await cameraStream(first);
    await first.getByRole("button", {name: "Scan QR code"}).click();
    await first.waitForFunction(() => document.querySelector("#device-link video")?.readyState >= 2);
    if (process.argv.includes("--scan")) {
      const canvas = next.locator("#device-link canvas");
      const src = await canvas.evaluate(el => el.toDataURL());
      await first.evaluate(code => window.showCode(code), src);
      await stage(first, "scan-review");
      await stage(next, "scan-wait");
      assert.equal(await first.evaluate(() => window.testStream.active), false);
      assert.equal(await canvas.evaluate(el => el.width), 0);
      assert.equal(await chatControls.count(), 0);
      assert.equal(await first.locator("[data-digits]:visible").count(), 0);
      await Promise.all([
        next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 201),
        first.getByRole("button", {name: "Approve device"}).click(),
      ]);
      await stage(first, "approved");
      assert.equal(await first.locator("[data-digits]:visible").count(), 0);
      await first.click("[data-number-done]");
      console.log("ok   one live scan, stopped camera, deliberate approval, automatic return");
    } else {
      await next.click("[data-saved-image]");
      await stage(next, "qr");
      await stage(first, "guide");
      assert.equal(await first.evaluate(() => window.testStream.active), false);
      console.log("ok   switching to saved images shuts down live scanning on the other device");
      await first.click("[data-manual-request]");
      await stage(first, "approve");
      assert.ok(await first.getByRole("button", {name:"Choose a QR image"}).isVisible());
      assert.ok(await first.getByRole("button", {name:"Paste request"}).isVisible());
      await photograph(next, first);
      await stage(first, "review");
      await first.click("[data-link-back]");
      await stage(first, "approve");
      await first.click("[data-link-back]");
      await stage(first, "guide");
      await next.click("[data-link-back]");
      await stage(next, "starting");
      await stage(first, "found");
      assert.equal(await chatControls.count(), 0);
      console.log("ok   Profile opened first, QR and Back synchronise both screens");
      await first.click("[data-number-decline]");
      await next.waitForSelector('#device-link[data-stage="stopped"]');
      await next.click("[data-number-retry]");
      await compareNumbers("#review-device");
      await next.click("[data-number-match]");
      await next.waitForSelector('#device-link[data-stage="confirmed"]');
      assert.equal(await chatControls.count(), 0);
      await first.click("[data-number-no]");
      await next.waitForSelector('#device-link[data-stage="stopped"]');
      assert.equal(await chatControls.count(), 0);
      assert.equal(await first.locator("[data-digits]").textContent(), "");
      await next.click("[data-number-retry]");
      await compareNumbers("[data-number-review]");
      ({ page: other } = await open(browser, await readPasskey()));
      await pendingLogin(other);
      await stage(other, "occupied");
      assert.ok(await other.locator("[data-show-qr]").isVisible());
      assert.equal(await number(first).innerText(), await number(next).innerText());
      console.log("ok   same six digits, cancellation clears both screens, fresh retry");
      await first.click("[data-number-match]");
      await first.waitForSelector('#device-link[data-stage="approved"]');
      assert.equal(await chatControls.count(), 0);
      assert.equal(await number(first).innerText(), await number(next).innerText());
      await first.click("[data-number-done]");
      await Promise.all([
        next.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 201),
        next.click("[data-number-match]"),
      ]);
      assert.equal(decoderRequests.length, 0);
      console.log("ok   both confirmations, no QR or clipboard");
    }
  } else {
    other = await directExchange({ browser, first, next, peer, chatControls, decoderRequests, clipboard, readNextPasskey });
  }
  // Approval authorizes the next group commit. The new browser's first
  // successful send proves that the group has actually admitted it.
  await next.waitForSelector("#link-waiting", { state: "hidden" });
  if (clipboard) await next.waitForSelector(".ac-chat-details-trigger:focus");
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
  if (numbers) await sendPhoto(next, peer);
  await send(peer, "After linking");
  await next.locator("#messages-list").getByText("After linking").waitFor();
  assert.equal(await next.locator("#messages-list").getByText("Before linking").count(), 0);
  await next.reload({ waitUntil: "networkidle" });
  await send(next, "From my new device");
  await peer.locator("#messages-list").getByText("From my new device").waitFor();
  await first.locator("#messages-list").getByText("From my new device").waitFor();
  if (numbers) {
    assert.equal(await fresh.passkeyCount(), 0);
    console.log("ok   nearby phone simulator, no passkey on new browser through reply and reload");
  }
  if (other) {
    const refused = other.waitForResponse(r => r.url().endsWith("/me/key_packages") && r.status() === 409);
    await other.reload();
    assert.equal((await (await refused).json()).error.code, "approval_required");
    await other.waitForSelector("#device-link[open]");
    for (const text of ["Before linking", "Joined", "After linking", "From my new device"])
      assert.equal(await other.locator("#messages-list").getByText(text, {exact:true}).count(), 0);
    await other.context().close();
    console.log("ok   the later request stayed unapproved across a reload");
  }
  console.log("ok   new messages only, three browsers agree after restart");
  if (clipboard) {
    await checkTypography(next);
    const guest = await browser.newPage();
    await checkSignIn(guest);
    await guest.close();
    console.log("ok   sign-in groups in English and Japanese up to 200%");
  }
}

(async () => {
  const browser = await chromium.launch();
  try { await check(browser); } finally { await browser.close(); }
})().catch(error => { console.error(error); process.exitCode = 1; });
