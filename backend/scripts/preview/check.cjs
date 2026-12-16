// Read-only unless explicitly running the isolated CI exercise.
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const { chromium, webkit } = require("playwright");

const base = new URL(process.argv[2]).origin;
const expected = process.argv[3];
const exercise = expected === "--exercise";
if (exercise) {
  assert.equal(new URL(base).hostname, "localhost");
  assert.equal(process.env.MIX_ENV, "test");
  assert.ok(
    !fs.existsSync(".tmp/preview/current.json"),
    "Use an unpublished test instance",
  );
} else {
  assert.match(expected, /^[A-Z2-7]{8}$/);
}

function publish(label) {
  execFileSync(
    "./run",
    ["mix", "run", "--no-start", "scripts/preview/publish.exs", label],
    { stdio: "inherit" },
  );
  return JSON.parse(fs.readFileSync(".tmp/preview/current.json")).id;
}

async function state(page, name) {
  await page.locator('#preview-bar[data-state="' + name + '"]').waitFor();
}

async function verify(page, id) {
  await page.goto(base + "/#build=" + id, { waitUntil: "domcontentloaded" });
  await state(page, "current");
  await page.locator(".phx-connected").first().waitFor({ state: "attached" });
  assert.equal(await page.textContent("#preview-running"), id);
  await page.tap("#preview-open");
  await page.waitForSelector("#preview-details[open]");
  for (const row of ["requested", "available", "client"]) {
    assert.equal(await page.textContent("#preview-" + row), id);
  }
  const status = await page.request.get(base + "/__preview/current");
  assert.equal(status.headers()["cache-control"], "no-store");
  const data = await status.json();
  assert.equal(data.id, id);
  assert.equal(data.phoenix, data.server);
  for (const row of ["js", "css", "server", "core"]) {
    assert.equal(await page.textContent("#preview-" + row), data[row]);
  }
  await page.tap("#preview-close");
}

async function testHandoff(page) {
  await page.goto(base);
  assert.equal(await page.locator("#preview-bar").count(), 0);
  assert.equal(
    (await page.request.get(base + "/__preview/current")).status(),
    404,
  );
  await page.addInitScript(() => {
    Object.defineProperty(navigator, "clipboard", {
      value: {
        writeText: async (text) => {
          window.copied = text;
        },
      },
    });
  });
  const a = publish("Preview A");
  await verify(page, a);
  const field = page.locator('input[type="text"]').first();
  await field.fill("private draft");
  const b = publish("Preview B");
  assert.notEqual(a, b);
  await page.tap("#preview-open");
  await state(page, "replaced");
  assert.equal(await page.textContent("#preview-running"), a);
  assert.equal(await page.textContent("#preview-available"), b);
  assert.equal(await field.inputValue(), "private draft");
  await page.tap("#preview-copy");
  const text = await page.evaluate(() => window.copied);
  assert.ok(text.includes(a) && text.includes(b));
  assert.ok(!text.includes("private draft") && !text.includes("localhost"));
  await page.evaluate(() => {
    location.hash = "";
  });
  await state(page, "update");
  assert.ok(await page.isHidden("#preview-reload"));
  await page.tap("#preview-close");
  await field.fill("");
  await page.tap("#preview-open");
  await page.tap("#preview-reload");
  await page.locator("#preview-running").filter({ hasText: b }).waitFor();
  await state(page, "current");
  await page.goto(base + "/ja/login#build=" + a);
  await state(page, "other");
  assert.equal(await page.textContent("#preview-running"), b);
  await page.route("**/__preview/current", (route) => route.abort());
  await page.tap("#preview-open");
  await state(page, "unknown");
  await page.unroute("**/__preview/current");
  await page.route("**/app.css", (route) =>
    route.continue({
      url: base + "/__preview/assets/" + a + "/app.css",
    }),
  );
  await page.reload();
  await state(page, "mixed");
  console.log(
    "ok   unpublished, current, replaced, update, different, offline and mixed",
  );
}

(async () => {
  for (const engine of [chromium, webkit]) {
    const browser = await engine.launch();
    try {
      const page = await browser.newPage({
        viewport: { width: 320, height: 640 },
        isMobile: true,
        hasTouch: true,
        ignoreHTTPSErrors: new URL(base).hostname === "localhost",
      });
      page.setDefaultTimeout(12000);
      if (exercise) await testHandoff(page);
      else await verify(page, expected);
      console.log(engine.name(), "verified", expected);
    } finally {
      await browser.close();
      if (exercise) fs.rmSync(".tmp/preview/current.json", { force: true });
    }
  }
})().catch((error) => {
  console.error(error);
  process.exitCode = 1;
});
