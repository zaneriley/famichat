// The page's own `prepare` (attachments.js) in a real browser, on the
// corpus files of media rounds M7 to M10: what the browser shows or plays
// from the file to send is what it shows or plays from the picked file.
// No app server: this script serves the page code and the client core.
//
// For each file it fails (exit 1) when:
//   - a planted word (place, name, camera) is left in the bytes to send;
//   - a still picture (WebP, BMP, ICO) does not draw to the same pixels,
//     or to another size, in the browser or by Pillow (a second decoder,
//     which reads see-through pixels with alpha apart);
//   - an animation (WebP, GIF) does not decode to the same frames with the
//     same times, or does not play the same number of times;
//   - the MP3 does not decode to the same samples;
//   - a PDF is not the bytes that the PDF module writes for it (the page
//     must give it to its worker), or a locked or signed PDF is changed;
//   - the type to send is not the one in the table below, or the file to
//     send is larger than the limit there (BMP: than the picked file).
// Controls (each must be seen, or the comparisons prove nothing): a JPEG
// copy of quality 0.9 of each still picture, an animation without its last
// frame, and the sound with one frame less must all differ.
//
// Usage: node verification/media/browser/prepare.mjs   (prints one JSON
// line for each file)
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const assets = resolve(here, "../../../backend/assets");
const corpus = resolve(here, "../corpus");
const esbuild = createRequire(resolve(assets, "package.json"))("esbuild");
// Playwright: the one that has its browser here (NODE_PATH in CI), else
// the one of the assets packages.
const { chromium } = (() => {
  try {
    return createRequire(import.meta.url)("playwright");
  } catch {
    return createRequire(resolve(assets, "package.json"))("playwright");
  }
})();

// name, the type the browser gives, the type to send, how it is compared.
const FILES = [
  ["webp-photo.webp", "image/webp", "image/webp", "still"],
  ["webp-drawing.webp", "image/webp", "image/webp", "still"],
  ["webp-moving.webp", "image/webp", "image/webp", "moving"],
  ["gif-moving.gif", "image/gif", "image/gif", "moving"],
  ["bmp-scan.bmp", "image/bmp", "image/png", "still"],
  // See-through pixels (alphas from 3 to 255): a PNG with the same pixels,
  // alpha apart, by Pillow's reading; the canvas does not give that (the
  // control below). The BMP has planted words after its pixels.
  ["bmp-alpha.bmp", "image/bmp", "image/png", "still"],
  ["ico-alpha.ico", "image/x-icon", "image/png", "still"],
  ["mp3-voice.mp3", "audio/mpeg", "audio/mpeg", "sound"],
  // M13: the page gives a PDF to its worker (/js/pdf/worker.js). What
  // comes back must be what the module writes; pdf_check.py (check.sh)
  // checks that output for metadata and for the same pages.
  ["pdf-report.pdf", "application/pdf", "application/pdf", "pdf"],
  ["pdf-locked.pdf", "application/pdf", "application/pdf", "bytes"],
  ["pdf-signed.pdf", "application/pdf", "application/pdf", "bytes"],
];
const PLANTED = ["PLANTED", "35.6586", "139.7454", "Tokyo", "iPhone"];

