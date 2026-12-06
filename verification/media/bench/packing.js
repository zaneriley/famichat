const { chromium } = require("playwright");
const fs = require("fs");
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage();
  await page.goto("http://localhost:8101/js/packing/run.js");
  for (const f of process.argv.slice(2)) {
    const bytes = [...fs.readFileSync(f)];
    const r = await page.evaluate(async (bytes) => {
      const { load } = await import("/js/packing/run.js");
      const wasm = await (await fetch("/js/packing/famichat_packing.wasm")).arrayBuffer();
      const m = await load(wasm);
      const jpeg = new Uint8Array(bytes);
      let t = performance.now(); const packed = m.pack(jpeg); const pack = performance.now() - t;
      t = performance.now(); const back = m.unpack(packed); const unpack = performance.now() - t;
      const same = back.length === jpeg.length && back.every((b, i) => b === jpeg[i]);
      return { size: jpeg.length, packed: packed.length, pack, unpack, same };
    }, bytes);
    console.log(JSON.stringify({ file: f.split("/").pop(), ...r, pct: +(100 * (r.packed / r.size - 1)).toFixed(1), pack: Math.round(r.pack), unpack: Math.round(r.unpack) }));
  }
  await browser.close();
})();
