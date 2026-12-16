// A real browser check of files in messages (ATT-01, ATT-05, ATT-06,
// ATT-07, ATT-08), on the real app. Two people in two browsers: A sends a
// phone photo with a caption, a HEIC photo, an SVG file and a movie; B
// sees the photo (its display copy, then a link to the full file), the
// HEIC and SVG as downloads.
//
//   PSQL="docker exec pg psql -U famichat -d browser_test" \
//     node photo.js --base http://localhost:8101 [--times times.json] [--net phone]
//
// It fails (exit 1) when:
//   - the photo's blob is not packed (ATT-09: at least 5% smaller than the
//     JPEG, after sealing and padding);
//   - B does not see the display copy (1600 pixels long, turned as the
//     photo's orientation says) or never gets the full file;
//   - exiftool finds any metadata field in the photo or HEIC B opened
//     (verification/media/check.py --r2), or the photo's coded picture is
//     not byte for byte the one A's camera made;
//   - B waits more than the media spec's budgets (blur, display copy);
//   - a movie no browser can read, or a WebM, is not refused before it
//     is sent (ATT-12), or the real movie does not play in B's player
//     with its first frame as poster (V4);
//   - the VP9 movie does not play on B from an H.264 copy, or B does not
//     get the original, or either holds metadata (V5);
//   - the real movie B opened does not have its index first, or exiftool
//     finds metadata in it (video loop V2);
//   - the SVG is drawn as a picture;
//   - the server holds the caption, the file name or the photo bytes in
//     the clear, or a blob that no message names.
const { chromium, webkit } = require("playwright");
const delivery = require("../../reliable-send/browser/delivery");
const { execSync, spawnSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const CORPUS = path.join(__dirname, "../../media/corpus");
const CHECK = path.join(__dirname, "../../media/check.py");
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
const engine = arg("delivery", null);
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

const deliveryContext = { ignoreHTTPSErrors: true, serviceWorkers: "block", hasTouch: true };

async function signIn(browser, who, invite) {
  const ctx = await browser.newContext(engine ? deliveryContext : {});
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
  if (!engine) p.on("console", (m) => { if (m.type() === "error") console.log(`  [${who} console] ${m.text()}`); });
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

// A 4000 x 3000 JPEG as a phone makes it: the camera's picture (drawn here
// by the browser), then the metadata blocks of the corpus phone photo (place,
// camera, serial, time, names, orientation 6) and its trailer (a second
// picture and a motion clip after the end).
async function phonePhoto(page) {
  const camera = Buffer.from(await page.evaluate(async () => {
    const c = new OffscreenCanvas(4000, 3000);
    const g = c.getContext("2d");
    const sky = g.createLinearGradient(0, 0, 4000, 3000);
    sky.addColorStop(0, "#3a7"); sky.addColorStop(1, "#27c");
    g.fillStyle = sky; g.fillRect(0, 0, 4000, 3000);
    for (let i = 0; i < 4000; i++) {
      g.fillStyle = `hsl(${(i * 37) % 360} 60% 50%)`;
      g.fillRect((i * 997) % 4000, (i * 613) % 3000, 40, 30);
    }
    const blob = await c.convertToBlob({ type: "image/jpeg", quality: 0.9 });
    return [...new Uint8Array(await blob.arrayBuffer())];
  }));
  const phone = fs.readFileSync(path.join(CORPUS, "jpeg-phone.jpg"));
  // Where the first table (DQT) is, walking the blocks: a small picture
  // inside the EXIF block has tables of its own.
  const firstTable = (jpeg) => {
    let at = 2;
    while (jpeg[at + 1] !== 0xdb) at += 2 + jpeg.readUInt16BE(at + 2);
    return at;
  };
  const metadata = phone.subarray(2, firstTable(phone));
  // The trailer: the second picture and the motion clip after the end.
  const trailer = phone.subarray(phone.indexOf(Buffer.from([0xff, 0xd9, 0xff, 0xd8])) + 2);
  // The coded picture: from the first table to the end marker.
  const picture = camera.subarray(firstTable(camera));
  return { photo: Buffer.concat([camera.subarray(0, 2), metadata, picture, trailer]), picture };
}

// The files B's device opened (IndexedDB "files"), as arrays of bytes.
// The files that a device keeps: the values of its store (bytes, or a
// Blob), and the files it wrote to the browser's private file system for
// the site (media round M6; a movie or a document that it received).
// `parts` is the names of files there that were not finished.
const deviceKept = (page) => page.evaluate(async () => {
  const values = await new Promise((done, fail) => {
    const open = indexedDB.open("famichat-device");
    open.onerror = () => fail(open.error);
    open.onsuccess = () => {
      const all = open.result.transaction("files").objectStore("files").getAll();
      all.onsuccess = () => done(all.result);
      all.onerror = () => fail(all.error);
    };
  });
  const files = [];
  // A file on the disk has only a mark here ({ disk: true }).
  for (const value of values.filter((v) => v instanceof Blob || v instanceof Uint8Array))
    files.push([...(value instanceof Blob ? new Uint8Array(await value.arrayBuffer()) : value)]);
  const parts = [];
  let onDisk = 0;
  try {
    const root = await navigator.storage.getDirectory();
    const folder = await root.getDirectoryHandle("files");
    for await (const [name, handle] of folder.entries()) {
      if (name.endsWith(".part")) parts.push(name);
      else {
        files.push([...new Uint8Array(await (await handle.getFile()).arrayBuffer())]);
        onDisk++;
      }
    }
  } catch {}
  return { files, parts, onDisk };
}).then((kept) => ({ ...kept, files: kept.files.map((f) => Buffer.from(f)) }));
const deviceFiles = async (page) => (await deviceKept(page)).files;

// exiftool's R2 check on bytes: the list of problems ([] passes).
function r2(bytes, name) {
  const file = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "r2-")), name);
  fs.writeFileSync(file, bytes);
  const run = spawnSync("python3", [CHECK, "--r2", file], { encoding: "utf8" });
  try { return JSON.parse(run.stdout); } catch { return [`check.py: ${run.stdout}${run.stderr}`]; }
}

