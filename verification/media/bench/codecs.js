const { chromium } = require("playwright");
const fs = require("fs");
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  page.on("console", (m) => m.type() === "error" && console.log("console:", m.text()));
  await page.goto("http://localhost:8200/bench.html");
  await page.waitForFunction(() => window.ready);
  const rows = JSON.parse(fs.readFileSync("/tmp/r3/rows.json"));
  const settings = [
    ["jpeg", "mozjpeg", { quality: 60 }], ["jpeg", "mozjpeg", { quality: 70 }], ["jpeg", "mozjpeg", { quality: 75 }], ["jpeg", "mozjpeg", { quality: 80 }],
    ["webp", "libwebp m4", { quality: 70 }], ["webp", "libwebp m4", { quality: 80 }],
    ["webp", "libwebp m6 sharp", { quality: 75, method: 6, use_sharp_yuv: 1 }],
    ["avif", "aom s6", { quality: 40 }], ["avif", "aom s6", { quality: 50 }], ["avif", "aom s6", { quality: 60 }],
    ["avif", "aom s8", { quality: 50, speed: 8 }],
  ];
  for (const f of process.argv.slice(2)) {
    const name = f.split("/").pop().replace(/\.\w+$/, "");
    await page.evaluate(async (b64) => {
      const bytes = Uint8Array.from(atob(b64), (c) => c.charCodeAt(0));
      window.bitmap = await createImageBitmap(new Blob([bytes], { type: "image/jpeg" }));
    }, fs.readFileSync(f).toString("base64"));
    for (const side of [1280, 1600]) for (const [codec, label, opts] of settings) {
      const r = await page.evaluate(async ([side, codec, opts]) => {
        const b = window.bitmap;
        const s = Math.min(1, side / Math.max(b.width, b.height));
        const w = Math.round(b.width * s), h = Math.round(b.height * s);
        const t = performance.now();
        const c = new OffscreenCanvas(w, h); const g = c.getContext("2d");
        g.imageSmoothingQuality = "high"; g.drawImage(b, 0, 0, w, h);
        const out = new Uint8Array(await window.encoders[codec](g.getImageData(0, 0, w, h), opts));
        const ms = performance.now() - t;
        let bin = ""; for (let i = 0; i < out.length; i += 32768) bin += String.fromCharCode(...out.subarray(i, i + 32768));
        return { w, h, ms, b64: btoa(bin) };
      }, [side, codec, opts]);
      const q = opts.quality;
      const file = `/tmp/r3/${name}-${side}-${label.replace(/ /g, "_")}-${q}.${codec}`;
      const buf = Buffer.from(r.b64, "base64");
      fs.writeFileSync(file, buf);
      rows.push({ name, side, asked: `wasm/${codec}`, got: `wasm/${codec}`, label, q, w: r.w, h: r.h, ms: Math.round(r.ms), size: buf.length, file });
      console.log(name, side, label, q, buf.length, Math.round(r.ms));
    }
  }
  fs.writeFileSync("/tmp/r3/rows.json", JSON.stringify(rows, null, 1));
  await browser.close();
})();
