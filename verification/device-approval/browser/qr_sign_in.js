// Run against the disposable browser database. Only the optical transport
// is simulated. The scanner decodes pixels drawn by the other browser.
const assert = require("node:assert/strict");
const { chromium } = require("playwright");
const open = require("./passkey");
const camera = require("./camera");
const base = process.argv[2] || "http://localhost:8101";
const ready =
  '#kitchen-table-chat[data-entry="ready"][data-channel-state="joined"]';
const options = {
  ignoreHTTPSErrors: true,
  serviceWorkers: "block",
  hasTouch: true,
};
const stage = (page, name) =>
  page.waitForSelector(
    '#qr-sign-in[open][data-stage="' + name + '"]' +
      (name === "show" ? " canvas:not([aria-busy])" : ""),
  );

async function verify(browser) {
  const { page: first } = await open(browser, undefined, options);
  await first.goto(base, { waitUntil: "networkidle" });
  await first.locator("input[type=text]").nth(0).fill("Scout");
  await first.locator("input[type=text]").nth(1).fill("Family");
  await first.locator("form button").first().click();
  await first.getByRole("button", { name: /passkey/i }).click();
  await first.getByRole("button", { name: /invite/i }).waitFor();
  await first.goto(base + "/en/");
  await first.waitForSelector(ready);
  const user = await first.locator(ready).getAttribute("data-user-id");
  assert.ok(user);
  for (const route of ["show", "scan", "logout"]) {
    const newShows = route === "show";
    const fresh = await open(browser, undefined, options);
    const next = fresh.page;
    await next.goto(base + "/en/login", { waitUntil: "networkidle" });
    if (newShows) {
      await next.evaluate(() => {
        Object.defineProperty(navigator, "mediaDevices", {
          value: {
            getUserMedia: async () => {
              throw new DOMException("Denied", "NotAllowedError");
            },
          },
          configurable: true,
        });
      });
      await next
        .getByRole("button", { name: "Scan QR code", exact: true })
        .click();
      await stage(next, "camera");
      await next
        .getByRole("dialog")
        .getByRole("button", { name: "Show QR code", exact: true })
        .click();
      await stage(next, "show");
      await next.click("#qr-sign-in [data-qr-scan]");
      await stage(next, "camera");
      await next.click("#qr-sign-in [data-qr-close]");
      assert.equal(
        await next.locator("#qr-sign-in canvas").evaluate((el) => el.width),
        0,
      );
    }
    async function pair() {
      await first.click("#open-profile");
      await first.click("#link-device");
      await first.waitForSelector('#device-link[data-stage="guide"]');
      const [show, scan] = newShows ? [next, first] : [first, next];
      await camera(scan);
      await show
        .getByRole("button", { name: "Show QR code", exact: true })
        .click();
      await stage(show, "show");
      assert.equal(await show.locator("#qr-sign-in video").isVisible(), false);
      const src = await show
        .locator("#qr-sign-in canvas")
        .evaluate((el) => el.toDataURL());
      await scan
        .getByRole("button", { name: "Scan QR code", exact: true })
        .click();
      await scan.waitForFunction(() => window.testStream?.active);
      const lens = scan.locator("#qr-sign-in video");
      const bounds = await lens.boundingBox();
      const viewport = scan.viewportSize();
      assert.ok(bounds.width >= viewport.width - 1 && bounds.height >= viewport.height - 1);
      const frame = await scan.locator("#qr-sign-in .qr-frame").boundingBox();
      const instructions = await scan.locator("#qr-sign-in .link-copy").boundingBox();
      assert.ok(frame.y + frame.height <= instructions.y + 1, "scanner instructions cover code");
      await scan.click("#qr-sign-in [data-qr-show]");
      await stage(scan, "show");
      assert.equal(await scan.evaluate(() => window.testStream.active), false);
      await scan.keyboard.press("Escape");
      await stage(scan, "scan");
      await scan.waitForFunction(() => window.testStream?.active);
      assert.equal(await scan.locator("#qr-sign-in canvas").evaluate(el => el.width), 0);
      await scan.evaluate((src) => window.showCode(src), src);
      await stage(first, "review");
      await stage(next, "wait");
      assert.equal(await scan.evaluate(() => window.testStream.active), false);
      const number = (p) => p.locator("[data-qr-digits]").textContent();
      assert.match(await number(first), /^\d{3} \d{3}$/);
      assert.equal(await number(next), await number(first));
      assert.equal(
        await next.locator("[data-qr-approve]:visible, #message-input").count(),
        0,
      );
    }
    if (route !== "logout") {
      await pair();
      if (newShows) {
        await first.click("[data-qr-deny]");
        await stage(next, "closed");
        await next.click("#qr-sign-in [data-qr-close]");
      } else {
        await next.click("#qr-sign-in [data-qr-close]");
        await stage(first, "closed");
        await first.click("#qr-sign-in [data-qr-close]");
      }
      for (const page of [first, next]) {
        const cleared = page.locator("#qr-sign-in [data-qr-digits]");
        assert.equal(await cleared.textContent(), "");
        assert.equal(await cleared.getAttribute("aria-label"), null);
      }
      await next.reload({ waitUntil: "networkidle" });
      await next.waitForSelector("#passkey-login-btn");
      console.log("ok   denial or cancellation leaves no session");
    }
    await pair();
    await first.click("[data-qr-approve]");
    await stage(first, "approved");
    await stage(next, "confirm");
    assert.match(await next.locator("#qr-title").innerText(), /Scout/);
    await first.click("[data-qr-done]");
    if (route === "logout") {
      await first.goto(base + "/en/logout");
      await first.waitForSelector("#passkey-login-btn");
      await next.click("[data-qr-confirm]");
      await stage(next, "closed");
      await next.reload({ waitUntil: "networkidle" });
      await next.waitForSelector("#passkey-login-btn");
      console.log(
        "ok   signing out the approver before redemption invalidates approval",
      );
      return;
    }
    await next.click("[data-qr-confirm]");
    await next.waitForSelector(ready);
    assert.equal(await next.locator(ready).getAttribute("data-user-id"), user);
    assert.notEqual(
      await next.locator(ready).getAttribute("data-device-id"),
      await first.locator(ready).getAttribute("data-device-id"),
    );
    assert.equal(await fresh.passkeyCount(), 0);
    await next.reload();
    await next.waitForSelector(ready);
    const text = newShows
      ? "From the screen showing the code"
      : "From the screen scanning the code";
    await next.fill("#message-input", text);
    await next.click("#send-message-button");
    await first
      .locator("#messages-list")
      .getByText(text, { exact: true })
      .waitFor();
    await next.context().close();
    console.log(
      "ok   approved login, reload and encrypted message",
      newShows ? "new shows" : "trusted shows",
    );
  }
}
(async () => {
  const browser = await chromium.launch();
  try {
    await verify(browser);
  } finally {
    await browser.close();
  }
})().catch((e) => {
  console.error(e);
  process.exitCode = 1;
});
