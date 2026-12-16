// Video bench (video loop, verification/media/loop.md): two people in two
// browser contexts; A picks a movie, B receives it. Prints one JSON line:
// times in ms after the pick (A.* marks of the sender, B.seg_* network,
// B.play_* playback, B.stalls, B.stall_ms, B.stall_at [ms, video s]).
//
// Needs a running app with an empty database, Playwright, and PSQL (a
// psql command for the app's database) in the environment.
// Usage: node video.js --base URL --file MOVIE [--net phone] [--watch SECONDS]
//          [--channel chrome] [--early] [--memory]
//   --net phone: 10 Mbit/s up, 30 Mbit/s down, 40 ms.
//   --memory: each person in a browser of their own with a profile on the
//     disk (as a person's browser has; without one, Chromium keeps the
//     device store and files in memory). Reports A.peak_mib and B.peak_mib:
//     the most resident memory of all processes of that browser, each
//     100 ms from /proc, above what they had before the pick, until B has
//     the whole movie and A's copy is done; and the same by kind of
//     process. The received movie is then not read back (that would hold
//     it in memory): only its size is reported.
const { chromium } = require("playwright");
const { execSync, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const CHECK = path.join(__dirname, "../check.py");
// Media spec R4 budgets, in milliseconds after B's page shows the message.
const BUDGET = { blur: 100, display: 1000 };
// Photo loop ratchet (verification/media/loop.md): the display copy's blob
// for this photo, sealed and padded.
const DISPLAY_BLOB_LIMIT = Number(process.env.DISPLAY_BLOB_LIMIT || 245000);

const arg = (name, dflt) => {
  const i = process.argv.indexOf(`--${name}`);
  return i < 0 ? dflt : process.argv[i + 1];
};
const base = arg("base", "http://localhost:8101");
const PSQL = process.env.PSQL || "docker exec pg psql -U famichat -d browser_test";
const sql = (q) => execSync(`${PSQL} -At -c "${q}"`, { encoding: "utf8" }).trim();

const CAPTION = "grandma at the lake";
const PLACE_TEXT = "+35.6586+139.7454";

// A phone movie's boxes, with the place as an Android "\u00A9xyz" box and as an
// iPhone "com.apple.quicktime.location.ISO6709" item.
function phoneMovie() {
  const be32 = (n) => [n >>> 24, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
  const box = (name, ...parts) => {
    const body = parts.flatMap((p) => (typeof p === "string" ? [...Buffer.from(p, "latin1")] : [...p]));
    return [...be32(8 + body.length), ...Buffer.from(name, "latin1"), ...body];
  };
  const place = `${PLACE_TEXT}+012.000/`;
  const keys = box("keys", [0, 0, 0, 0], be32(2), box("mdta", "com.apple.quicktime.location.ISO6709"), box("mdta", "com.apple.quicktime.make"));
  const item = (n, text) => [...be32(24 + text.length), ...be32(n), ...box("data", [0, 0, 0, 1, 0, 0, 0, 0], text)];
  return Buffer.from([
    ...box("ftyp", "qt  ", [0, 0, 0, 0], "qt  "),
    ...box("moov", box("mvhd", new Uint8Array(100)), box("udta", box("\u00A9xyz", [0, 17, 0x15, 0xc7], `${PLACE_TEXT}/`)), box("meta", box("hdlr", new Uint8Array(24)), keys, box("ilst", item(1, place), item(2, "Apple")))),
    ...box("mdat", new Uint8Array(64)),
  ]);
}
const failures = [];
const check = (ok, what) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures.push(what);
};

const MEMORY = process.argv.includes("--memory");
const MIB = 1 << 20;

// Resident memory (MiB) of each process below `root` (as receiver.mjs).
function resident(root) {
  const all = new Map();
  for (const pid of fs.readdirSync("/proc").filter((d) => /^\d+$/.test(d))) {
    try {
      const stat = fs.readFileSync(`/proc/${pid}/stat`, "utf8");
      const rest = stat.slice(stat.lastIndexOf(")") + 2).split(" ");
      all.set(Number(pid), { ppid: Number(rest[1]), pages: Number(rest[21]) });
    } catch {}
  }
  const below = (pid) => {
    for (let p = pid; p && all.has(p); p = all.get(p).ppid) if (p === root) return true;
    return false;
  };
  const out = new Map();
  for (const [pid, { pages }] of all) if (below(pid)) out.set(pid, (pages * 4096) / MIB);
  return out;
}
const kindOfProcess = (pid) => {
  try {
    const line = fs.readFileSync(`/proc/${pid}/cmdline`, "utf8");
    const type = /--type=([a-z-]+)/.exec(line)?.[1] ?? "browser";
    const sub = /--utility-sub-type=([A-Za-z.]+)/.exec(line)?.[1];
    return sub ? sub.split(".").slice(-2).join(".") : type;
  } catch { return "gone"; }
};
// Watches the browser whose profile is `dir`: `stop()` gives the peaks.
function watchMemory(dir) {
  const root = Number(execSync(`pgrep -f -- "--user-data-dir=${dir}" | head -1`).toString().trim());
  const sum = (m) => [...m.values()].reduce((x, y) => x + y, 0);
  const before = resident(root);
  let peak = 0;
  const kinds = new Map();
  // The memory each 5 s, to see what grows with the movie's length.
  const each = [];
  let ticks = 0;
  const timer = setInterval(() => {
    const now = resident(root);
    peak = Math.max(peak, sum(now) - sum(before));
    if (ticks++ % 50 === 0) each.push(Math.round(sum(now) - sum(before)));
    for (const [pid, value] of now) {
      const kind = kindOfProcess(pid);
      kinds.set(kind, Math.max(kinds.get(kind) ?? 0, Math.round(value - (before.get(pid) ?? 0))));
    }
  }, 100);
  return { stop: () => { clearInterval(timer); return { peak: Math.round(peak), kinds: Object.fromEntries(kinds), each }; } };
}

async function signIn(browser, who, invite) {
  // --memory: `browser` is that person's own context with a profile.
  const ctx = browser.newContext ? await browser.newContext() : browser;
  // --trace FILE: each socket frame and fetch of both people, in ms after
  // the pick (the photo loop's timeline).
  if (arg("trace", null)) await ctx.addInitScript(() => {
    window.__ws = [];
    const at = () => performance.timeOrigin + performance.now();
    const Socket = window.WebSocket;
    window.WebSocket = class extends Socket {
      constructor(...args) {
        super(...args);
        this.addEventListener("message", (e) => window.__ws.push([at(), "in", String(e.data).slice(0, 90)]));
      }
      send(data) { window.__ws.push([at(), "out", String(data).slice(0, 90)]); return super.send(data); }
    };
    document.addEventListener("change", (e) => window.__ws.push([at(), "page", `change ${e.target.id}`]), true);
  });
  const p = await ctx.newPage();
  const cdp = await ctx.newCDPSession(p);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
  p.on("console", (m) => { if (m.type() === "error" || m.type() === "warning") console.log(`  [${who} console] ${m.text()}`); });
  if (!invite) {
    await p.goto(`${base}/`, { waitUntil: "networkidle" });
    await p.locator("input[type=text]").nth(0).fill("Ann");
    await p.locator("input[type=text]").nth(1).fill("The Lakes");
    await p.locator("form button").first().click(); await p.waitForTimeout(1500);
    await p.getByRole("button", { name: /passkey/i }).click(); await p.waitForTimeout(3000);
    await p.getByRole("button", { name: /invite/i }).click(); await p.waitForTimeout(800);
    p.invite = (await p.locator("input[type=text]").first().inputValue()).replace(/^https?:\/\/[^/]+/, base);
  } else {
    await p.goto(invite, { waitUntil: "networkidle" });
    await p.locator("#username").fill("Ben");
    await p.locator("form button").first().click(); await p.waitForTimeout(1500);
    await p.getByRole("button", { name: /passkey/i }).click(); await p.waitForTimeout(3500);
  }
  await p.goto(`${base}/en`, { waitUntil: "networkidle" });
  return p;
}


// Video loop R0: one movie per run. Prints JSON with times (ms after pick).
(async () => {
  const file = arg("file", null);
  // --memory: the bench does not hold the movie either.
  const bytes = MEMORY ? { length: fs.statSync(file).size } : fs.readFileSync(file);
  // --channel chrome: the installed Chrome (hardware encoder, HEVC) in
  // place of the test Chromium.
  const options = { ...(arg("channel", null) ? { channel: arg("channel", null) } : {}), ...(process.env.BENCH_GC ? { args: ["--js-flags=--expose-gc"] } : {}) };
  const profiles = MEMORY ? ["A", "B"].map((who) => fs.mkdtempSync(path.join(os.tmpdir(), `video-bench-${who}-`))) : [];
  const browser = MEMORY ? null : await chromium.launch(options);
  const own = MEMORY ? await Promise.all(profiles.map((dir) => chromium.launchPersistentContext(dir, options))) : [browser, browser];
  const a = await signIn(own[0], "A", null);
  const b = await signIn(own[1], "B", a.invite);
  await a.reload({ waitUntil: "networkidle" });
  await b.reload({ waitUntil: "networkidle" });
  await a.waitForTimeout(1500);
  if (arg("net", null) === "phone") {
    for (const p of [a, b]) {
      const cdp = await p.context().newCDPSession(p);
      await cdp.send("Network.emulateNetworkConditions", { offline: false, latency: 40, downloadThroughput: 30e6 / 8, uploadThroughput: 10e6 / 8 });
    }
  }
  await b.evaluate(() => {
    window.__seen = {};
    const note = (k) => { if (!(k in window.__seen)) window.__seen[k] = performance.timeOrigin + performance.now(); };
    new MutationObserver(() => {
      if (document.querySelector("[data-encrypted-seq] .ac-attachment, [data-encrypted-seq] a.ac-attachment-file, [data-encrypted-seq] video")) note("message");
      if (document.querySelector("a.ac-attachment-file")) note("link");
      if (document.querySelector("video")) note("video");
      if (document.querySelector("img.ac-attachment-picture[data-copy=inline]")) note("still");
    }).observe(document.body, { subtree: true, childList: true, attributes: true });
  });
  b.on("console", (m) => { if (m.type() !== "log") console.log("  [B " + m.type() + "] " + m.text().slice(0, 300)); });
  b.on("pageerror", (e) => console.log("  [B pageerror] " + String(e).slice(0, 300)));
  a.on("pageerror", (e) => console.log("  [A pageerror] " + String(e).slice(0, 300)));
  // Network fronts: A's segment uploads, B's segment downloads (epoch ms).
  const net = {};
  const first = (k, t) => { if (!(k in net)) net[k] = t; };
  for (const [who, p] of [["A", a], ["B", b]]) {
    p.on("request", (r) => {
      if (!/\/blobs\/[^/]+\/segments\//.test(r.url())) return;
      first(`${who}.seg_${r.method()}_start`, Date.now());
    });
    p.on("response", (r) => {
      if (!/\/blobs\/[^/]+\/segments\//.test(r.url())) return;
      first(`${who}.seg_${r.request().method()}_ttfb`, Date.now());
    });
    p.on("requestfinished", (r) => {
      if (!/\/blobs\/[^/]+\/segments\//.test(r.url())) return;
      net[`${who}.seg_${r.method()}_last`] = Date.now();
    });
  }
  // Playback on B (when the page shows a <video>): first frame, playing,
  // each stall (waiting -> playing) and its length.
  await b.evaluate((early) => {
    window.__early = early;
    window.__play = { stalls: 0, stall_ms: 0 };
    const at = () => performance.timeOrigin + performance.now();
    const hook = (v) => {
      if (v.__hooked) return;
      v.__hooked = true;
      v.muted = true;
      v.play?.().catch(() => {});
      let waitAt = null;
      v.addEventListener("loadeddata", () => { window.__play.loadeddata ??= at(); });
      // The first frame shown (requestVideoFrameCallback), and every frame
      // after it: gaps in presentedFrames are dropped frames.
      if (v.requestVideoFrameCallback) {
        const each = (_now, meta) => {
          window.__play.first_frame ??= at();
          window.__play.frames = meta.presentedFrames;
          window.__play.last_frame = at();
          v.requestVideoFrameCallback(each);
        };
        v.requestVideoFrameCallback(each);
      }
      v.addEventListener("playing", () => {
        window.__play.playing ??= at();
        if (waitAt) { window.__play.stall_ms += at() - waitAt; waitAt = null; }
      });
      v.addEventListener("waiting", () => {
        // The wait right after the --early jump is the jump, not a stall.
        if (window.__play.early && at() - window.__play.early.at < 1500) return;
        if (window.__play.playing) { window.__play.stalls++; waitAt = at(); (window.__play.at ??= []).push([Math.round(at()), Math.round(v.currentTime * 10) / 10]); }
      });
      v.addEventListener("ended", () => { window.__play.ended ??= at(); });
      // --early: a jump during the first play, while pieces still come:
      // back to 0.5 s once it plays at 3 s. It must play on from there,
      // not from 0. (It moves the end of the first play by 2.5 s.)
      if (window.__early) {
        const watch = () => {
          if (v.currentTime < 3 || window.__play.early) return;
          v.removeEventListener("timeupdate", watch);
          const t0 = at();
          window.__play.early = { from: Math.round(v.currentTime * 10) / 10, at: t0 };
          v.addEventListener("seeked", () => { window.__play.early.seek_ms = Math.round(at() - t0); }, { once: true });
          v.currentTime = 0.5;
          setTimeout(() => {
            delete window.__play.early.at;
            Object.assign(window.__play.early, { time: Math.round(v.currentTime * 10) / 10, same: document.querySelector("video") === v, error: v.error ? v.error.message : null });
          }, 1000);
        };
        v.addEventListener("timeupdate", watch);
      }
    };
    new MutationObserver(() => document.querySelectorAll("video").forEach(hook))
      .observe(document.body, { subtree: true, childList: true });
  }, process.argv.includes("--early"));
  const watches = profiles.map(watchMemory);
  const picked = await a.evaluate(() => performance.timeOrigin + performance.now());
  const name = path.basename(file);
  const mime = name.endsWith(".mov") ? "video/quicktime" : "video/mp4";
  await a.locator("#attach-input").setInputFiles(file);
  await a.locator("#send-message-button").click();
  // Full file on B: IndexedDB "files" gets a movie.
  const probe = async (sizeOnly) => {
    // --memory: `sizeOnly` is the least size of the movie on B (the
    // picked file less its metadata).
    const files = await new Promise((done) => {
      const fail = () => done([]);
      const open = indexedDB.open("famichat-device");
      open.onerror = fail;
      open.onsuccess = () => {
        try {
          const all = open.result.transaction("files").objectStore("files").getAll();
          all.onsuccess = () => done(all.result);
          all.onerror = fail;
        } catch { fail(); }
      };
    });
    // A received movie is a file on the disk, or a Blob in the store (media
    // rounds M5, M6); the bench reads it whole here, after the times.
    const whole = [];
    // --memory: the largest file's size only; nothing is read.
    let largest = 0;
    for (const f of files) if (f instanceof Blob) { largest = Math.max(largest, f.size); if (!sizeOnly && f.size > 4000000) whole.push(new Uint8Array(await f.arrayBuffer())); } else whole.push(f);
    try {
      const folder = await (await navigator.storage.getDirectory()).getDirectoryHandle("files");
      for await (const [name, handle] of folder.entries()) {
        // A file that is still written: `<blob>.part`, and Chromium's own
        // `<blob>.part.crswap` under it.
        if (name.includes(".part")) continue;
        const file = await handle.getFile();
        largest = Math.max(largest, file.size);
        if (!sizeOnly && file.size > 4000000) whole.push(new Uint8Array(await file.arrayBuffer()));
      }
    } catch {}
    if (sizeOnly) return largest >= sizeOnly ? { at: performance.timeOrigin + performance.now(), size: largest } : null;
    const m = whole.filter((f) => new TextDecoder("latin1").decode(f.subarray(4, 8)) === "ftyp").sort((x, y) => y.length - x.length).find((f) => f.length > 4000000);
    if (m) window.__movie = m;
    return m ? { at: performance.timeOrigin + performance.now(), size: m.length } : null;
  };
  let full = null;
  // At most 5 minutes; with --memory (large movies) 40 minutes.
  for (let t = 0; t < (MEMORY ? 48000 : 6000) && !full; t++) {
    full = await b.evaluate(probe, MEMORY ? Math.floor(bytes.length * 0.95) : 0);
    // BENCH_GC: collect on A's page each time, to tell memory that is held
    // from memory that waits for the collector.
    if (process.env.BENCH_GC && t % 10 === 0) await a.evaluate(() => globalThis.gc?.());
    if (!full) await b.waitForTimeout(50);
  }
  // --memory: A's display copy can still be going out after the original.
  // It is done when A's page says so (mark `famichat:file:done`, after
  // the copy's last piece); at most 40 minutes.
  const doneOnA = () => a.evaluate(() => performance.getEntriesByName("famichat:file:done").length > 0);
  for (let t = 0; MEMORY && t < 4800 && !(await doneOnA()); t++) await a.waitForTimeout(500);
  // Let B play to the end (at most the movie's length + 20 s), so that
  // stalls are counted.
  if (arg("watch", null)) {
    const until = Date.now() + Number(arg("watch", "40")) * 1000;
    while (Date.now() < until) {
      const p = await b.evaluate(() => window.__play);
      if (p.ended) break;
      await b.waitForTimeout(500);
    }
  }
  // Replay: after the end, the movie must play again from the start (a
  // player change once broke this while the first play was fine).
  // Jump: after the end, a jump to the middle must play from there.
  const jump = await b.evaluate(async () => {
    const v = document.querySelector("video");
    if (!v || !v.ended) return null;
    // The stalls counted are those of the first play only.
    window.__played = JSON.parse(JSON.stringify(window.__play));
    const to = v.duration / 2;
    v.currentTime = to;
    await v.play().catch(() => {});
    await new Promise((done) => setTimeout(done, 2000));
    return { to: Math.round(to * 10) / 10, time: Math.round(v.currentTime * 10) / 10, seekable: v.seekable.length ? Math.round(v.seekable.end(0) * 10) / 10 : 0, error: v.error ? v.error.message : null };
  });
  const replay = await b.evaluate(async () => {
    const v = document.querySelector("video");
    if (!v || !window.__played) return null;
    v.currentTime = 0;
    await v.play().catch(() => {});
    await new Promise((done) => setTimeout(done, 2500));
    return { time: Math.round(v.currentTime * 10) / 10, error: v.error ? v.error.message : null };
  });
  const marks = await a.evaluate(() => performance.getEntriesByType("mark").filter((m) => m.name.startsWith("famichat:file")).map((m) => [m.name.slice(14), performance.timeOrigin + m.startTime]));
  const seen = await b.evaluate(() => window.__seen);
  console.log("A status:", await a.evaluate(() => document.querySelector("#attach-status")?.dataset.state));
  const rel = (t) => (t ? Math.round(t - picked) : null);
  const out = { file: name, size: bytes.length, net: arg("net", "local") };
  for (const [k, v] of Object.entries(seen)) out[k] = rel(v);
  for (const [k, v] of marks) out["A." + k] = rel(v);
  for (const [k, v] of Object.entries(net)) out[k] = rel(v);
  const play = await b.evaluate(() => window.__played ?? window.__play);
  console.log("B video:", JSON.stringify(await b.evaluate(() => [...document.querySelectorAll("video")].map((v) => ({ src: v.currentSrc.slice(0, 80), err: v.error && [v.error.code, v.error.message], ready: v.readyState, net: v.networkState, t: v.currentTime, d: Number.isFinite(v.duration) ? v.duration : String(v.duration), buf: v.buffered.length ? v.buffered.end(v.buffered.length - 1) : 0 })))));
  console.log("B pieces:", JSON.stringify(await b.evaluate(() => window.__pieces || null)));
  for (const k of ["loadeddata", "first_frame", "playing", "ended"]) if (play[k]) out["B.play_" + k] = rel(play[k]);
  if (play.frames) out["B.frames"] = play.frames;
  // The length the player shows: it must be the movie's own length (a
  // copy with wrong sound timing showed 108 s for 20.6 s).
  out["B.duration"] = await b.evaluate(() => { const v = document.querySelector("video"); return v && Number.isFinite(v.duration) ? Math.round(v.duration * 10) / 10 : null; });
  if (play.early) out["B.jump_early"] = play.early;
  if (jump) out["B.jump"] = jump;
  if (replay) out["B.replay"] = replay;
  if (play.at) out["B.stall_at"] = play.at.map(([t, c]) => [rel(t), c]);
  if (play.playing) { out["B.stalls"] = play.stalls; out["B.stall_ms"] = Math.round(play.stall_ms); }
  if (MEMORY) {
    const [onA, onB] = watches.map((w) => w.stop());
    Object.assign(out, { "A.peak_mib": onA.peak, "A.by_process_mib": onA.kinds, "A.each_5s_mib": onA.each, "B.peak_mib": onB.peak, "B.by_process_mib": onB.kinds, "B.each_5s_mib": onB.each });
    if (full) Object.assign(out, { full: rel(full.at), received: full.size });
  } else if (full) {
    out.full = rel(full.at);
    const parts = [];
    for (let off = 0; off < full.size; off += 4 << 20) {
      const b64 = await b.evaluate((o) => {
        const sub = window.__movie.subarray(o, o + (4 << 20));
        let s = ""; for (let i = 0; i < sub.length; i += 32768) s += String.fromCharCode(...sub.subarray(i, i + 32768));
        return btoa(s);
      }, off);
      parts.push(Buffer.from(b64, "base64"));
    }
    const got = Buffer.concat(parts);
    out.received = got.length;
    fs.writeFileSync(`/tmp/vid/out-${name}`, got);
  }
  out.blob = Number(sql("select coalesce(sum(octet_length(bytes)),0) from blob_segments"));
  console.log(JSON.stringify(out));
  for (const one of new Set(own)) await one.close();
  for (const dir of profiles) fs.rmSync(dir, { recursive: true, force: true });
})();
