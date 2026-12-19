// Run with NODE_PATH pointing to backend/assets/node_modules. Only a synthetic
// document is served. Fail on any attempted fetch, including a third-party font.
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const { join } = require("node:path");
const { chromium, webkit } = require("playwright");
const { test } = require("node:test");
const html = execFileSync(process.execPath, [join(__dirname, "preview.mjs")]);
const origin = "https://study.test/";
for (const engine of [chromium, webkit]) {
  test(engine.name() + " keeps each comparison local to the visible review", async (t) => {
    const browser = await engine.launch();
    t.after(() => browser.close());
    const page = await browser.newPage({
      viewport: { width: 390, height: 844 },
      reducedMotion: "reduce",
    });
    page.setDefaultTimeout(5000);
    const errors = [];
    page.on("pageerror", (e) => errors.push(String(e)));
    await page.route("**/*", (route) => {
      if (route.request().url() === origin && route.request().isNavigationRequest())
        return route.fulfill({ contentType: "text/html; charset=utf-8", body: html });
      errors.push("unexpected request");
      return route.abort();
    });
    await page.addInitScript(() => {
      window.policyErrors = [];
      document.addEventListener("securitypolicyviolation", (e) =>
        window.policyErrors.push(e.violatedDirective),
      );
    });
    // Only the explicit jumps below should advance the 1.15s review states.
    // A busy runner can otherwise skip one between the jump and the assertion.
    const start = Date.UTC(2026, 0, 1);
    await page.clock.install({ time: start });
    await page.clock.pauseAt(start + 1000);
    await page.goto(origin);
    const button = (name) => page.getByRole("button", { name, exact: true });
    // The simulated clock also replaces animation frames. Keyboard activation
    // avoids waiting on WebKit layout frames during the expiry jumps.
    const click = (name) => button(name).press("Enter");
    const title = async (expected) =>
      page.getByRole("heading", { level: 1, name: expected, exact: true }).waitFor();
    const code = page.locator(".code");
    const empty = async () => {
      assert.equal(await code.textContent(), "");
      assert.equal(await code.getAttribute("aria-label"), null);
      assert.equal(await button("Match and approve").count(), 0);
    };
    const sample = async () => {
      const text = await code.textContent();
      assert.match(text, /^\d{6}$/);
      assert.equal(await code.getAttribute("aria-label"), text.split("").join(" "));
      assert.equal(await page.locator(".code:visible").count(), 1);
      return text;
    };
    const review = async () => {
      await click("Show trusted app");
      await empty();
      await click("Review request");
      await empty();
      await click("I started this");
    };
    const choose = async (id) => {
      await click("Scenarios");
      await page.selectOption("#scenario", id);
      await click("Start scenario");
    };
    await title("Link this app");
    const initial = await sample();
    await review();
    assert.equal(await sample(), initial);
    await click("I’m not sure");
    await empty();
    await click("Check again");
    assert.equal(await sample(), initial);
    assert.equal(await button("Match and approve").count(), 0);
    await click("Show trusted app");
    await title("Do the numbers match?");
    await page.evaluate(() => window.dispatchEvent(new Event("pagehide")));
    await empty();
    await click("Resume");
    assert.equal(await sample(), initial);
    await page.clock.fastForward(121000);
    await title("Request expired");
    await empty();

    await choose("mismatch");
    const first = await sample();
    await review();
    assert.notEqual(await sample(), first);
    await click("Match and approve");
    await title("Mismatch missed");
    await empty();

    await choose("normal");
    await review();
    await click("Match and approve");
    await empty();
    await page.clock.fastForward(1300);
    await title("Approval sent");
    await click("Show new app");
    await title("Checking approval");
    for (const name of ["Adding this app", "Joining chat", "Chat ready"]) {
      await page.clock.fastForward(1300);
      await title(name);
      await empty();
    }
    await choose("normal");
    await review();
    await click("Scenarios");
    await click("Change device identity");
    await title("Review stopped");
    await empty();

    const footprint = await page.evaluate(async () => ({
      storage: [localStorage.length, sessionStorage.length],
      cookies: document.cookie,
      databases: indexedDB.databases ? (await indexedDB.databases()).length : 0,
      policy: window.policyErrors,
      location: location.href,
    }));
    assert.deepEqual(footprint, {
      storage: [0, 0],
      cookies: "",
      databases: 0,
      policy: [],
      location: origin,
    });
    assert.deepEqual(errors, []);
  });
}
for (const engine of [webkit, chromium]) {
  test(engine.name() + " keeps consent outside the previous tap target", async (t) => {
    const browser = await engine.launch();
    t.after(() => browser.close());
    const p = await browser.newPage({ hasTouch: true, viewport: { width: 320, height: 568 } });
    p.setDefaultTimeout(4500);
    await p.route(origin, (route) =>
      route.fulfill({ body: html, contentType: "text/html; charset=utf-8" }),
    );
    const tap = (name) => p.getByRole("button", { name, exact: true }).tap();
    for (const [width, height] of [
      [320, 568],
      [390, 844],
      [768, 1024],
    ]) {
      await p.setViewportSize({ width, height });
      for (const size of [100, 200]) {
        for (const theme of ["Meadow", "Homelab", "Cutout"]) {
          await p.goto(origin);
          await p.evaluate((size) => (document.documentElement.style.fontSize = size + "%"), size);
          await tap(theme);
          const digits = () =>
            p
              .locator(".code i")
              .evaluateAll((nodes) =>
                nodes.map((el) => [el.offsetLeft, el.getBoundingClientRect().top + scrollY]),
              );
          const before = await digits();
          for (const name of ["Show trusted app", "Review request", "I started this"]) await tap(name);
          assert.deepEqual(await digits(), before, [width, size, theme].join(" "));
          await tap("Check again");
          const first = p.getByRole("button", { name: "Show trusted app" });
          await first.scrollIntoViewIfNeeded();
          const box = await first.boundingBox(),
            x = box.x + box.width * 0.75,
            y = box.y + box.height - 19;
          await p.touchscreen.tap(x, y);
          const approve = p.getByRole("button", { name: "Match and approve" });
          await approve.waitFor();
          const target = await approve.boundingBox();
          assert(
            y < target.y || y > target.y + target.height || x < target.x || x > target.x + target.width,
            "previous tap overlaps consent",
          );
          await p.touchscreen.tap(x, y);
          assert(
            ["Link this app", "Do the numbers match?"].includes(await p.locator("h1").textContent()),
          );
          assert.equal(await p.evaluate(() => document.documentElement.scrollWidth - innerWidth), 0);
        }
      }
    }
  });
}