// Check the layers while held. A correct final index can mask an exchange
// of the two peeks on the last frame of a backwards swipe.
async function checkPhotoStack(a, b) {
  const photos = await a.evaluate(() => ["red", "blue", "green", "purple"].map(color => {
    const canvas = document.createElement("canvas");
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = color;
    ctx.fillRect(0, 0, canvas.width, canvas.height);
    return canvas.toDataURL("image/jpeg").split(",")[1];
  }));
  await a.setInputFiles("#attach-input", photos.map((data, i) => ({
    name: i + ".jpg", mimeType: "image/jpeg", buffer: Buffer.from(data, "base64"),
  })));
  await a.click("#send-message-button");
  await b.setViewportSize({ width: 390, height: 760 });
  const track = b.locator(".ac-slides");
  await track.locator(".ac-slide").nth(3).waitFor({ state: "attached" });
  await track.scrollIntoViewIfNeeded();
  const idle = () => b.waitForFunction(() =>
    !document.querySelector(".ac-slides").getAnimations({ subtree: true }).length);
  await idle();
  const box = await track.boundingBox();
  const x = box.x + box.width / 2, y = box.y + box.height / 2;
  for (const direction of [1, -1]) {
    await b.mouse.move(x, y);
    await b.mouse.down();
    await b.mouse.move(x + direction * box.width * 0.4, y, { steps: 5 });
    const onTop = await track.evaluate(el => {
      const [one, two, , four] = [...el.children].map(card => getComputedStyle(card));
      return four.visibility === "visible" && +four.opacity > 0.5 &&
        new DOMMatrix(four.transform).m41 < -el.clientWidth / 4 &&
        +four.zIndex > +one.zIndex && +one.zIndex > +two.zIndex;
    });
    check(onTop, "photo 4 travels over 1 and 2 on a " + (direction > 0 ? "right" : "left") + " drag");
    await b.mouse.up();
    await idle();
    const order = await track.evaluate(el => [0, 1, 2].map(depth =>
      [...el.children].findIndex(c => c.dataset.depth === String(depth)) + 1));
    check(order.join() === (direction > 0 ? "4,1,2" : "1,2,3"), "settled stack order " + order);
  }
}

