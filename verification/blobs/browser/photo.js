// A real browser check of files in messages (ATT-01, ATT-05, ATT-06), on
// the real app. Two people in two browsers: A sends a photo with a caption
// and an SVG file; B sees the photo as a picture and the SVG as a download.
//
//   PSQL="docker exec pg psql -U famichat -d browser_test" \
//     node photo.js --base http://localhost:8101
//
// It fails (exit 1) when:
//   - B does not see the photo, or sees it larger than 2560 pixels;
//   - the bytes B opened still hold the photo's place (the GPS field);
//   - the SVG is drawn as a picture;
//   - the server holds the caption, the file name or the photo bytes in
//     the clear, or a blob that no message names.
const { chromium } = require("playwright");
const { execSync } = require("node:child_process");

const arg = (name, dflt) => {
  const i = process.argv.indexOf(`--${name}`);
  return i < 0 ? dflt : process.argv[i + 1];
};
const base = arg("base", "http://localhost:8101");
const PSQL = process.env.PSQL || "docker exec pg psql -U famichat -d browser_test";
const sql = (q) => execSync(`${PSQL} -At -c "${q}"`, { encoding: "utf8" }).trim();

const CAPTION = "grandma at the lake";
const PLACE = "GPSLatitude=35.6586N";
const failures = [];
const check = (ok, what) => {
  console.log(`${ok ? "ok  " : "FAIL"} ${what}`);
  if (!ok) failures.push(what);
};

