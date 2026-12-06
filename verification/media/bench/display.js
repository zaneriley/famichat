const { chromium } = require("playwright");
const fs = require("fs");
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.goto("http://localhost:8101/js/packing/run.js");
  const rows = [];
  for (const f of process.argv.slice(2)) {
    const name = f.split("/").pop().replace(/\.\w+$/, "");
    await page.evaluate(async (b64) => {
      const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
      window.bitmap = await createImageBitmap(new Blob([bytes], { type: "image/jpeg" }));
    }, fs.readFileSync(f).toString("base64"));
    const settings = [];
    for (const side of [1280, 1600, 2048]) {
      settings.push([side, "image/png", 1]);
      for (const q of [0.6, 0.7, 0.8, 0.9]) settings.push([side, "image/webp", q]);
      for (const q of [0.7, 0.82, 0.9]) settings.push([side, "image/jpeg", q]);
      settings.push([side, "image/avif", 0.6]);
    }
    for (const [side, type, q] of settings) {
      const r = await page.evaluate(async ([side, type, q]) => {
        const bitmap = window.bitmap;
        const s = Math.min(1, side / Math.max(bitmap.width, bitmap.height));
        const w = Math.round(bitmap.width * s), h = Math.round(bitmap.height * s);
        const t = performance.now();
        const c = new OffscreenCanvas(w, h);
        const g = c.getContext("2d");
        g.imageSmoothingQuality = "high";
        g.drawImage(bitmap, 0, 0, w, h);
        const blob = await c.convertToBlob({ type, quality: q });
        const ms = performance.now() - t;
        const buf = new Uint8Array(await blob.arrayBuffer());
        let bin = ""; for (let i = 0; i < buf.length; i += 32768) bin += String.fromCharCode(...buf.subarray(i, i + 32768));
        return { got: blob.type, w, h, ms, b64: btoa(bin) };
      }, [side, type, q]);
      const file = `/tmp/r3/${name}-${side}-${type.split("/")[1]}-${q}.${r.got.split("/")[1]}`;
      const buf = Buffer.from(r.b64, "base64");
      fs.writeFileSync(file, buf);
      rows.push({ name, side, asked: type, got: r.got, q, w: r.w, h: r.h, ms: Math.round(r.ms), size: buf.length, file });
    }
  }
  fs.writeFileSync("/tmp/r3/rows.json", JSON.stringify(rows, null, 1));
  await browser.close();
})();