// Keep the sender on a slow upload while they submit a second message.
// Reload at the point where only the local outbox can recover both.
async function checkDelivery(a, b) {
  const send = async (text) => {
    await a.fill("#message-input", text);
    await a.click("#send-message-button");
  };
  const count = () => Number(sql("select count(*) from messages where kind = 'application'"));
  const before = count();
  if (!engine) {
    await a.addInitScript(delivery.faults);
    await a.reload({ waitUntil: "networkidle" });
  }
  await a.evaluate(() => { window.holdFiles = true; });
  const caption = "the file first", next = "then this text";
  await a.locator("#attach-input").setInputFiles({
    name: "plan.txt", mimeType: "text/plain", buffer: Buffer.from("the plan"),
  });
  await send(caption);
  await a.waitForFunction(() => window.reservationPaused === true);
  if (await a.locator("#outbox-storage-off").isVisible()) {
    throw new Error("Persistent file storage unavailable before reload");
  }
  await send(next);
  await a.locator('#outbox [data-send-state="pending"]').filter({ hasText: next }).waitFor();
  check(count() === before, "a later text waits for the earlier file");
  await a.reload({ waitUntil: "domcontentloaded" });
  for (const [label, page] of [["A", a], ["B", b]]) {
    await page.waitForFunction(([first, last]) => {
      const text = document.querySelector("#messages-list")?.innerText ?? "";
      return text.includes(first) && text.includes(last);
    }, [caption, next]);
    const text = await page.locator("#messages-list").innerText();
    check(text.indexOf(caption) < text.indexOf(next), label + " sees the caption before the next text after recovery");
  }
  await a.waitForSelector('.ac-transfer[data-state="sending"]', { state: "detached" });
  check(count() === before + 2, "one file and one text were stored");

  const refused = a.waitForResponse((r) => r.status() === 413 && r.url().endsWith("/messages"));
  await send("界".repeat(22000));
  check((await (await refused).json()).error.code === "message_too_large", "Phoenix refuses the oversized encrypted text");
  await a.waitForSelector('#outbox [data-send-state="failed"]');
  await a.reload({ waitUntil: "networkidle" });
  const failed = a.locator('#outbox [data-send-state="failed"]');
  await failed.waitFor();
  check(await failed.locator('[data-outbox-action="retry"]').isVisible(), "the refusal survives a restart with retry available");
  await send("small text after refusal");
  await b.locator("#messages-list").getByText("small text after refusal", { exact: true }).waitFor();
  check(count() === before + 3, "a permanent refusal does not block the next message");
  await failed.locator('[data-outbox-action="discard"]').click();
  await failed.waitFor({ state: "detached" });
}

