const assert = require("node:assert/strict");

// Read the rendered links, then ask Phoenix for each file. Files on disk
// alone do not guarantee that Plug.Static will serve them.
module.exports = async function checkHomeScreen(page) {
  const origin = new URL(page.url()).origin;
  const link = rel => page.locator(`link[rel="${rel}"]`).evaluate(el => el.href);
  const manifestURL = await link("manifest");
  assert.equal(new URL(manifestURL).origin, origin);
  const response = await page.request.get(manifestURL);
  assert.equal(response.status(), 200);
  const manifest = await response.json();
  assert.equal(manifest.display, "standalone");
  // Never save an invite token, setup route or conversation as the launch URL.
  assert.equal(manifest.start_url, "/");
  assert.equal(manifest.scope, "/");
  assert.equal(manifest.id, "/");

  async function checkIcon(url, pixels) {
    const size = await page.evaluate(async src => {
      const image = new Image();
      image.src = src;
      await image.decode();
      return [image.naturalWidth, image.naturalHeight];
    }, url);
    assert.deepEqual(size, [pixels, pixels], url);
  }

  await checkIcon(await link("apple-touch-icon"), 180);
  for (const pixels of [192, 512]) {
    const icon = manifest.icons.find(item => item.sizes === `${pixels}x${pixels}`);
    assert.ok(icon, `Missing ${pixels}px install icon`);
    await checkIcon(new URL(icon.src, manifestURL).href, pixels);
  }
  console.log("ok   standalone launch and Home Screen icons");
};