const entry = `
import { prepare } from ${JSON.stringify(resolve(assets, "js/attachments.js"))};
import * as core from ${JSON.stringify(resolve(assets, "wasm/core/famichat_mls_core.js"))};

const same = (a, b) => a.length === b.length && a.every((v, i) => v === b[i]);

// The pixels that the browser draws (RGBA), turned as the file says.
async function still(bytes, type) {
  const bitmap = await createImageBitmap(new Blob([bytes], { type }), { imageOrientation: "from-image" });
  const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
  const context = canvas.getContext("2d");
  context.drawImage(bitmap, 0, 0);
  return { width: bitmap.width, height: bitmap.height, pixels: context.getImageData(0, 0, bitmap.width, bitmap.height).data };
}

// Every frame of an animation: pixels and time; and the number of plays.
async function moving(bytes, type, drop = 0) {
  const decoder = new ImageDecoder({ data: bytes, type });
  await decoder.tracks.ready;
  await decoder.completed;
  const track = decoder.tracks.selectedTrack;
  const frames = [];
  for (let i = 0; i < track.frameCount - drop; i += 1) {
    const { image } = await decoder.decode({ frameIndex: i });
    const canvas = new OffscreenCanvas(image.displayWidth, image.displayHeight);
    const context = canvas.getContext("2d");
    context.drawImage(image, 0, 0);
    frames.push({ time: image.duration, pixels: context.getImageData(0, 0, canvas.width, canvas.height).data });
    image.close();
  }
  return { plays: track.repetitionCount, frames };
}
const sameMoving = (a, b) =>
  a.plays === b.plays && a.frames.length === b.frames.length &&
  a.frames.every((f, i) => f.time === b.frames[i].time && same(f.pixels, b.frames[i].pixels));

async function sound(bytes) {
  const context = new OfflineAudioContext(1, 1, 44100);
  const audio = await context.decodeAudioData(bytes.slice().buffer);
  return Array.from({ length: audio.numberOfChannels }, (_, c) => audio.getChannelData(c));
}
const sameSound = (a, b) => a.length === b.length && a.every((c, i) => same(c, b[i]));

window.run = async (name, type, how, base64) => {
  await core.default({ module_or_path: "/core.wasm" });
  const picked = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
  const ready = await prepare(new File([picked], name, { type }), core);
  const sent = ready.bytes;
  const out = { name, picked: picked.length, sent: sent.length, mime: ready.mime, sent_name: ready.name, width: ready.width, height: ready.height };
  out.text = new TextDecoder("latin1").decode(sent);
  out.base64 = btoa(Array.from(sent, (b) => String.fromCharCode(b)).join(""));
  if (how === "bytes") {
    out.same = same(picked, sent);
    out.control = true;
  } else if (how === "pdf") {
    // Compared outside the page, with the module's own output.
    out.same = true;
    out.control = !same(picked, sent);
  } else if (how === "still") {
    const a = await still(picked, type);
    const b = await still(sent, ready.mime);
    out.size = [b.width, b.height];
    out.same = a.width === b.width && a.height === b.height && same(a.pixels, b.pixels);
    const canvas = new OffscreenCanvas(a.width, a.height);
    canvas.getContext("2d").putImageData(new ImageData(a.pixels, a.width, a.height), 0, 0);
    const lossy = new Uint8Array(await (await canvas.convertToBlob({ type: "image/jpeg", quality: 0.9 })).arrayBuffer());
    out.control = !same(a.pixels, (await still(lossy, "image/jpeg")).pixels);
  } else if (how === "moving") {
    const a = await moving(picked, type);
    const b = await moving(sent, ready.mime);
    out.frames = b.frames.length;
    out.plays = b.plays;
    out.same = a.frames.length > 1 && sameMoving(a, b);
    out.control = !sameMoving(a, await moving(sent, ready.mime, 1));
  } else {
    const a = await sound(picked);
    const b = await sound(sent);
    out.samples = b[0].length;
    out.same = b[0].length > 1000 && sameSound(a, b);
    // The sound without its last frame (a frame of this file: 104 bytes).
    out.control = !sameSound(a, await sound(sent.slice(0, sent.length - 104)));
  }
  return out;
};
`;

const built = await esbuild.build({
  stdin: { contents: entry, resolveDir: assets, loader: "js" },
  bundle: true,
  format: "esm",
  write: false,
  logLevel: "silent",
});
const served = {
  "/b.js": [built.outputFiles[0].contents, "text/javascript"],
  "/core.wasm": [readFileSync(resolve(assets, "wasm/core/famichat_mls_core_bg.wasm")), "application/wasm"],
  "/js/draw_worker.js": [readFileSync(resolve(assets, "static/js/draw_worker.js")), "text/javascript"],
  "/js/pdf/worker.js": [readFileSync(resolve(assets, "wasm/pdf/worker.js")), "text/javascript"],
  "/js/pdf/run.js": [readFileSync(resolve(assets, "wasm/pdf/run.js")), "text/javascript"],
  "/js/pdf/famichat_pdf.wasm": [readFileSync(resolve(assets, "wasm/pdf/famichat_pdf.wasm")), "application/wasm"],
};
const pdfModule = await (await import(resolve(assets, "wasm/pdf/run.js"))).load(served["/js/pdf/famichat_pdf.wasm"][0]);
const server = createServer((request, response) => {
  const [body, type] = served[request.url] ?? ['<script type="module" src="/b.js"></script>', "text/html"];
  response.writeHead(200, { "content-type": type });
  response.end(body);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));