(async () => {
  if (engine !== null && (!["chromium", "webkit"].includes(engine) || !/^https:\/\/localhost:\d+$/.test(base))) {
    throw new Error("Delivery requires chromium or webkit and a local HTTPS test server");
  }
  const browser = await chromium.launch();
  let a = await signIn(browser, "A");
  let b = await signIn(browser, "B", a.invite);
  if (engine) {
    const profiles = [];
    try {
      if (engine === "webkit") {
        // WebKit's ephemeral contexts cannot persist File objects in IndexedDB.
        // Use two auto-removed profiles. Only passkey setup needs Chromium.
        const states = await Promise.all([a, b].map(p => p.context().storageState({ indexedDB: true })));
        await browser.close();
        for (const state of states) {
          const ctx = await webkit.launchPersistentContext("", deliveryContext);
          profiles.push(ctx);
          await ctx.setStorageState(state);
        }
        [a, b] = await Promise.all(profiles.map(ctx => ctx.newPage()));
      }
      // What each page reports as an error, with the error's own text: a
      // stalled delivery otherwise gives no reason (WebKit, 2026-12-15).
      for (const [who, p] of [["A", a], ["B", b]]) {
        p.on("pageerror", (error) => console.log(`  [${who} page error] ${error.message}`));
        p.on("console", async (m) => {
          if (m.type() !== "error") return;
          const parts = await Promise.all(m.args().map((arg) =>
            arg.evaluate((v) => (v instanceof Error ? `${v.name}: ${v.message}` : String(v))).catch(() => "?")));
          console.log(`  [${who} console] ${parts.join(" ") || m.text()}`);
        });
      }
      await Promise.all([a, b].map(p => p.goto(`${base}/en`, { waitUntil: "networkidle" })));
      await delivery.run(a, b, sql, checkDelivery);
      await checkPhotoStack(a, b);
      if (failures.length) throw new Error("Delivery checks failed");
      console.log(engine + " delivery passed");
    } finally {
      await Promise.all(profiles.map(ctx => ctx.close()));
      await browser.close();
    }
    return;
  }
  const verifyAlerts = require("../../notifications/browser").observe(a, b);
  // A opened the page before B joined. Open the same conversation as B.
  await a.goto(`${base}/en`, { waitUntil: "networkidle" });
  // Both open the family conversation; the first texts make the group.
  for (const [p, t] of [[a, "hi from ann"], [b, "hi from ben"]]) {
    await p.locator("#message-input").fill(t);
    await p.locator("#send-message-button").click();
    await p.waitForTimeout(2500);
  }
  await b.waitForFunction(() => [...document.querySelectorAll("[data-encrypted-seq]")].some((s) => s.textContent === "hi from ann"), null, { timeout: 30000 }).catch(async () => { for (const p of [a, b]) console.log(p.url(), await p.evaluate(() => [...document.querySelectorAll("[data-encrypted-seq]")].map((s) => s.dataset.encryptedSeq + ":" + s.textContent))); });

  // B notes when each part of a file message shows (media spec R4).
  await b.evaluate(() => {
    window.__times = {};
    // Absolute times, so that they compare with A's marks.
    const note = (name) => { window.__times[name] ??= performance.timeOrigin + performance.now(); };
    new MutationObserver(() => {
      const slot = [...document.querySelectorAll("[data-encrypted-seq][data-filled]")]
        .find((s) => s.querySelector("canvas, img, .ac-attachment-caption"));
      if (!slot) return;
      note("message");
      if (slot.querySelector("canvas.ac-attachment-preview")) note("blur");
      // The inline copy (inside the message), then the display copy.
      if (slot.querySelector("img.ac-attachment-picture")) note("picture");
      if (slot.querySelector("img.ac-attachment-picture[data-copy=inline]")) note("inline");
      if (slot.querySelector("img.ac-attachment-picture[data-copy=display]")) note("display");
      if (slot.querySelector("a.ac-attachment-file img")) note("full");
    }).observe(document.body, { subtree: true, childList: true, attributes: true });
  });

  const { photo, picture } = await phonePhoto(a);
  await a.locator("#message-input").fill(CAPTION);
  // --net phone: both people on a phone network (round 5 measures send
  // time where bytes cost time): 30 Mbit/s down, 10 up, 40 ms latency.
  if (arg("net", null) === "phone") {
    for (const p of [a, b]) {
      const cdp = await p.context().newCDPSession(p);
      await cdp.send("Network.emulateNetworkConditions", { offline: false, latency: 40, downloadThroughput: 30e6 / 8, uploadThroughput: 10e6 / 8 });
    }
  }
  const picked = await a.evaluate(() => performance.timeOrigin + performance.now());
  await a.locator("#attach-input").setInputFiles({ name: "IMG_2041.jpg", mimeType: "image/jpeg", buffer: photo });
  await a.locator("#send-message-button").click();
  await b.waitForSelector("a.ac-attachment-file img.ac-attachment-picture", { timeout: 60000 }).catch(() => {});

  const seen = await b.evaluate(async () => {
    const img = document.querySelector("img.ac-attachment-picture");
    if (!img) return null;
    await img.decode().catch(() => {});
    return {
      width: img.naturalWidth, height: img.naturalHeight,
      linked: img.closest("a.ac-attachment-file") !== null,
      caption: img.closest("[data-encrypted-seq]").textContent,
    };
  });
  check(seen !== null, "B sees the photo as a picture");
  if (seen) {
    check(seen.width === 1200 && seen.height === 1600, `B sees the display copy, 1200 x 1600, turned as the photo says (got ${seen.width} x ${seen.height})`);
    check(seen.linked, "the display copy links to the full file");
    check(seen.caption.includes(CAPTION), "B sees the caption");
  }
  const files = await deviceFiles(b);
  // The display copy and the full photo are both JPEGs: the smaller is the
  // display copy.
  const jpegs = files.filter((f) => f[0] === 0xff && f[1] === 0xd8).sort((x, y) => x.length - y.length);
  check(jpegs.length === 2, `B's device holds the display copy and the full photo (${jpegs.map((f) => f.length)} bytes)`);
  if (jpegs.length === 2) {
    const [copy, full] = jpegs;
    const problems = r2(full, "photo.jpg");
    check(problems.length === 0, `exiftool finds no metadata in the photo B opened ${problems.length ? JSON.stringify(problems) : ""}`);
    check(full.includes(picture), `the photo B opened has the camera's coded picture byte for byte (${picture.length} bytes)`);
    check(!full.includes(Buffer.from("MotionPhoto")), "nothing after the end of the picture is left");
    check(full.length < photo.length, `the photo is smaller without its metadata (${photo.length} -> ${full.length} bytes)`);
    // ATT-09: the photo travels packed (Lepton), so its blob, sealed and
    // padded, is smaller than the JPEG that B opened.
    const [smallest, largest] = sql("select min(s) || ',' || max(s) from (select sum(octet_length(bytes)) s from blob_segments group by blob_id) t").split(",").map(Number);
    console.log(`     packing: photo ${full.length} -> blob ${largest} bytes (${(100 * (largest / full.length - 1)).toFixed(1)}%), display copy ${copy.length} -> blob ${smallest} bytes (${(100 * (smallest / copy.length - 1)).toFixed(1)}%)`);
    check(largest < full.length * 0.95, `the photo's blob is packed: at least 5% smaller than the JPEG (${largest} < ${full.length})`);
    check(smallest >= copy.length, `the display copy's blob is not packed (${smallest} >= ${copy.length})`);
    // Ratchet: the display copy of this photo was 214,358 bytes as WebP 0.8
    // (round 3); as JPEG 0.65, packed, its blob was 159,760 bytes. Round 6b
    // (Z's choice): not packed, because packing it delayed the message more
    // than its smaller upload saved.
    check(smallest <= DISPLAY_BLOB_LIMIT, `the display copy's blob is at most ${DISPLAY_BLOB_LIMIT} bytes (${smallest})`);
    // ATT-10: the message goes first; the display copy and the photo follow
    // in later entries, which B does not show as messages. Each follow names
    // the message, so the server ties both blobs to the message: unsend of
    // the message erases them too.
    const tiedTo = sql("select string_agg(distinct m.message_seq::text, ',') from blobs b join messages m on m.id = b.message_id").split(",").map(Number);
    check(tiedTo.length === 1, `the display copy and the photo tie to one entry, the message (seq ${tiedTo})`);
    const follows = sql(`select string_agg(message_seq::text, ',' order by message_seq) from messages where kind = 'application' and message_seq > ${tiedTo[0]}`).split(",").filter(Boolean).map(Number);
    check(follows.length === 2, `two entries follow the message (seq ${follows})`);
    const hidden = await b.evaluate((seqs) => seqs.map((seq) => document.querySelector(`[data-encrypted-seq="${seq}"]`)?.closest(".ac-chat-item")?.hidden ?? null), follows);
    check(hidden.every((h) => h === true), `B shows no message for the entries that bring the display copy and the photo (${hidden})`);
  }
  const absolute = await b.evaluate(() => window.__times);
  const marksOf = (p) => p.evaluate(() => Object.fromEntries(performance.getEntriesByType("mark").filter((m) => m.name.startsWith("famichat:file:")).map((m) => [m.name.slice(14), performance.timeOrigin + m.startTime])));
  const marks = await marksOf(a);
  // The receiver's own marks (the core's steps), named "B.<mark>".
  for (const [k, v] of Object.entries(await marksOf(b))) marks[`B.${k}`] = v;
  // Each time in ms after A picked the file (round 5 measures these).
  const times = Object.fromEntries(Object.entries({ ...marks, ...absolute }).map(([k, v]) => [k, Math.round(v - picked)]));
  console.log(`     times after A picks the photo (ms): ${JSON.stringify(times)}`);
  // The blur, or the inline copy that takes its place (ATT-11).
  const firstDrawn = Math.min(times.blur ?? Infinity, times.inline ?? Infinity);
  check(firstDrawn - times.message <= BUDGET.blur, `blur or inline copy within ${BUDGET.blur} ms of the message`);
  check(times.display !== undefined && times.display - times.message <= BUDGET.display, `display copy within ${BUDGET.display} ms of the message`);
  // ATT-11: the message carries its inline copy, drawn before any blob.
  check(times.inline !== undefined && times.inline <= times.display, `B draws the inline copy (${times.inline} ms) before the display copy (${times.display} ms)`);
  const traceOut = arg("trace", null);
  if (traceOut) {
    const lines = [];
    for (const [who, p] of [["A", a], ["B", b]]) {
      const got = await p.evaluate(() => ({
        ws: window.__ws,
        res: performance.getEntriesByType("resource").map((r) => [performance.timeOrigin + r.startTime, performance.timeOrigin + r.responseEnd, r.initiatorType, r.name.replace(location.origin, ""), r.transferSize]),
      }));
      for (const [t, dir, text] of got.ws) if (t >= picked - 5) lines.push([Math.round(t - picked), who, `ws ${dir} ${text}`]);
      for (const [t0, t1, kind, name, size] of got.res) if (t0 >= picked - 5) lines.push([Math.round(t0 - picked), who, `${kind} ${name} -> ${Math.round(t1 - picked)} (${size} B)`]);
    }
    for (const [k, v] of Object.entries(times)) lines.push([v, "*", k]);
    lines.sort((x, y) => x[0] - y[0]);
    fs.writeFileSync(traceOut, lines.map((l) => l.join("\t")).join("\n") + "\n");
  }
  const timesOut = arg("times", null);
  if (timesOut) fs.writeFileSync(timesOut, JSON.stringify({ ...times, budget: BUDGET }, null, 2));
  const own = await a.waitForSelector("a.ac-attachment-file img.ac-attachment-picture", { timeout: 30000 }).then(() => true, () => false);
  check(own, "A sees its own photo, linked to the full file");

  // An SVG that says it is a picture: B gets a download, not a picture.
  await a.locator("#attach-input").setInputFiles({ name: "cute.svg", mimeType: "image/svg+xml", buffer: Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"/>') });
  await a.locator("#send-message-button").click();
  const link = await b.waitForSelector('a.ac-attachment-file[download="cute.svg"]', { timeout: 60000 }).then(() => true, () => false);
  check(link, "B gets the SVG as a download link");
  const svgImgs = await b.evaluate(() => [...document.querySelectorAll("img")].filter((i) => i.src.startsWith("blob:") && !i.classList.contains("ac-attachment-picture") && !i.classList.contains("ac-attachment-preview")).length);
  check(svgImgs === 0, "no other picture is drawn from a file");
  const href = await b.evaluate(() => document.querySelector('a.ac-attachment-file[download="cute.svg"]')?.href);
  check(href?.startsWith("blob:"), "the download is a local blob: link (attachments.js gives it the type application/octet-stream)");

  // An iPhone HEIC photo (corpus): Chromium cannot draw it, but the core
  // takes its metadata out without drawing it. B gets it as a download.
  const heic = fs.readFileSync(path.join(CORPUS, "photo-phone.heic"));
  await a.locator("#attach-input").setInputFiles({ name: "IMG_2042.HEIC", mimeType: "image/heic", buffer: heic });
  await a.locator("#send-message-button").click();
  await b.waitForFunction(() => document.querySelectorAll("a.ac-attachment-file").length >= 3, null, { timeout: 60000 }).catch(() => {});
  const heics = (await deviceFiles(b)).filter((f) => f.subarray(4, 12).toString("latin1") === "ftypheic");
  check(heics.length === 1, "B gets the HEIC photo");
  if (heics.length === 1) {
    // Made again without its metadata (loop round 8): the size that the
    // media checks measured for the cleaned file.
    const cleaned = JSON.parse(fs.readFileSync(path.join(CORPUS, "..", "sizes.json"), "utf8"))["photo-phone.heic"];
    check(heics[0].length === cleaned && cleaned < heic.length, `the HEIC has only its picture's parts (${heics[0].length} of ${heic.length} bytes)`);
    const problems = r2(heics[0], "photo.heic");
    check(problems.length === 0, `exiftool finds no metadata in the HEIC B opened ${problems.length ? JSON.stringify(problems) : ""}`);
  }

  // A movie that no browser can read (only boxes, no pictures), and a
  // WebM: each is refused before anything is sent (ATT-12, Z 2026-12-06:
  // "reject anything esoteric"). The page says why.
  const blobsBefore = sql("select count(*) from blobs");
  for (const [name, mimeType, buffer] of [
    ["IMG_2043.MOV", "video/quicktime", phoneMovie()],
    ["clip.webm", "video/webm", Buffer.from([0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0])],
  ]) {
    await a.locator("#attach-input").setInputFiles({ name, mimeType, buffer });
    await a.locator("#send-message-button").click();
    const state = await a.waitForFunction(() => {
      const s = document.querySelector(".ac-transfer:last-child")?.dataset.state;
      return s && !["staged", "queued", "sending"].includes(s) ? s : null;
    }, null, { timeout: 30000 }).then((h) => h.jsonValue()).catch(() => "none");
    check(state === "unusual_movie", `A is told that ${name} cannot be sent (${state})`);
  }
  check(sql("select count(*) from blobs") === blobsBefore, "nothing of the refused movies reaches the server");

  // Video loop V1 (ATT-11): a real phone movie goes with its first frame in
  // the message; B sees the frame before the movie, then as the face of the
  // movie's link.
  const realMovie = fs.readFileSync(path.join(CORPUS, "movie-phone.mp4"));
  await b.evaluate(() => {
    window.__movie = {};
    const at = () => performance.timeOrigin + performance.now();
    new MutationObserver(() => {
      const links = [...document.querySelectorAll("a.ac-attachment-file")].filter((l) => l.download === "VID_0007.mp4");
      const still = [...document.querySelectorAll("img.ac-attachment-picture[data-copy=inline]")].find((i) => i.alt === "VID_0007.mp4");
      if (still && !window.__movie.still) window.__movie.still = at();
      if (links.length && !window.__movie.link) window.__movie.link = at();
      if (links.some((l) => l.querySelector("img"))) window.__movie.face = true;
      // Video loop V4: the movie plays while it downloads.
      const video = [...document.querySelectorAll("video.ac-attachment-movie")].find((v) => v.poster);
      if (video && !window.__movie.video) {
        window.__movie.video = at();
        window.__movie.poster = video.poster.startsWith("blob:");
        video.muted = true;
        video.play().catch(() => {});
        video.requestVideoFrameCallback(() => { window.__movie.frame = at(); });
      }
    }).observe(document.body, { subtree: true, childList: true, attributes: true });
  });
  await a.locator("#attach-input").setInputFiles({ name: "VID_0007.mp4", mimeType: "video/mp4", buffer: realMovie });
  await a.locator("#send-message-button").click();
  await b.waitForFunction(() => window.__movie.link && window.__movie.frame, null, { timeout: 60000 }).catch(() => {});
  const moviePath = await b.evaluate(() => window.__movie);
  check(moviePath.still > 0, "B sees the movie's first frame from the message");
  check(moviePath.still > 0 && moviePath.video > 0 && moviePath.still <= moviePath.video, `B sees the frame before the movie (${moviePath.still && moviePath.video ? Math.round(moviePath.video - moviePath.still) : "?"} ms before)`);
  check(moviePath.poster === true, "the first frame is the poster of the movie's player");
  check(moviePath.frame > 0, "the movie plays on B: its player shows a frame (video loop V4)");
  check(moviePath.link > 0, "B gets the link that saves the whole movie once it is checked");

  // Video loop V2 (ATT-06): the movie B opened was made again by the core:
  // its index first, video and sound only, and exiftool finds no metadata.
  const realMovies = (await deviceFiles(b)).filter((f) => f.subarray(4, 8).toString("latin1") === "ftyp" && f.subarray(8, 12).toString("latin1") !== "qt  " && f.subarray(8, 12).toString("latin1") !== "heic");
  check(realMovies.length === 1, "B gets the real movie");
  if (realMovies.length === 1) {
    const second = realMovies[0].readUInt32BE(0);
    check(realMovies[0].subarray(second + 4, second + 8).toString("latin1") === "moov", "the movie B opened has its index (moov) right after ftyp");
    const problems = r2(realMovies[0], "movie.mp4");
    check(problems.length === 0, `exiftool finds no metadata in the movie B opened ${problems.length ? JSON.stringify(problems) : ""}`);
  }

  // Video loop V5 (ATT-12): a VP9 movie (not every receiver plays VP9).
  // A makes an H.264 copy; B plays it while it downloads, then gets the
  // link that saves the original.
  const vp9 = fs.readFileSync(path.join(CORPUS, "movie-vp9.mp4"));
  await b.evaluate(() => {
    window.__first = document.querySelector("video.ac-attachment-movie");
    window.__copy = {};
    const at = () => performance.timeOrigin + performance.now();
    new MutationObserver(() => {
      const video = [...document.querySelectorAll("video.ac-attachment-movie")].find((v) => v !== window.__first);
      // The page can put a second player in the place of the first (it
      // reads the copy by position, so jumps work): listen to each.
      if (video && !video.__ended) {
        video.__ended = true;
        video.muted = true;
        video.play().catch(() => {});
        video.addEventListener("ended", () => { window.__copy.ended = video.currentTime; });
      }
      const link = [...document.querySelectorAll("a.ac-attachment-file")].find((l) => l.download === "VID_0008.mp4");
      if (link && !window.__copy.link) window.__copy.link = at();
      if (video && !window.__copy.video) {
        window.__copy.video = at();
        video.muted = true;
        video.play().catch(() => {});
        window.__copy.blob = video.dataset.blob;
        video.requestVideoFrameCallback((_now, meta) => {
          window.__copy.frame = at();
          window.__copy.size = [meta.width, meta.height];
        });
      }
    }).observe(document.body, { subtree: true, childList: true, attributes: true });
  });
  await a.locator("#attach-input").setInputFiles({ name: "VID_0008.mp4", mimeType: "video/mp4", buffer: vp9 });
  await a.locator("#send-message-button").click();
  await b.waitForFunction(() => window.__copy.link && window.__copy.frame, null, { timeout: 90000 }).catch(() => {});
  const copyPath = await b.evaluate(() => window.__copy);
  check(copyPath.frame > 0, `the VP9 movie plays on B (${copyPath.size ?? "no frame"})`);
  check(copyPath.link > 0, "B gets the link that saves the original VP9 movie");
  // Video loop V7: the copy comes in pieces (here 2); B plays them as one
  // movie, to the end of the last piece.
  await b.waitForFunction(() => window.__copy.ended, null, { timeout: 15000 }).catch(() => {});
  const copyEnd = await b.evaluate(() => window.__copy.ended ?? 0);
  check(copyEnd > 0.9 && copyEnd < 1.2, `the copy plays to its end on B across its pieces (${copyEnd.toFixed(2)} s of 1 s)`);
  // It plays again after its end. This 1 s movie is small enough that the
  // browser keeps all of it, so this does not catch a player that gives
  // other bytes on a second read: verification/media/bench/video.js does
  // (B.replay, with a 30 s movie).
  const again = await b.evaluate(async () => {
    const video = [...document.querySelectorAll("video.ac-attachment-movie")].find((v) => v !== window.__first);
    if (!video) return { time: 0, error: "no video" };
    video.currentTime = 0;
    await video.play().catch(() => {});
    await new Promise((done) => setTimeout(done, 700));
    return { time: video.currentTime, error: video.error ? video.error.message : null };
  });
  check(again.error === null && again.time > 0.2, `the copy plays again on B after its end (${again.error ?? `${again.time.toFixed(2)} s played`})`);
  const played = await b.evaluate((blob) => new Promise((done) => {
    const open = indexedDB.open("famichat-device");
    open.onsuccess = () => {
      const one = open.result.transaction("files").objectStore("files").get(blob);
      one.onsuccess = () => done(one.result ? [...one.result] : null);
      one.onerror = () => done(null);
    };
    open.onerror = () => done(null);
  }), copyPath.blob ?? "");
  check(played !== null && Buffer.from(played).includes(Buffer.from("avc1")), "the movie B plays is the H.264 copy, not the VP9 original");
  const kept = await deviceFiles(b);
  const codecOf = (f) => (f.includes(Buffer.from("avc1")) ? "avc1" : f.includes(Buffer.from("vp09")) ? "vp09" : null);
  const copies = kept.filter((f) => codecOf(f) === "avc1" && f.length !== realMovie.length && !realMovies.some((m) => m.equals(f)));
  const originals = kept.filter((f) => codecOf(f) === "vp09");
  check(copies.length === 1, "B gets an H.264 copy of the VP9 movie");
  check(originals.length === 1, "B gets the VP9 original");
  // Media round M6: what B does not show as a picture (the SVG, the HEIC,
  // the two movies) went to files on the disk, each under its blob's name
  // once it was whole and checked; nothing unfinished is left.
  const onB = await deviceKept(b);
  check(onB.onDisk >= 4, `B wrote the files it does not draw to the disk (${onB.onDisk})`);
  check(onB.parts.length === 0, `B has no unfinished file on the disk (${onB.parts.join(", ")})`);
  for (const [what, file] of [["copy", copies[0]], ["original", originals[0]]]) {
    if (!file) continue;
    const problems = r2(file, "movie.mp4");
    check(problems.length === 0, `exiftool finds no metadata in the VP9 movie's ${what} ${problems.length ? JSON.stringify(problems) : ""}`);
  }

  // The server's side.
  // The VP9 movie's message holds its file and its copy in 2 or more pieces
  // (how many depends on when the encoder gives its parts, video loop
  // V11); every other message holds 1 or 2 blobs.
  const perMessage = sql("select string_agg(n::text, ',' order by n) from (select count(*) n from blobs group by message_id) t").split(",").map(Number);
  const vp9Blobs = perMessage.at(-1);
  check(perMessage.length === 5 && perMessage.slice(0, 4).join(",") === "1,1,1,2" && vp9Blobs >= 3 && vp9Blobs <= 18, `the server keeps the photo and its display copy, the SVG, the HEIC, the real movie, and the VP9 movie with its copy in ${vp9Blobs - 1} pieces (${perMessage})`);
  check(sql("select count(*) from blobs where message_id is null") === "0", "each blob is named by its message");
  const hex = (s) => Buffer.from(s).toString("hex");
  for (const [what, needle] of [["caption", CAPTION], ["file name", "IMG_2041"], ["place", "35.6586"], ["camera serial", "SN-PLANTED"], ["SVG", "onload"]]) {
    const n = sql(`select (select count(*) from blob_segments where position('\\x${hex(needle)}'::bytea in bytes) > 0) + (select count(*) from messages where position('\\x${hex(needle)}'::bytea in coalesce(ciphertext, '')) > 0 or content like '%${needle}%')`);
    check(n === "0", `the server holds no ${what} in the clear`);
  }
  const jpegStart = picture.subarray(0, 64).toString("hex");
  check(sql(`select count(*) from blob_segments where position('\\x${jpegStart}'::bytea in bytes) > 0`) === "0", "the server holds no photo bytes in the clear");

  const shot = arg("shot", null);
  if (shot) await b.screenshot({ path: shot });
  await checkDelivery(a,b);
  await verifyAlerts({ retry: false });
  await browser.close();
  if (failures.length) { console.log(`${failures.length} failed`); process.exit(1); }
  console.log("all passed");
})().catch((e) => { console.error(e); process.exit(1); });
