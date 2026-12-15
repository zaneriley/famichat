import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { inflateSync } from "node:zlib";
import { beforeAll, beforeEach, describe, expect, it } from "vitest";
import {
  base64,
  blurOf,
  DISPLAY_QUALITY,
  DISPLAY_SIDE,
  displayOf,
  download,
  INLINE_QUALITY,
  jpegScale,
  jpegSize,
  MAX_INLINE_BYTES,
  MAX_PREVIEW_BYTES,
  moviePicture,
  pictureSize,
  prepare,
  render,
  renderWaiting,
  safeName,
  sniff,
  upload,
} from "../../js/attachments.js";
import { PhotoGallery } from "../../js/photo_gallery";
import * as core from "../../wasm/core/famichat_mls_core.js";
import {
  blobSegments,
  initSync,
  openFile,
  sealFile,
} from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";
import { load as loadPacking } from "../../wasm/packing/run.js";
import { load as loadPdf } from "../../wasm/pdf/run.js";

beforeAll(() => {
  initSync({ module: wasmBytes });
});

// The size limits, from the list that the server's tests also read. They
// are not taken from attachments.js: a test that asks the code for its own
// limit passes with any limit (peer review 2026-12-11).
const LIMITS = JSON.parse(
  readFileSync(
    resolve(__dirname, "../../../../verification/media/limits.json"),
    "utf8",
  ),
);

// Picture headers with a given size (enough of each format for its size).
const jpeg = (w, h) =>
  Uint8Array.from([
    0xff,
    0xd8,
    0xff,
    0xe0,
    0,
    4,
    0,
    0,
    0xff,
    0xc0,
    0,
    17,
    8,
    h >> 8,
    h & 255,
    w >> 8,
    w & 255,
    3,
    0,
    0,
    0,
  ]);
const be32 = (n) => [n >>> 24, (n >>> 16) & 255, (n >>> 8) & 255, n & 255];
const png = (w, h) =>
  Uint8Array.from([
    0x89,
    0x50,
    0x4e,
    0x47,
    0x0d,
    0x0a,
    0x1a,
    0x0a,
    0,
    0,
    0,
    13,
    0x49,
    0x48,
    0x44,
    0x52,
    ...be32(w),
    ...be32(h),
    8,
    6,
  ]);
const gif = (w, h) =>
  Uint8Array.from([
    0x47,
    0x49,
    0x46,
    0x38,
    0x39,
    0x61,
    w & 255,
    w >> 8,
    h & 255,
    h >> 8,
  ]);
const webpX = (w, h) => {
  const b = new Uint8Array(30);
  b.set([0x52, 0x49, 0x46, 0x46], 0);
  b.set([0x57, 0x45, 0x42, 0x50, 0x56, 0x50, 0x38, 0x58], 8);
  const le24 = (n) => [n & 255, (n >> 8) & 255, n >> 16];
  b.set(le24(w - 1), 24);
  b.set(le24(h - 1), 27);
  return b;
};
const JPEG = jpeg(4, 3);
const PNG = png(4, 3);
const SVG = new TextEncoder().encode('<svg onload="alert(1)"></svg>');
const HTML = new TextEncoder().encode("<html><script>alert(1)</script>");

const fakeUrl = (bytes, type) => `blob:${type}:${bytes.length}`;

describe("safe display (ATT-05)", () => {
  // req: ATT-05
  it("shows a picture only when the type the sender gave and the bytes agree", () => {
    expect(sniff(JPEG)).toBe("image/jpeg");
    expect(sniff(PNG)).toBe("image/png");
    expect(sniff(SVG)).toBe(null);
    expect(displayOf("image/jpeg", JPEG)).toEqual({
      kind: "picture",
      type: "image/jpeg",
    });
    // A sender that lies: SVG or HTML called a picture is a download.
    for (const bytes of [SVG, HTML]) {
      for (const mime of ["image/png", "image/svg+xml", "text/html"]) {
        expect(displayOf(mime, bytes)).toEqual({
          kind: "file",
          type: "application/octet-stream",
        });
      }
    }
    // A PNG called a JPEG is not shown either: both must agree.
    expect(displayOf("image/jpeg", PNG).kind).toBe("file");
    // A header that cannot be read: a download.
    expect(
      displayOf("image/jpeg", Uint8Array.from([0xff, 0xd8, 0xff, 0xe0, 1]))
        .kind,
    ).toBe("file");
  });

  // req: ATT-05
  it("reads the size from the picture's own header, and a picture over 50 megapixels is a download", () => {
    expect(pictureSize(jpeg(4000, 3000))).toEqual({
      width: 4000,
      height: 3000,
    });
    expect(pictureSize(png(640, 480))).toEqual({ width: 640, height: 480 });
    expect(pictureSize(gif(320, 200))).toEqual({ width: 320, height: 200 });
    expect(pictureSize(webpX(2560, 1920))).toEqual({
      width: 2560,
      height: 1920,
    });
    // A small file that says it is huge: never drawn, whatever the sender says.
    expect(displayOf("image/png", png(60000, 60000)).kind).toBe("file");
    expect(displayOf("image/jpeg", jpeg(10000, 5001)).kind).toBe("file");
    expect(displayOf("image/jpeg", jpeg(10000, 5000)).kind).toBe("picture");
    expect(displayOf("image/gif", gif(65535, 65535)).kind).toBe("file");
    expect(displayOf("image/webp", webpX(16384, 16384)).kind).toBe("file");
  });

  // req: ATT-08
  it("a preview is a ThumbHash of at most 64 bytes, drawn as a blur on a canvas", () => {
    const rgba = new Uint8Array(100 * 50 * 4).fill(200);
    const preview = core.previewOf(100, 50, rgba);
    expect(preview.length).toBeLessThanOrEqual(MAX_PREVIEW_BYTES);
    const blur = blurOf(core.previewPixels(preview));
    expect(blur.width).toBe(32);
    expect(blur.rgba.length).toBe(blur.width * blur.height * 4);
    // Bytes from another person that are not a preview: no blur, no throw
    // that escapes (the page catches it), never a picture element.
    expect(() => core.previewPixels(Uint8Array.from([1, 2]))).toThrow();
    expect(blurOf(Uint8Array.from([0, 9, 0, 9, 1]))).toBe(null);

    const slot = document.createElement("span");
    const put = [];
    const getContext = HTMLCanvasElement.prototype.getContext;
    HTMLCanvasElement.prototype.getContext = () => ({
      putImageData: (data) => put.push(data),
    });
    globalThis.ImageData ??= class {
      constructor(data, width, height) {
        Object.assign(this, { data, width, height });
      }
    };
    try {
      renderWaiting(slot, { name: "a.jpg", size: 9, caption: "" }, blur);
    } finally {
      HTMLCanvasElement.prototype.getContext = getContext;
    }
    const canvas = slot.querySelector("canvas");
    expect(canvas.width).toBe(blur.width);
    expect(put.length).toBe(1);
    expect(slot.querySelector("img")).toBe(null);
  });

  // req: ATT-05
  it("puts names and captions in as text, never as HTML", () => {
    const slot = document.createElement("span");
    const attachment = {
      mime: "application/pdf",
      name: '<img src=x onerror="alert(1)">.pdf',
      size: 1234,
      caption: "<b>hi</b>",
      preview: "",
      width: 0,
      height: 0,
    };
    render(slot, attachment, HTML, fakeUrl);
    expect(slot.querySelector("img")).toBe(null);
    expect(slot.querySelector("b")).toBe(null);
    const link = slot.querySelector("a");
    expect(link.getAttribute("href")).toBe(
      `blob:application/octet-stream:${HTML.length}`,
    );
    expect(link.download).toBe(attachment.name);
    expect(slot.textContent).toContain("<b>hi</b>");

    renderWaiting(slot, attachment);
    expect(slot.querySelector("img")).toBe(null);
    expect(slot.textContent).toContain("<b>hi</b>");
  });

  // req: ATT-05
  it("a safe picture becomes an img with the checked type", () => {
    const slot = document.createElement("span");
    render(
      slot,
      {
        mime: "image/jpeg",
        name: "cat.jpg",
        size: 7,
        caption: "",
        width: 4,
        height: 3,
      },
      JPEG,
      fakeUrl,
    );
    const img = slot.querySelector("img");
    expect(img.getAttribute("src")).toBe(`blob:image/jpeg:${JPEG.length}`);
    expect(img.alt).toBe("cat.jpg");
  });

  it("file names lose controls, direction marks and paths", () => {
    expect(safeName("evil‮gpj.exe")).toBe("evil_gpj.exe");
    expect(safeName("../../etc/passwd")).toBe(".._.._etc_passwd");
    expect(safeName("..")).toBe("");
    expect(safeName("a\nb")).toBe("a_b");
    expect(
      new TextEncoder().encode(safeName("é".repeat(300))).length,
    ).toBeLessThanOrEqual(255);
  });
});

