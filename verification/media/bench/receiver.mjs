// The most memory that the browser takes while it receives the original
// of a movie (media round M5, verification/media/loop.md): the page's own
// `fetchFile` (encrypted_chat.js) in headless Chromium, with a real
// IndexedDB store and the object URL of the save link, as the chat page
// does it. No app server: this script seals a file of SIZE MiB and serves
// its segments.
//
// "peak_mib" is the most resident memory of all processes of the browser
// (sampled each 50 ms from /proc), above what they had before the
// download; "page_peak_mib" is the same for the page's own process only.
// A Blob's bytes are held by the browser, not by the page, and the browser
// moves large Blobs to the disk: so both numbers are given.
//
// Usage: node verification/media/bench/receiver.mjs [SIZE, default 128] [ASSETS]
// ASSETS is a backend/assets folder (default: this repository's), so that
// another commit's page code can be measured with the same script.
// Prints one JSON line.
import { execSync } from "node:child_process";
import { mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const mib = Number(process.argv[2] ?? 128);
const assets = resolve(process.argv[3] ?? resolve(here, "../../../backend/assets"));
const require = createRequire(resolve(assets, "package.json"));
const esbuild = require("esbuild");
const { chromium } = createRequire(import.meta.url)("playwright");

const MIB = 1 << 20;
const STEP = MIB + 16;
const core = await import(resolve(assets, "wasm/core/famichat_mls_core.js"));
const wasm = readFileSync(resolve(assets, "wasm/core/famichat_mls_core_bg.wasm"));
core.initSync({ module: wasm });
const { sealFile } = await import(resolve(assets, "js/seal.js"));
const file = new Uint8Array(mib * MIB);
for (let i = 0; i < file.length; i += 4096) file[i] = i >>> 12;
const sealed = await sealFile(core, file);
const b64 = (bytes) => Buffer.from(bytes).toString("base64");
const ref = {
  blob: "bench",
  key: b64(sealed.key),
  sha256: b64(sealed.sha256),
  size: file.length,
  packing: null,
  mime: "video/mp4",
  name: "movie.mp4",
  // The receiver plays the display copy, never this file.
  display: { blob: "copy" },
};

const entry = `
import { fetchFile, openStore } from ${JSON.stringify(resolve(assets, "js/encrypted_chat.js"))};
import * as core from ${JSON.stringify(resolve(assets, "wasm/core/famichat_mls_core.js"))};
window.run = async (ref) => {
  await core.default({ module_or_path: "/core.wasm" });
  // The page's own store (IndexedDB, and files on the disk where the page
  // code has them).
  const store = await openStore();
  const api = async (_method, path) => {
    const got = await fetch("/seg/" + path.split("/").pop());
    return { status: got.status, body: new Uint8Array(await got.arrayBuffer()) };
  };
  const t = performance.now();
  const got = await fetchFile(api, core, store, ref);
  // The save link, as the page makes it.
  window.link = URL.createObjectURL(new Blob([got], { type: "application/octet-stream" }));
  const ms = Math.round(performance.now() - t);
  // The file as it would be saved: its length and one byte of it (the
  // whole is not read here: that would be this script's memory, not the
  // page's).
  const saved = new Blob([got]);
  const probe = new Uint8Array(await saved.slice(4096 * 7, 4096 * 7 + 1).arrayBuffer())[0];
  return { ms, kind: got instanceof File ? "file on the disk" : got instanceof Blob ? "Blob" : "bytes", saved: saved.size, probe };
};
`;
const built = await esbuild.build({
  stdin: { contents: entry, resolveDir: resolve(assets, "js"), loader: "js" },
  bundle: true,
  format: "esm",
  write: false,
  logLevel: "silent",
});
const bundle = built.outputFiles[0].contents;

const server = createServer((request, response) => {
  const send = (type, body) => {
    response.writeHead(200, { "content-type": type });
    response.end(body);
  };
  if (request.url === "/")
    return send("text/html", '<script type="module" src="/bundle.js"></script>');
  if (request.url === "/bundle.js") return send("text/javascript", bundle);
  if (request.url === "/core.wasm") return send("application/wasm", wasm);
  const n = Number(request.url.split("/").pop());
  send("application/octet-stream", sealed.blob.subarray(n * STEP, (n + 1) * STEP));
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));

// Resident memory (MiB) of each process below `root`.
function resident(root) {
  const out = new Map();
  const parent = new Map();
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
      const rest = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      parent.set(Number(pid), { ppid: Number(rest[1]), pages: Number(rest[21]) });
    } catch {}
  }
  const below = (pid) => {
    for (let p = pid; p && parent.has(p); p = parent.get(p).ppid)
      if (p === root) return true;
    return false;
  };
  for (const [pid, { pages }] of parent)
    if (below(pid)) out.set(pid, (pages * 4096) / MIB);
  return out;
}

// A profile on the disk, as a person's browser has: a page without one
// (a private window) keeps IndexedDB, files and the HTTP cache in memory.
const profile = mkdtempSync(resolve(tmpdir(), "receiver-bench-"));
const browser = await chromium.launchPersistentContext(profile);
const page = await browser.newPage();
// A page that dies gives no result: say so, and stop.
page.on("crash", () => {
  console.log(JSON.stringify({ file_mib: mib, result: "the page crashed" }));
  process.exit(2);
});
if (process.env.BENCH_LOG) {
  page.on("console", (m) => console.error("page:", m.text()));
  page.on("pageerror", (e) => console.error("page error:", e.message));
}
await page.goto(`http://127.0.0.1:${server.address().port}/`);
await page.waitForFunction(() => typeof window.run === "function");
const root = Number(
  execSync(`pgrep -P ${process.pid} -f chrom | head -1`).toString().trim() ||
    process.pid,
);
const sum = (m) => [...m.values()].reduce((a, b) => a + b, 0);
const before = resident(root);
let peak = 0;
let pagePeak = 0;
// The most of each kind of process (page, network, storage, browser).
const kinds = new Map();
const kindOf = (pid) => {
  try {
    const line = readFileSync(`/proc/${pid}/cmdline`, "utf8");
    const type = /--type=([a-z-]+)/.exec(line)?.[1] ?? "browser";
    const sub = /--utility-sub-type=([A-Za-z.]+)/.exec(line)?.[1];
    return sub ? sub.split(".").slice(-2).join(".") : type;
  } catch {
    return "gone";
  }
};
const timer = setInterval(() => {
  const now = resident(root);
  peak = Math.max(peak, sum(now) - sum(before));
  for (const [pid, value] of now) {
    const grew = value - (before.get(pid) ?? 0);
    pagePeak = Math.max(pagePeak, grew);
    const kind = kindOf(pid);
    kinds.set(kind, Math.max(kinds.get(kind) ?? 0, Math.round(grew)));
  }
}, 50);
const result = await page.evaluate((r) => window.run(r), ref);
clearInterval(timer);
await browser.close();
server.close();
rmSync(profile, { recursive: true, force: true });
const ok = result.saved === file.length && result.probe === 7;
console.log(
  JSON.stringify({
    file_mib: mib,
    given_as: result.kind,
    ms: result.ms,
    peak_mib: Math.round(peak),
    largest_process_peak_mib: Math.round(pagePeak),
    by_process_mib: Object.fromEntries(kinds),
    saved_same: ok,
  }),
);
if (!ok) process.exit(1);