let failed = 0;
const browser = await chromium.launch();
const page = await browser.newPage();
page.on("pageerror", (error) => console.log("page error:", error.message));
await page.goto(`http://127.0.0.1:${server.address().port}/`);
await page.waitForFunction(() => typeof window.run === "function", null, { timeout: 20000 });
const work = mkdtempSync(resolve(tmpdir(), "prepare-"));
// Every pixel of both files as RGBA, by Pillow.
// -P and not -I: CI installs Pillow for the user, and -I does not look
// there (the first CI run of this check failed on that).
const pillow = (a, b) =>
  execFileSync("python3", ["-P", "-c", `
import sys
from PIL import Image
a, b = (Image.open(p).convert("RGBA") for p in sys.argv[1:3])
if a.size != b.size: print("sizes differ")
else:
    x, y = a.tobytes(), b.tobytes()
    n = sum(1 for i in range(0, len(x), 4) if x[i:i + 4] != y[i:i + 4])
    print("same" if n == 0 else f"{n} of {a.size[0] * a.size[1]} pixels differ")
`, a, b]).toString().trim();
// Control: Pillow must see what the canvas does to see-through pixels.
{
  const alpha = resolve(corpus, "bmp-alpha.bmp");
  const page2 = await browser.newPage();
  const png = await page2.evaluate(async (base64) => {
    const bytes = Uint8Array.from(atob(base64), (c) => c.charCodeAt(0));
    const bitmap = await createImageBitmap(new Blob([bytes], { type: "image/bmp" }));
    const canvas = new OffscreenCanvas(bitmap.width, bitmap.height);
    canvas.getContext("2d").drawImage(bitmap, 0, 0);
    const out = new Uint8Array(await (await canvas.convertToBlob({ type: "image/png" })).arrayBuffer());
    return btoa(Array.from(out, (b) => String.fromCharCode(b)).join(""));
  }, readFileSync(alpha).toString("base64"));
  await page2.close();
  writeFileSync(resolve(work, "canvas.png"), Buffer.from(png, "base64"));
  const seen = pillow(alpha, resolve(work, "canvas.png"));
  console.log(JSON.stringify({ control: "a PNG from the canvas of bmp-alpha.bmp", pillow: seen, result: seen === "same" ? "FAIL" : "pass" }));
  if (seen === "same") failed += 1;
}
for (const [name, type, sends, how] of FILES) {
  const picked = readFileSync(resolve(corpus, name));
  let out;
  try {
    out = await page.evaluate(([n, t, h, b]) => window.run(n, t, h, b), [name, type, how, picked.toString("base64")]);
  } catch (error) {
    out = { name, error: String(error.message ?? error).split("\n")[0] };
  }
  const problems = [];
  if (out.error) problems.push(out.error);
  else {
    const left = PLANTED.filter((word) => out.text.includes(word));
    delete out.text;
    // A second decoder, not the browser's (peer review 2026-12-11, R1:
    // the browser against itself does not see what its canvas loses).
    if (how === "still") {
      writeFileSync(resolve(work, "sent"), Buffer.from(out.base64, "base64"));
      out.pillow = pillow(resolve(corpus, name), resolve(work, "sent"));
      if (out.pillow !== "same") problems.push(`Pillow: ${out.pillow}`);
    }
    if (how === "pdf") {
      const module = pdfModule.clean(new Uint8Array(picked));
      if (module.what !== "clean" || !Buffer.from(module.bytes).equals(Buffer.from(out.base64, "base64")))
        problems.push("the page did not send what the PDF module writes");
    }
    delete out.base64;
    // A locked or signed PDF is the named exception of M13: it goes as it
    // is, so its metadata stays, and the line says so.
    const exception = how === "bytes" && name.endsWith(".pdf");
    if (exception) out.exception = "sent as it is: its metadata stays";
    else if (left.length) problems.push(`planted words left: ${left}`);
    if (out.mime !== sends) problems.push(`sent as ${out.mime}, not ${sends}`);
    if (!out.same) problems.push("the browser does not show or play the same");
    if (!out.control) problems.push("the control was not seen");
    if (out.sent > out.picked) problems.push("larger than the picked file");
  }
  failed += problems.length ? 1 : 0;
  console.log(JSON.stringify({ ...out, result: problems.length ? "FAIL" : "pass", problems }));
}
await browser.close();
server.close();
rmSync(work, { recursive: true, force: true });
process.exit(failed ? 1 : 0);