// The photo corpus (verification/media/corpus): metadata planted in each.
const corpus = (name) =>
  new Uint8Array(
    // Tests run in backend/assets.
    readFileSync(resolve("../../verification/media/corpus", name)),
  );
const planted = (bytes) =>
  ["PLANTED", "35.6586", "139.7454", "Tokyo", "iPhone"].filter((word) =>
    new TextDecoder("latin1").decode(bytes).includes(word),
  );

describe("prepare a photo (ATT-06, ATT-07, ATT-08)", () => {
  // A File stand-in: `size`, `slice` and `arrayBuffer` as the browser gives.
  const file = (type, name, bytes = JPEG, size = bytes.length) => ({
    type,
    name,
    size,
    slice: (from, to) => file(type, name, bytes.slice(from, to)),
    arrayBuffer: async () =>
      bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.length),
  });
  const draws = [];
  // The browser's drawing, standing in: a 4000 x 3000 photo; WebP comes
  // out as WebP; a copy of 9 bytes per 1000 pixels.
  const draw = {
    bitmap: async () => ({ width: 4000, height: 3000, close() {} }),
    encode: async (_bitmap, width, height, type, quality) => {
      draws.push({ width, height, type, quality });
      return {
        bytes: new Uint8Array(Math.ceil((width * height) / 1000) * 9),
        type,
      };
    },
    rgba: (_bitmap, width, height) =>
      new Uint8Array(width * height * 4).fill(90),
    seeThrough: () => false,
  };
  // Reads a PNG that has one IDAT part (8 bits, RGBA; filters none, left,
  // up): the test's own reader, with Node's zlib.
  const unPng = (png) => {
    const view = new DataView(png.buffer, png.byteOffset, png.length);
    const width = view.getUint32(16);
    const height = view.getUint32(20);
    expect([...png.subarray(24, 29)]).toEqual([8, 6, 0, 0, 0]);
    const idat = png.indexOf(0x49, 33) - 4;
    expect(String.fromCharCode(...png.subarray(idat + 4, idat + 8))).toBe(
      "IDAT",
    );
    const rows = inflateSync(
      png.subarray(idat + 8, idat + 8 + view.getUint32(idat)),
    );
    const stride = width * 4;
    const rgba = new Uint8Array(stride * height);
    for (let y = 0; y < height; y++)
      for (let x = 0; x < stride; x++) {
        const filter = rows[y * (stride + 1)];
        const left = x >= 4 ? rgba[y * stride + x - 4] : 0;
        const up = y > 0 ? rgba[(y - 1) * stride + x] : 0;
        rgba[y * stride + x] =
          rows[y * (stride + 1) + 1 + x] + [0, left, up][filter];
      }
    return { width, height, rgba };
  };
  beforeEach(() => {
    draws.length = 0;
  });

  // req: ATT-07
  it("a JPEG keeps its picture byte for byte and loses every planted field", async () => {
    for (const name of [
      "jpeg-phone.jpg",
      "jpeg-progressive.jpg",
      "jpeg-cmyk.jpg",
    ]) {
      const original = corpus(name);
      expect(planted(original)).not.toEqual([]);
      const ready = await prepare(
        file("image/jpeg", name, original),
        core,
        draw,
      );
      expect(planted(ready.bytes)).toEqual([]);
      expect(ready.mime).toBe("image/jpeg");
      expect(ready.name).toBe(name);
      // The same bytes as the Rust check (check.sh) gives: same code.
      expect(ready.bytes).toEqual(core.jpegWithoutMetadata(original));
      // Not drawn again: the only drawings are the preview and display copy.
      expect(draws.every((d) => d.width <= DISPLAY_SIDE)).toBe(true);
    }
  });

  // req: ATT-09
  it("a JPEG is packed smaller and unpacks to the same bytes; a HEIC is not packed", async () => {
    const packing = await loadPacking(
      readFileSync("wasm/packing/famichat_packing.wasm"),
    );
    const pack = async (bytes) => packing.pack(bytes);
    for (const name of ["jpeg-phone.jpg", "jpeg-progressive.jpg"]) {
      const ready = await prepare(
        file("image/jpeg", name, corpus(name)),
        core,
        draw,
        pack,
      );
      const packed = await ready.packed;
      expect(packed).not.toBeNull();
      expect(packed.length).toBeLessThan(ready.bytes.length);
      expect(packing.unpack(packed)).toEqual(ready.bytes);
    }
    const heic = await prepare(
      file("", "IMG_1.HEIC", corpus("photo-phone.heic")),
      core,
      draw,
      pack,
    );
    expect(await heic.packed).toBeNull();
    // Bytes that are not a packed file are refused, not shown.
    expect(packing.unpack(corpus("jpeg-phone.jpg"))).toBeNull();
  });

  // req: ATT-07
  it("a HEIC keeps its picture and loses its EXIF and XMP, and their length", async () => {
    const original = corpus("photo-phone.heic");
    expect(planted(original)).not.toEqual([]);
    // Chrome gives no type for HEIC: the first bytes decide.
    const ready = await prepare(file("", "IMG_1.HEIC", original), core, draw);
    expect(ready.mime).toBe("image/heic");
    // The picture's data is 32,257 bytes; the EXIF and XMP data were
    // 3,493. No zeros stay in their place.
    expect(ready.bytes.length).toBe(33214);
    expect(planted(ready.bytes)).toEqual([]);
    // The receiver's browser may not draw HEIC: it always gets a display copy.
    expect(ready.display).toMatchObject({
      mime: "image/jpeg",
      width: 1600,
      height: 1200,
    });
  });

  // req: ATT-07
  it("a photo the core refuses is not sent (it could hold the place)", async () => {
    const original = corpus("jpeg-phone.jpg");
    // A part the core does not know, right after the start.
    const odd = Uint8Array.from([
      0xff,
      0xd8,
      0xff,
      0xf0,
      0,
      4,
      1,
      2,
      ...original.slice(2),
    ]);
    await expect(
      prepare(file("image/jpeg", "a.jpg", odd), core, draw),
    ).rejects.toMatchObject({
      code: "cannot_prepare",
    });
  });

  // req: ATT-08
  it("a large photo gets a display copy of 1600 pixels and a preview", async () => {
    const ready = await prepare(
      file("image/jpeg", "a.jpg", corpus("jpeg-phone.jpg")),
      core,
      draw,
    );
    expect(ready).toMatchObject({ width: 4000, height: 3000 });
    expect(ready.display).toMatchObject({
      mime: "image/jpeg",
      width: 1600,
      height: 1200,
    });
    expect(ready.preview.length).toBeGreaterThan(4);
    expect(ready.preview.length).toBeLessThanOrEqual(MAX_PREVIEW_BYTES);
    expect(draws).toContainEqual({
      width: 1600,
      height: 1200,
      type: "image/jpeg",
      quality: DISPLAY_QUALITY,
    });
  });

  // req: ATT-11
  it("reads a JPEG's size from its frame header and asks the decoder for the smallest scale that is long enough", () => {
    // The corpus JPEGs are 640 x 480; the phone one has a small second picture in EXIF
    // (a second frame header inside APP1) that must be skipped.
    for (const name of [
      "jpeg-phone.jpg",
      "jpeg-progressive.jpg",
      "jpeg-cmyk.jpg",
    ])
      expect(jpegSize(corpus(name))).toEqual({ width: 640, height: 480 });
    expect(jpegSize(new Uint8Array([0xff, 0xd8, 0x00]))).toBe(null);
    // 3992 x 2992 for 800: 2/8 (998 x 748); for 1600: 4/8.
    const photo = { width: 3992, height: 2992 };
    expect(jpegScale(photo, 800)).toEqual({
      desiredWidth: 998,
      desiredHeight: 748,
    });
    expect(jpegScale(photo, 1600)).toEqual({
      desiredWidth: 1996,
      desiredHeight: 1496,
    });
    // A small photo is decoded whole.
    expect(jpegScale({ width: 640, height: 480 }, 800)).toEqual({
      desiredWidth: 640,
      desiredHeight: 480,
    });
  });

  // req: ATT-11
  it("a large photo gets an inline copy: a JPEG of at most 60,000 bytes, 800 pixels long when it fits", async () => {
    const jpegDraw = (perPixel) => ({
      ...draw,
      encode: async (bitmap, width, height, type, quality) => {
        const out = await draw.encode(bitmap, width, height, type, quality);
        const bytes = new Uint8Array(Math.ceil(width * height * perPixel));
        bytes.set([0xff, 0xd8, 0xff]);
        return { ...out, bytes };
      },
    });
    const photo = () => file("image/jpeg", "a.jpg", corpus("jpeg-phone.jpg"));
    const small = await prepare(photo(), core, jpegDraw(0.1));
    expect(small.inline.length).toBe(800 * 600 * 0.1);
    expect(draws).toContainEqual({
      width: 800,
      height: 600,
      type: "image/jpeg",
      quality: INLINE_QUALITY,
    });
    // With an inline copy, the display copy comes as a promise.
    expect(small.display).toBeInstanceOf(Promise);
    await small.display;
    // 800 and 640 pixels are too large at this many bytes; 480 fits.
    const dense = await prepare(photo(), core, jpegDraw(0.2));
    expect(dense.inline.length).toBe(480 * 360 * 0.2);
    expect(dense.inline.length).toBeLessThanOrEqual(MAX_INLINE_BYTES);
    // Nothing fits: no inline copy, and the message waits for the display copy.
    const none = await prepare(photo(), core, jpegDraw(1));
    expect(none.inline.length).toBe(0);
    expect(none.display).not.toBeInstanceOf(Promise);
  });

  // req: ATT-09
  // The display copy is sent as it is: packing it cost more time than its
  // smaller upload saved (photo loop round 6b).
  it("the photo is packed and its display copy is not", async () => {
    const packed = [];
    const pack = async (bytes) => {
      packed.push(bytes.length);
      return bytes.subarray(1);
    };
    const ready = await prepare(
      file("image/jpeg", "a.jpg", corpus("jpeg-phone.jpg")),
      core,
      draw,
      pack,
    );
    expect((await ready.packed).length).toBe(ready.bytes.length - 1);
    expect(ready.display.packed).toBeUndefined();
    expect(packed).toEqual([ready.bytes.length]);
  });

  // req: ATT-08
  it("a small photo has no display copy: the file itself is shown", async () => {
    const small = {
      ...draw,
      bitmap: async () => ({ width: 640, height: 480, close() {} }),
    };
    const ready = await prepare(
      file("image/jpeg", "a.jpg", corpus("jpeg-progressive.jpg")),
      core,
      small,
    );
    expect(ready.display).toBe(null);
    expect(ready).toMatchObject({ width: 640, height: 480 });
  });

  // req: ATT-07
  it("a HEIC the browser cannot draw is still sent, without metadata, with no preview", async () => {
    const chrome = {
      ...draw,
      bitmap: async () => {
        throw new Error("no HEVC");
      },
    };
    const ready = await prepare(
      file("image/heic", "IMG_1.HEIC", corpus("photo-phone.heic")),
      core,
      chrome,
    );
    expect(planted(ready.bytes)).toEqual([]);
    expect(ready).toMatchObject({ width: 0, display: null });
    expect(ready.preview.length).toBe(0);
  });

  // req: ATT-07
  it("a PNG keeps its pixel data byte for byte and loses its metadata", async () => {
    const original = corpus("png-screenshot.png");
    expect(planted(original)).not.toEqual([]);
    const ready = await prepare(
      file("image/png", "shot.png", original),
      core,
      draw,
    );
    expect(ready.mime).toBe("image/png");
    expect(planted(ready.bytes)).toEqual([]);
    // Not drawn again (round 4: a redrawn PNG was 49 to 67% larger).
    expect(ready.bytes).toEqual(core.pngWithoutMetadata(original));
    expect(draws.every((d) => d.width <= DISPLAY_SIDE)).toBe(true);
    // A PNG the core refuses (only a header here) is not sent.
    await expect(
      prepare(file("image/png", "x.png", PNG), core, draw),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-07 (media round M7)
  it("a WebP keeps its picture chunks byte for byte and loses its metadata", async () => {
    for (const name of ["webp-photo.webp", "webp-drawing.webp"]) {
      const original = corpus(name);
      expect(planted(original)).not.toEqual([]);
      // The first bytes decide, not the type the browser gives.
      const ready = await prepare(file("", name, original), core, draw);
      expect(ready.mime).toBe("image/webp");
      expect(planted(ready.bytes)).toEqual([]);
      expect(ready.bytes).toEqual(core.webpWithoutMetadata(original));
      expect(ready.bytes.length).toBeLessThan(original.length);
      // Not drawn again: the only drawings are the preview and the copies.
      expect(draws.every((d) => d.type === "image/jpeg")).toBe(true);
      expect(ready.width).toBe(4000);
      draws.length = 0;
    }
    // An animation gets no still display copy.
    const moving = await prepare(
      file("image/webp", "m.webp", corpus("webp-moving.webp")),
      core,
      draw,
    );
    expect(planted(moving.bytes)).toEqual([]);
    expect(moving).toMatchObject({
      mime: "image/webp",
      width: 0,
      display: null,
    });
    expect(draws).toEqual([]);
    // A WebP the core refuses (only a header here) is not sent.
    await expect(
      prepare(file("image/webp", "x.webp", webpX(4000, 3000)), core, draw),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-07 (media round M8)
  it("a GIF keeps its pictures byte for byte and loses its comment and XMP", async () => {
    const original = corpus("gif-moving.gif");
    expect(planted(original)).not.toEqual([]);
    const ready = await prepare(file("", "m.gif", original), core, draw);
    expect(ready).toMatchObject({ mime: "image/gif", width: 0, display: null });
    expect(planted(ready.bytes)).toEqual([]);
    expect(ready.bytes).toEqual(core.gifWithoutMetadata(original));
    expect(draws).toEqual([]);
    await expect(
      prepare(file("image/gif", "x.gif", gif(4, 3)), core, draw),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-07 (media round M10)
  it("an MP3 keeps its sound frames and loses its tags", async () => {
    const original = corpus("mp3-voice.mp3");
    expect(planted(original)).not.toEqual([]);
    for (const [type, name] of [
      ["audio/mpeg", "voice"],
      ["", "voice.MP3"],
    ]) {
      const ready = await prepare(file(type, name, original), core, draw);
      expect(ready).toMatchObject({ mime: "audio/mpeg", display: null });
      expect(planted(ready.bytes)).toEqual([]);
      expect(ready.bytes).toEqual(core.mp3WithoutMetadata(original));
    }
    // A file called MP3 that is not sound frames is not sent.
    await expect(
      prepare(
        file("audio/mpeg", "x.mp3", Uint8Array.from(ascii("ID3 no sound"))),
        core,
        draw,
      ),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-06 (media round M9)
  it("any other picture is sent as a PNG of the same size", async () => {
    const png = core.pngWithoutMetadata(corpus("png-screenshot.png"));
    const asPng = {
      ...draw,
      encode: async (bitmap, width, height, type, quality) => {
        const made = await draw.encode(bitmap, width, height, type, quality);
        return type === "image/png" ? { bytes: png, type } : made;
      },
    };
    const bmp = corpus("bmp-scan.bmp");
    const ready = await prepare(
      file("image/bmp", "scan.bmp", bmp),
      core,
      asPng,
    );
    expect(ready).toMatchObject({ mime: "image/png", name: "scan.png" });
    expect(ready.bytes).toEqual(png);
    // Drawn once at its full size, as a PNG: never smaller, never a JPEG.
    expect(draws[0]).toMatchObject({
      width: 4000,
      height: 3000,
      type: "image/png",
    });
    expect(draws.filter((d) => d.type === "image/png").length).toBe(1);
    // A browser that cannot draw it, or that gives no PNG: not sent.
    const broken = {
      ...draw,
      bitmap: async () => Promise.reject(new Error("no")),
    };
    await expect(
      prepare(file("image/bmp", "x.bmp", bmp), core, broken),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
    const noPng = {
      ...draw,
      encode: async () => ({ bytes: png, type: "image/jpeg" }),
    };
    await expect(
      prepare(file("image/bmp", "x.bmp", bmp), core, noPng),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-06 (peer review 2026-12-11, R1; the ICO and the words after
  // a BMP's pixels came from the planted-fault round of the same day)
  it("a picture with see-through pixels is a PNG of its pixels with alpha apart, never from the canvas, never as it is", async () => {
    const width = 5;
    const height = 3;
    const rgba = Uint8Array.from({ length: width * height * 4 }, (_, i) =>
      i % 4 === 3 ? (i * 7) % 256 : (i * 37 + 11) % 256,
    );
    const through = {
      ...draw,
      seeThrough: () => true,
      unmultiplied: async () => ({ width, height, rgba }),
    };
    const bmp = corpus("bmp-alpha.bmp");
    const ready = await prepare(
      file("image/bmp", "logo.bmp", bmp),
      core,
      through,
    );
    expect(ready).toMatchObject({ mime: "image/png", name: "logo.png" });
    expect(draws.filter((d) => d.type === "image/png").length).toBe(0);
    expect(unPng(ready.bytes)).toEqual({ width, height, rgba });
    // A browser that cannot read the pixels so: not sent.
    const cannot = {
      ...through,
      unmultiplied: async () => Promise.reject(new Error("no WebGL")),
    };
    await expect(
      prepare(file("image/bmp", "logo.bmp", bmp), core, cannot),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  it("sends another file as it is", async () => {
    const zipBytes = Uint8Array.from(ascii("PK\u0003\u0004 ..."));
    const zip = await prepare(
      file("application/zip", "x.zip", zipBytes),
      core,
      draw,
    );
    expect(draws).toEqual([]);
    expect(zip.bytes).toEqual(zipBytes);
    expect(zip).toMatchObject({
      mime: "application/zip",
      width: 0,
      display: null,
    });
  });

  // req: ATT-07 (media round M13)
  it("a PDF is written again without its metadata; a locked or signed one goes as it is", async () => {
    const module = await loadPdf(readFileSync("wasm/pdf/famichat_pdf.wasm"));
    const pdf = async (bytes) => module.clean(bytes);
    const send = (name, type = "application/pdf") =>
      prepare(file(type, name, corpus(name)), core, draw, undefined, pdf);
    const text = (bytes) => Buffer.from(bytes).toString("latin1");
    for (const name of ["pdf-report.pdf", "pdf-compact.pdf"]) {
      expect(text(corpus(name))).toContain("PLANTED");
      // Known by its first bytes, whatever type the browser gives.
      const ready = await send(
        name,
        name === "pdf-report.pdf" ? "" : undefined,
      );
      expect(ready).toMatchObject({
        mime: "application/pdf",
        name,
        width: 0,
        display: null,
      });
      expect(text(ready.bytes).startsWith("%PDF-")).toBe(true);
      expect(text(ready.bytes)).not.toContain("PLANTED");
      expect(text(ready.bytes)).not.toContain("/Info");
      expect(ready.bytes.length).toBeLessThan(corpus(name).length);
      // A clean file cleaned again is the same bytes.
      expect((await pdf(ready.bytes)).bytes).toEqual(ready.bytes);
    }
    for (const name of [
      "pdf-locked.pdf",
      "pdf-owner-locked.pdf",
      "pdf-signed.pdf",
    ]) {
      expect((await send(name)).bytes).toEqual(corpus(name));
    }
    expect(draws).toEqual([]);
    // Not a PDF that the module reads, or the module stopped: not sent.
    const broken = file(
      "application/pdf",
      "x.pdf",
      Uint8Array.from(ascii("%PDF-1.7 ...")),
    );
    await expect(
      prepare(broken, core, draw, undefined, pdf),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
    await expect(prepare(broken, core, draw)).rejects.toMatchObject({
      code: "cannot_prepare",
    });
    const named = file(
      "text/plain",
      "notes.pdf",
      Uint8Array.from(ascii("hello")),
    );
    await expect(
      prepare(named, core, draw, undefined, pdf),
    ).rejects.toMatchObject({ code: "cannot_prepare" });
  });

  // req: ATT-04
  it("a file over 500 MB, and a file over 100 MB that is no movie, is refused before it is read", async () => {
    const unread = (type, name, size, head) => ({
      type,
      name,
      size,
      // Only the first bytes may be read, to know what the file is.
      slice: (from, to) => {
        if (from !== 0 || to > 64) throw new Error("read");
        return { arrayBuffer: async () => head.buffer };
      },
      arrayBuffer: async () => {
        throw new Error("read");
      },
    });
    const nothing = new Uint8Array(64);
    for (const huge of [
      {
        ...unread("video/mp4", "big.mp4", LIMITS.movie_bytes + 1, nothing),
        slice: () => {
          throw new Error("read");
        },
      },
      unread("application/zip", "big.zip", LIMITS.file_bytes + 1, nothing),
      unread("image/png", "big.png", LIMITS.file_bytes + 1, PNG),
    ])
      await expect(prepare(huge, core, draw)).rejects.toMatchObject({
        code: "too_large",
      });
    // A file of the limit itself goes.
    const zip = Uint8Array.from(ascii("PK plain bytes"));
    const most = {
      ...file("application/zip", "most.zip", zip),
      size: LIMITS.file_bytes,
    };
    expect((await prepare(most, core, draw)).bytes).toEqual(zip);
  });
});

describe("show a photo with its display copy (ATT-08)", () => {
  const attachment = {
    mime: "image/jpeg",
    name: "beach.jpg",
    size: 5000,
    caption: "",
    width: 4000,
    height: 3000,
    display: { mime: "image/webp", width: 1600, height: 1200 },
  };
  const WEBP = webpX(1600, 1200);

  it("keeps the same focused stack and gesture while originals arrive", async () => {
    const root = document.createElement("div");
    root.innerHTML =
      '<div id="attach-status"></div><div id="messages-list"></div>';
    document.body.append(root);
    const slots = Array.from({ length: 3 }, () => {
      const row = document.createElement("div");
      const slot = document.createElement("span");
      slot.dataset.filled = "";
      root.lastElementChild.append(row);
      row.append(slot);
      render(slot, attachment, WEBP, fakeUrl);
      return slot;
    });
    root.dataset.appearance = "plain";
    const gallery = new PhotoGallery(root);
    try {
      const track = root.querySelector(".ac-slides");
      const card = track.children[1];
      card.click();
      card.focus();
      Object.defineProperty(track, "clientWidth", { value: 200 });
      track.setPointerCapture = () => {};
      const press = {
        pointerId: 1,
        isPrimary: true,
        button: 0,
        clientX: 150,
        clientY: 0,
        timeStamp: 0,
      };
      track.onpointerdown(press);
      track.onpointermove({ ...press, clientX: 90, timeStamp: 100 });
      for (const slot of slots) render(slot, attachment, WEBP, fakeUrl, JPEG);
      await Promise.resolve();
      expect(root.querySelector(".ac-slides")).toBe(track);
      expect(document.activeElement).toBe(card);
      expect(card.dataset.depth).toBe("0");
      expect(root.querySelectorAll("a[download]")).toHaveLength(3);
      track.onpointerup({
        ...press,
        type: "pointerup",
        clientX: 90,
        timeStamp: 130,
      });
      expect(track.children[2].dataset.depth).toBe("0");
    } finally {
      gallery.destroy();
      root.remove();
    }
  });

  // req: ATT-08
  it("shows the display copy first, then links the full file to it", () => {
    const slot = document.createElement("span");
    render(slot, { ...attachment, caption: "Beach" }, WEBP, fakeUrl);
    expect(slot.querySelector("[data-attachment-caption]")?.textContent).toBe(
      "Beach",
    );
    expect(
      slot.querySelector("img")?.hasAttribute("data-attachment-picture"),
    ).toBe(true);
    const img = slot.querySelector("img");
    expect(img.getAttribute("src")).toBe(`blob:image/webp:${WEBP.length}`);
    expect(img.width).toBe(1600);
    expect(slot.querySelector("a")).toBe(null);
    render(slot, attachment, WEBP, fakeUrl, JPEG);
    const link = slot.querySelector("a");
    expect(link.getAttribute("href")).toBe(
      `blob:application/octet-stream:${JPEG.length}`,
    );
    expect(link.download).toBe("beach.jpg");
    expect(link.querySelector("img")).not.toBe(null);
  });

  // req: ATT-05
  it("a display copy whose bytes are not its type is a download, not a picture", () => {
    const slot = document.createElement("span");
    render(slot, attachment, SVG, fakeUrl);
    expect(slot.querySelector("img")).toBe(null);
    expect(slot.querySelector("a").getAttribute("href")).toContain(
      "octet-stream",
    );
  });
});

const ascii = (text) => Array.from(text, (c) => c.charCodeAt(0));
const box = (name, ...parts) => {
  const body = parts.flatMap((p) =>
    typeof p === "string" ? ascii(p) : Array.from(p),
  );
  return [...be32(8 + body.length), ...ascii(name), ...body];
};
const PLACE = "+35.6586+139.7454+012.000/";

// A phone movie: an Android-style "\u00A9xyz" and an iPhone-style meta item.
function movie({ extra = [] } = {}) {
  const keys = box(
    "keys",
    [0, 0, 0, 0],
    be32(2),
    box("mdta", "com.apple.quicktime.location.ISO6709"),
    box("mdta", "com.apple.quicktime.make"),
  );
  const ilst = box(
    "ilst",
    [
      ...be32(8 + 8 + 8 + PLACE.length),
      ...be32(1),
      ...box("data", [0, 0, 0, 1, 0, 0, 0, 0], PLACE),
    ],
    [
      ...be32(8 + 8 + 8 + 5),
      ...be32(2),
      ...box("data", [0, 0, 0, 1, 0, 0, 0, 0], "Apple"),
    ],
  );
  return Uint8Array.from([
    ...box("ftyp", "qt  ", [0, 0, 0, 0], "qt  "),
    ...box(
      "moov",
      box("mvhd", new Uint8Array(100)),
      box("udta", box("\u00A9xyz", [0, 17, 0x15, 0xc7], "+35.6586+139.7454/")),
      box("meta", box("hdlr", new Uint8Array(24)), keys, ilst),
    ),
    ...extra,
    ...box("mdat", new Uint8Array(64)),
  ]);
}

describe("a movie leaves without its place (ATT-06)", () => {
  const text = (bytes) => new TextDecoder("latin1").decode(bytes);

  // req: ATT-06
  it("prepare makes a real phone movie again: index first, video and sound only, no place", async () => {
    const bytes = corpus("movie-phone.mp4");
    const f = {
      type: "video/mp4",
      name: "VID_0001.mp4",
      size: bytes.length,
      slice: (a, b) => ({ arrayBuffer: async () => bytes.slice(a, b).buffer }),
      arrayBuffer: async () => bytes.slice().buffer,
    };
    const ready = await prepare(f, core);
    expect(ready.bytes).toEqual(core.movieWithoutMetadata(bytes));
    const kinds = [];
    const view = new DataView(ready.bytes.buffer, ready.bytes.byteOffset);
    for (let at = 0; at < ready.bytes.length; ) {
      kinds.push(text(ready.bytes.subarray(at + 4, at + 8)));
      at += view.getUint32(at);
    }
    expect(kinds).toEqual(["ftyp", "moov", "mdat"]);
    expect(text(ready.bytes)).not.toContain("loci");
    expect(ready.bytes.length).toBeLessThanOrEqual(bytes.length);
  });

  // req: ATT-06
  it("a movie the core refuses is refused, never sent as it was picked", async () => {
    // A fragmented movie (it has a "moof") with a planted make, model and
    // serial number, and a movie with no video or sound track: the core
    // refuses both.
    const fragmented = movie({
      extra: [
        ...box("udta", "PLANTEDMAKE PLANTEDMODEL SN-PLANTED"),
        ...box("moof", box("mfhd", new Uint8Array(8))),
      ],
    });
    for (const [type, name, bytes] of [
      ["video/mp4", "fragmented.mp4", fragmented],
      ["video/quicktime", "IMG_0001.MOV", movie()],
      ["", "clip", movie()],
    ]) {
      expect(() => core.movieWithoutMetadata(bytes)).toThrow();
      let read = 0;
      const f = {
        type,
        name,
        size: bytes.length,
        slice: (a, b) => ({
          arrayBuffer: async () => bytes.slice(a, b).buffer,
        }),
        arrayBuffer: async () => {
          read += 1;
          return bytes.slice().buffer;
        },
      };
      await expect(prepare(f, core)).rejects.toMatchObject({
        code: "cannot_prepare",
      });
      expect(read).toBe(1);
    }
  });
});

describe("a movie's first frame goes in the message (ATT-11, video loop V1)", () => {
  const text = (bytes) => new TextDecoder("latin1").decode(bytes);
  const movieFile = (bytes) => ({
    type: "video/quicktime",
    name: "IMG_0002.MOV",
    size: bytes.length,
    slice: (a, b) => ({ arrayBuffer: async () => bytes.slice(a, b).buffer }),
    arrayBuffer: async () => bytes.slice().buffer,
  });
  const draw = (frame) => ({
    movieFrame: async () => {
      if (!frame) throw new Error("movie: cannot decode");
      return { bitmap: { ...frame, close() {} }, ...frame };
    },
    encode: async (_bitmap, width, height) => {
      const bytes = new Uint8Array(Math.ceil((width * height) / 1000) * 9);
      bytes.set([0xff, 0xd8, 0xff, 0xe0]);
      return { bytes, type: "image/jpeg" };
    },
    rgba: (_bitmap, width, height) =>
      new Uint8Array(width * height * 4).fill(90),
  });

  // req: ATT-11
  it("a movie the browser can decode goes with its first frame, blur, size and length", async () => {
    const frame = { width: 1920, height: 1080, duration_ms: 30000 };
    const ready = await prepare(
      movieFile(corpus("movie-phone.mp4")),
      core,
      draw(frame),
    );
    expect(ready.bytes).toBe(null);
    expect(text(await ready.later())).not.toContain("loci");
    expect([ready.width, ready.height, ready.duration_ms]).toEqual([
      1920, 1080, 30000,
    ]);
    expect([...ready.inline.subarray(0, 3)]).toEqual([0xff, 0xd8, 0xff]);
    expect(ready.inline.length).toBeLessThanOrEqual(60000);
    expect(ready.preview.length).toBeGreaterThan(0);
    expect(ready.display).toBe(null);
  });

  // req: ATT-11
  it("a movie the browser cannot decode (HEVC in some browsers) still goes, without a frame", async () => {
    const ready = await prepare(
      movieFile(corpus("movie-phone.mp4")),
      core,
      draw(null),
    );
    expect(ready.inline ?? new Uint8Array(0)).toHaveLength(0);
    expect(ready.preview).toHaveLength(0);
    expect(text(ready.bytes)).not.toContain("loci");
  });

  // req: ATT-11
  it("on the receiver the first frame stays as the face of the movie's link", () => {
    const frame = JPEG;
    const attachment = {
      mime: "video/quicktime",
      name: "IMG_0002.MOV",
      size: 5000,
      caption: "",
      width: 1920,
      height: 1080,
      inline: btoa(String.fromCharCode(...JPEG)),
      display: null,
    };
    const slot = document.createElement("span");
    render(slot, attachment, movie(), fakeUrl);
    const link = slot.querySelector("a.ac-attachment-file");
    expect(link.download).toBe("IMG_0002.MOV");
    const still = link.querySelector("img");
    expect(still.getAttribute("src")).toBe(`blob:image/jpeg:${frame.length}`);
    expect(still.dataset.copy).toBe("inline");
    // Without a frame: the name and size, as before.
    render(slot, { ...attachment, inline: "" }, movie(), fakeUrl);
    expect(slot.querySelector("a img")).toBe(null);
  });
});

describe("upload and download through the server's rules", () => {
  // A stand-in for the blob API: fixed segment size, write once, read only
  // after the tie (here: after `tie()`).
  function blobServer() {
    const blobs = new Map();
    return {
      blobs,
      api: async (method, path, body, options) => {
        const m = path.match(/blobs\/(\w+)\/segments\/(\d+)$/);
        if (method === "POST" && /\/blobs$/.test(path)) {
          const id = `b${blobs.size}`;
          const step = 1048592;
          blobs.set(id, { size: body.size, parts: [], tied: false });
          return {
            status: 201,
            body: {
              data: {
                id,
                size: body.size,
                segments: Math.ceil(body.size / step),
                segment_bytes: step,
              },
            },
          };
        }
        if (m) {
          const blob = blobs.get(m[1]);
          if (method === "PUT") {
            blob.parts[Number(m[2])] = body.slice();
            return { status: 204, body: null };
          }
          if (!blob.tied || !options?.bytes) return { status: 404, body: null };
          return { status: 200, body: blob.parts[Number(m[2])] };
        }
        return { status: 404, body: null };
      },
    };
  }

  // req: ATT-01
  it("a 2.5 MiB file goes up in 3 segments and opens to the same bytes", async () => {
    const file = new Uint8Array(2.5 * 1024 * 1024).map(
      (_, i) => (i * 7) & 0xff,
    );
    const sealed = sealFile(file);
    const sealedBlob = sealed.takeBlob();
    const server = blobServer();
    const id = await upload(server.api, "conv", sealedBlob);
    const stored = server.blobs.get(id);
    expect(stored.parts.length).toBe(3);
    expect(blobSegments(sealed.size)).toBe(3);

    // Nobody reads before the message names it.
    await expect(download(server.api, id, 3)).rejects.toThrow("404");
    stored.tied = true;

    const blob = await download(server.api, id, blobSegments(sealed.size));
    expect(blob).toEqual(sealedBlob);
    const opened = openFile(sealed.key, sealed.sha256, sealed.size, blob);
    expect(opened).toEqual(file);
    // The key round-trips through the message as base64.
    expect(base64.decode(base64.encode(sealed.key))).toEqual(sealed.key);
  });

  // req: ATT-01
  it("bytes the server changed do not open", async () => {
    const sealed = sealFile(new Uint8Array(5000).fill(9));
    const server = blobServer();
    const id = await upload(server.api, "conv", sealed.takeBlob());
    server.blobs.get(id).tied = true;
    server.blobs.get(id).parts[0][100] ^= 1;
    const blob = await download(server.api, id, 1);
    expect(() =>
      openFile(sealed.key, sealed.sha256, sealed.size, blob),
    ).toThrow();
  });
});

describe("every video plays: a 720p copy first, unusual video refused (ATT-12, video loop V5)", () => {
  const text = (bytes) => new TextDecoder("latin1").decode(bytes);
  const file = (bytes, type = "video/quicktime", name = "IMG_0003.MOV") => ({
    type,
    name,
    size: bytes.length,
    slice: (a, b) => ({ arrayBuffer: async () => bytes.slice(a, b).buffer }),
    arrayBuffer: async () => bytes.slice().buffer,
  });
  const frame = { width: 1920, height: 1080, duration_ms: 30000 };
  const draw = ({ look, copy = null }) => ({
    movieFrame: async () => ({ bitmap: { ...frame, close() {} }, ...frame }),
    movieLook: async () => {
      if (look === "throw") throw new Error("movie: unreadable");
      return look;
    },
    movieCopy: async () => {
      if (!copy) throw new Error("movie: no encoder");
      return copy;
    },
    encode: async (_bitmap, width, height) => {
      const bytes = new Uint8Array(Math.ceil((width * height) / 1000) * 9);
      bytes.set([0xff, 0xd8, 0xff, 0xe0]);
      return { bytes, type: "image/jpeg" };
    },
    rgba: (_bitmap, width, height) =>
      new Uint8Array(width * height * 4).fill(90),
  });
  const big = { video: true, codec: "hevc", decodable: true, needed: true };

  // req: ATT-12
  it("a WebM, MKV or AVI file is refused before anything is read or sent", async () => {
    const webm = new Uint8Array([0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0]);
    for (const [type, name] of [
      ["video/webm", "clip.webm"],
      ["", "clip.mkv"],
      ["video/x-msvideo", "clip.avi"],
    ])
      await expect(
        prepare(file(webm, type, name), core, draw({ look: big })),
      ).rejects.toMatchObject({ code: "unusual_movie" });
  });

  // req: ATT-12
  it("a movie in a codec no receiver plays, which this browser cannot decode, is refused", async () => {
    const look = { video: true, codec: "prores", decodable: false };
    await expect(
      prepare(file(corpus("movie-phone.mp4")), core, draw({ look })),
    ).rejects.toMatchObject({ code: "unusual_movie" });
    await expect(
      prepare(file(corpus("movie-phone.mp4")), core, draw({ look: "throw" })),
    ).rejects.toMatchObject({ code: "unusual_movie" });
  });

  // req: ATT-12
  it("an HEVC movie this browser cannot decode still goes, as the original alone", async () => {
    const look = { video: true, codec: "hevc", decodable: false, needed: true };
    const ready = await prepare(
      file(corpus("movie-phone.mp4")),
      core,
      draw({ look }),
    );
    expect(ready.copy).toBe(null);
    expect(text(await ready.later())).not.toContain("loci");
  });

  // req: ATT-04 (media round M11)
  it("a movie over 100 MB goes only when no device holds it whole", async () => {
    const movie = corpus("movie-phone.mp4");
    const large = (size) => ({ ...file(movie, "video/mp4", "long.mp4"), size });
    const sealMovie = async () => null;
    const ways = {
      all: { ...draw({ look: big }), sealMovie },
      // No worker that seals from parts of the file.
      noWorker: draw({ look: big }),
      // No display copy: the movie plays everywhere, or it cannot be
      // decoded here; the receiver's player would hold the original.
      noCopy: { ...draw({ look: { ...big, needed: false } }), sealMovie },
      notDecoded: {
        ...draw({ look: { ...big, decodable: false } }),
        sealMovie,
      },
      // No first frame: the movie would be read whole.
      noFrame: {
        ...draw({ look: big }),
        sealMovie,
        movieFrame: async () => null,
      },
    };
    const ready = await prepare(large(LIMITS.file_bytes + 1), core, ways.all);
    expect(ready.bytes).toBe(null);
    expect(ready.copy).not.toBe(null);
    expect(typeof ready.sealed).toBe("function");
    // The whole-file way is closed for it.
    await expect(ready.later()).rejects.toMatchObject({ code: "too_large" });
    await prepare(large(LIMITS.movie_bytes), core, ways.all);
    await expect(
      prepare(large(LIMITS.movie_bytes + 1), core, ways.all),
    ).rejects.toMatchObject({ code: "too_large" });
    for (const way of ["noWorker", "noCopy", "notDecoded", "noFrame"]) {
      await expect(
        prepare(large(LIMITS.file_bytes + 1), core, ways[way]),
        way,
      ).rejects.toMatchObject({ code: "too_large" });
      // At the limit of other files, each of these ways still sends it.
      await prepare(large(LIMITS.file_bytes), core, ways[way]);
    }
  });

  // The top-level parts of a fragmented MP4, as the movie worker gives
  // them: the tracks first, then each `moof` with its `mdat`.
  const chunksOf = (bytes) => {
    const view = new DataView(bytes.buffer, bytes.byteOffset);
    const chunks = [];
    let from = 0;
    for (let at = 0; at < bytes.length; ) {
      const kind = text(bytes.subarray(at + 4, at + 8));
      at += view.getUint32(at);
      if (kind === "moov" || kind === "mdat" || at >= bytes.length) {
        chunks.push(bytes.slice(from, at));
        from = at;
      }
    }
    return chunks;
  };

  // req: ATT-12
  it("a large movie gets a display copy in parts, each without metadata; the original is unchanged by it", async () => {
    // The corpus movie in pieces stands in for the encoder's output: it
    // has a place box, handler names and x264's settings in its samples.
    const made = corpus("movie-pieces.mp4");
    for (const planted of ["loci", "VideoHandler", "x264"])
      expect(text(made)).toContain(planted);
    const chunks = chunksOf(made);
    expect(chunks.length).toBeGreaterThan(2);
    const drawn = {
      ...draw({ look: { ...big, duration_ms: 1000 } }),
      movieCopy: async (_file, each) => {
        for (const chunk of chunks) each(chunk);
        return { bytes: made.length };
      },
    };
    const ready = await prepare(file(corpus("movie-phone.mp4")), core, drawn);
    expect(ready.display).toBe(null);
    const parts = [];
    expect(await ready.copy((bytes) => parts.push(bytes))).toBe(true);
    // The index at the end (`mfra`) is dropped: it is not needed to play.
    expect(text(chunks.at(-1)).slice(4, 8)).toBe("mfra");
    expect(parts.length).toBe(chunks.length - 1);
    const copy = new Uint8Array(parts.flatMap((part) => [...part]));
    for (const planted of ["loci", "VideoHandler", "x264", "Lavf"])
      expect(text(copy)).not.toContain(planted);
    expect(text(parts[0]).indexOf("moov")).toBeGreaterThan(0);
    expect(text(parts[0])).toContain("mehd");
    expect(text(parts[1]).slice(4, 8)).toBe("moof");
    expect(moviePicture(parts[0])).toEqual({ width: 320, height: 180 });
    expect(text(await ready.later())).not.toContain("loci");
  });

  // req: ATT-12
  it("a low bit rate H.264 movie needs no copy, and a copy that stops says so", async () => {
    const small = { video: true, codec: "avc", decodable: true, needed: false };
    const plain = await prepare(
      file(corpus("movie-phone.mp4")),
      core,
      draw({ look: small }),
    );
    expect(plain.copy).toBe(null);
    // The encoder fails: no parts, and the answer is false.
    const failed = await prepare(
      file(corpus("movie-phone.mp4")),
      core,
      draw({ look: big }),
    );
    const parts = [];
    expect(await failed.copy((bytes) => parts.push(bytes))).toBe(false);
    expect(parts).toHaveLength(0);
    // The core refuses a part (a movie part before the tracks): the copy
    // stops there.
    const chunks = chunksOf(corpus("movie-pieces.mp4"));
    const wrong = {
      ...draw({ look: big }),
      movieCopy: async (_file, each) => {
        each(chunks[1]);
        each(chunks[0]);
      },
    };
    const stopped = await prepare(file(corpus("movie-phone.mp4")), core, wrong);
    expect(await stopped.copy((bytes) => parts.push(bytes))).toBe(false);
    expect(parts).toHaveLength(0);
  });
});
