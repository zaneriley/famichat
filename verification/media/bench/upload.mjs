// What does the sender's browser hold while the original of a movie goes
// up? Run with NO test driver attached to the browser.
//
//   node verification/media/bench/upload.mjs MOVIE [ASSETS] [release]
//
// MOVIE is a movie the core accepts. ASSETS is the built static directory
// (backend/priv/static; another commit's build to compare). With `release`
// the page empties each segment when its PUT is done (`transfer(0)`): the
// rejected media round M12, kept here because it shows a trap. The page
// then grows without end: the browser still holds the body, and no longer
// counts it toward its next collection.
//
// Why no driver: a browser that Playwright drives keeps the body of every
// request for the driver, so the page grows by about one megabyte for each
// megabyte it uploads. That is the driver's memory, and no person's
// browser has it. So this bench starts Chromium by hand on a page that
// does the sender's steps itself:
//
//   1. the real seal worker (/js/seal_worker.js) reads, cleans and seals
//      the movie, as in the app;
//   2. the page asks for each sealed segment and PUTs it to this script,
//      which throws it away (attachments.js `sealMovie` and `upload` do
//      the same; the loop is copied here, so check it against them when
//      they change).
//
// It prints the resident memory of the page's process and of the browser's
// main process, read from /proc each 100 ms: the peak, and one value for
// each 50 segments. Not in it: the display copy (movie_worker), the
// server, the network. The movie comes to the page from this script, so
// the browser's main process holds one more copy of it than in the app.
import { spawn } from "node:child_process";
import {
  createReadStream,
  mkdtempSync,
  readFileSync,
  readdirSync,
  rmSync,
  statSync,
} from "node:fs";
import { createServer } from "node:http";
import { createRequire } from "node:module";
import { tmpdir } from "node:os";
import { dirname, extname, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const movie = process.argv[2];
const assets = resolve(
  process.argv[3] ?? resolve(here, "../../../backend/priv/static"),
);
const release = process.argv[4] === "release";
if (!movie) {
  console.error("usage: upload.mjs MOVIE [ASSETS] [release]");
  process.exit(2);
}

const page = `<!doctype html><script type="module">
const release = ${release};
const say = (what) => fetch("/say?" + encodeURIComponent(JSON.stringify(what)));
try {
  const file = new File([await (await fetch("/movie")).blob()], "movie.mp4");
  await say({ start: true });
  const worker = new Worker("/js/seal_worker.js");
  let done = null;
  worker.onmessage = ({ data }) => done(data);
  const ask = (message) =>
    new Promise((d) => { done = d; worker.postMessage({ id: 1, ...message }); });
  const t0 = performance.now();
  const { made, error } = await ask({ file });
  if (!made) throw new Error(error);
  const sealed = performance.now() - t0;
  let n = 0;
  for (;;) {
    const answer = await ask({ next: true });
    if (answer.error) throw new Error(answer.error);
    if (answer.segment === null) break;
    const put = await fetch("/put", { method: "PUT", body: answer.segment });
    if (put.status !== 204) throw new Error("put");
    if (release) answer.segment.buffer.transfer?.(0);
    if (++n % 50 === 0) await say({ mark: n });
  }
  await say({ end: true, segments: n, first_ms: Math.round(sealed), all_ms: Math.round(performance.now() - t0) });
} catch (error) {
  await say({ end: true, error: String(error?.message ?? error) });
}
</script>`;

const types = { ".js": "text/javascript", ".wasm": "application/wasm" };
let profile = null;
const rss = () => {
  const now = { page: 0, browser: 0 };
  for (const pid of readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const cmd = readFileSync(`/proc/${pid}/cmdline`, "utf8");
      if (!cmd.includes(profile)) continue;
      const stat = readFileSync(`/proc/${pid}/stat`, "utf8");
      const pages = Number(
        stat.slice(stat.lastIndexOf(")") + 2).split(" ")[21],
      );
      const mib = (pages * 4096) / 1048576;
      if (cmd.includes("--type=renderer")) now.page = Math.max(now.page, mib);
      else if (!cmd.includes("--type=")) now.browser = mib;
    } catch {
      // The process ended.
    }
  }
  return now;
};

const peak = { page: 0, browser: 0 };
const marks = [];
let started = false;
let finish = null;
const finished = new Promise((d) => {
  finish = d;
});
const server = createServer((request, reply) => {
  const url = new URL(request.url, "http://x");
  if (request.method === "PUT") {
    request.on("data", () => {});
    request.on("end", () => reply.writeHead(204).end());
  } else if (url.pathname === "/") {
    reply.writeHead(200, { "content-type": "text/html" }).end(page);
  } else if (url.pathname === "/movie") {
    reply.writeHead(200, {
      "content-type": "video/mp4",
      "content-length": statSync(movie).size,
    });
    createReadStream(movie).pipe(reply);
  } else if (url.pathname === "/say") {
    const said = JSON.parse(decodeURIComponent(url.search.slice(1)));
    if (said.start) started = true;
    if (said.mark) marks.push(Math.round(rss().page));
    reply.writeHead(204).end();
    if (said.end) finish(said);
  } else {
    const file = resolve(assets, `.${url.pathname}`);
    try {
      if (!file.startsWith(assets)) throw new Error("outside");
      const bytes = readFileSync(file);
      reply
        .writeHead(200, { "content-type": types[extname(file)] ?? "text/plain" })
        .end(bytes);
    } catch {
      reply.writeHead(404).end();
    }
  }
});
await new Promise((d) => server.listen(0, "127.0.0.1", d));
profile = mkdtempSync(resolve(tmpdir(), "upload-bench-"));
const require = createRequire(import.meta.url);
let playwright;
try {
  playwright = require("playwright");
} catch {
  playwright = createRequire(resolve(here, "../../../backend/assets/x.js"))(
    "playwright",
  );
}
const child = spawn(
  playwright.chromium.executablePath(),
  [
    "--headless=new",
    "--no-sandbox",
    "--no-proxy-server",
    `--user-data-dir=${profile}`,
    `http://127.0.0.1:${server.address().port}/`,
  ],
  { stdio: "ignore" },
);
const timer = setInterval(() => {
  if (!started) return;
  const now = rss();
  peak.page = Math.max(peak.page, now.page);
  peak.browser = Math.max(peak.browser, now.browser);
}, 100);
const said = await finished;
clearInterval(timer);
child.kill();
server.close();
console.log(
  JSON.stringify({
    movie_mib: Math.round(statSync(movie).size / 1048576),
    page_release: release,
    ...said,
    page_peak_mib: Math.round(peak.page),
    browser_peak_mib: Math.round(peak.browser),
    page_each_50_mib: marks,
  }),
);
setTimeout(() => {
  rmSync(profile, { recursive: true, force: true });
  process.exit(said.error ? 1 : 0);
}, 1000);