async function signIn(browser, who, invite) {
  const ctx = await browser.newContext();
  const p = await ctx.newPage();
  const cdp = await ctx.newCDPSession(p);
  await cdp.send("WebAuthn.enable");
  await cdp.send("WebAuthn.addVirtualAuthenticator", { options: { protocol: "ctap2", transport: "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true } });
  p.on("console", (m) => { if (m.type() === "error") console.log(`  [${who} console] ${m.text()}`); });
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

// A 4000 x 3000 JPEG with a made-up place field after its start marker.
async function photoWithPlace(page) {
  const jpeg = Buffer.from(await page.evaluate(async () => {
    const c = new OffscreenCanvas(4000, 3000);
    const g = c.getContext("2d");
    g.fillStyle = "#3a7"; g.fillRect(0, 0, 4000, 3000);
    g.fillStyle = "#fff"; g.fillRect(1000, 1000, 800, 600);
    const blob = await c.convertToBlob({ type: "image/jpeg", quality: 0.9 });
    return [...new Uint8Array(await blob.arrayBuffer())];
  }));
  const body = Buffer.concat([Buffer.from("Exif\0\0"), Buffer.from(PLACE)]);
  const app1 = Buffer.concat([Buffer.from([0xff, 0xe1, (body.length + 2) >> 8, (body.length + 2) & 0xff]), body]);
  return Buffer.concat([jpeg.subarray(0, 2), app1, jpeg.subarray(2)]);
}

(async () => {
  const browser = await chromium.launch();
  const a = await signIn(browser, "A");
  const b = await signIn(browser, "B", a.invite);
  // A opened its page before B joined: open it again, so that both show
  // the same first conversation.
  await a.goto(`${base}/en`, { waitUntil: "networkidle" });
  // Both open the family conversation; the first texts make the group.
  for (const [p, t] of [[a, "hi from ann"], [b, "hi from ben"]]) {
    await p.locator("#message-input").fill(t);
    await p.locator("#send-message-button").click();
    await p.waitForTimeout(2500);
  }
  await b.waitForFunction(() => [...document.querySelectorAll("[data-encrypted-seq]")].some((s) => s.textContent === "hi from ann"), null, { timeout: 30000 }).catch(async () => { for (const p of [a, b]) console.log(p.url(), await p.evaluate(() => [...document.querySelectorAll("[data-encrypted-seq]")].map((s) => s.dataset.encryptedSeq + ":" + s.textContent))); });

  const photo = await photoWithPlace(a);
  await a.locator("#message-input").fill(CAPTION);
  await a.locator("#attach-input").setInputFiles({ name: "IMG_2041.jpg", mimeType: "image/jpeg", buffer: photo });
  await b.waitForSelector("img.ac-attachment-picture", { timeout: 60000 }).catch(() => {});

  const seen = await b.evaluate(async () => {
    const img = document.querySelector("img.ac-attachment-picture");
    if (!img) return null;
    await img.decode().catch(() => {});
    // The page's rules forbid fetch() of a blob: URL, so read the bytes the
    // device opened from its store (the same bytes the picture shows).
    const files = await new Promise((done, fail) => {
      const open = indexedDB.open("famichat-device");
      open.onerror = () => fail(open.error);
      open.onsuccess = () => {
        const all = open.result.transaction("files").objectStore("files").getAll();
        all.onsuccess = () => done(all.result);
        all.onerror = () => fail(all.error);
      };
    });
    const bytes = files.find((f) => f[0] === 0xff && f[1] === 0xd8) ?? new Uint8Array(0);
    const text = new TextDecoder("latin1").decode(bytes);
    return {
      width: img.naturalWidth, height: img.naturalHeight,
      found: bytes.length > 0,
      exif: text.includes("Exif"), gps: text.includes("GPSLatitude"),
      caption: img.closest("[data-encrypted-seq]").textContent,
    };
  });
  check(seen !== null, "B sees the photo as a picture");
  if (seen) {
    check(seen.width === 2560 && seen.height === 1920, `photo is 2560 x 1920 (got ${seen.width} x ${seen.height})`);
    check(seen.found, "B's device keeps the opened photo");
    check(!seen.gps && !seen.exif, "the photo B opened holds no place and no metadata");
    check(seen.caption.includes(CAPTION), "B sees the caption");
  }
  const own = await a.waitForSelector("img.ac-attachment-picture", { timeout: 30000 }).then(() => true, () => false);
  check(own, "A sees its own photo");

  // An SVG that says it is a picture: B gets a download, not a picture.
  await a.locator("#attach-input").setInputFiles({ name: "cute.svg", mimeType: "image/svg+xml", buffer: Buffer.from('<svg xmlns="http://www.w3.org/2000/svg" onload="alert(1)"/>') });
  const link = await b.waitForSelector("a.ac-attachment-file", { timeout: 60000 }).then(() => true, () => false);
  check(link, "B gets the SVG as a download link");
  const svgImgs = await b.evaluate(() => [...document.querySelectorAll("img")].filter((i) => i.src.startsWith("blob:") && !i.classList.contains("ac-attachment-picture") && !i.classList.contains("ac-attachment-preview")).length);
  check(svgImgs === 0, "no other picture is drawn from a file");
  const href = await b.evaluate(() => document.querySelector("a.ac-attachment-file")?.href);
  check(href?.startsWith("blob:"), "the download is a local blob: link (attachments.js gives it the type application/octet-stream)");

  // The server's side.
  check(sql("select count(*) from blobs") === "2", "the server keeps 2 blobs");
  check(sql("select count(*) from blobs where message_id is null") === "0", "each blob is named by its message");
  const hex = (s) => Buffer.from(s).toString("hex");
  for (const [what, needle] of [["caption", CAPTION], ["file name", "IMG_2041"], ["place", PLACE], ["SVG", "onload"]]) {
    const n = sql(`select (select count(*) from blob_segments where position('\\x${hex(needle)}'::bytea in bytes) > 0) + (select count(*) from messages where position('\\x${hex(needle)}'::bytea in coalesce(ciphertext, '')) > 0 or content like '%${needle}%')`);
    check(n === "0", `the server holds no ${what} in the clear`);
  }
  const jpegStart = photo.subarray(0, 64).toString("hex");
  check(sql(`select count(*) from blob_segments where position('\\x${jpegStart}'::bytea in bytes) > 0`) === "0", "the server holds no photo bytes in the clear");

  const shot = arg("shot", null);
  if (shot) await b.screenshot({ path: shot });
  await browser.close();
  if (failures.length) { console.log(`${failures.length} failed`); process.exit(1); }
  console.log("all passed");
})().catch((e) => { console.error(e); process.exit(1); });
