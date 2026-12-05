import { beforeAll, describe, expect, it } from "vitest";
import {
  base64,
  displayOf,
  download,
  MAX_FILE_BYTES,
  MAX_PREVIEW_BYTES,
  MAX_SIDE,
  pictureSize,
  prepare,
  render,
  renderWaiting,
  safeName,
  sniff,
  stripPlace,
  upload,
} from "../../js/attachments.js";
import {
  blobSegments,
  initSync,
  openFile,
  sealFile,
} from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";

beforeAll(() => {
  initSync({ module: wasmBytes });
});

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

  // req: ATT-05
  it("a preview is drawn only when it is a JPEG of at most 64 x 64", () => {
    const slot = document.createElement("span");
    const att = (preview) => ({
      name: "a.jpg",
      size: 9,
      caption: "",
      preview: base64.encode(preview),
    });
    renderWaiting(slot, att(jpeg(24, 18)), fakeUrl);
    expect(slot.querySelector("img")).not.toBe(null);
    renderWaiting(slot, att(jpeg(30000, 30000)), fakeUrl);
    expect(slot.querySelector("img")).toBe(null);
    renderWaiting(slot, att(png(24, 18)), fakeUrl);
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

    renderWaiting(slot, attachment, fakeUrl);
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

describe("prepare a photo (ATT-06)", () => {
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
  const draw = {
    bitmap: async () => ({ width: 5000, height: 3000, close() {} }),
    encode: async (_bitmap, width, height, type) => {
      draws.push({ width, height, type });
      // The drawing has only pixels: a new JPEG/PNG with no metadata.
      return type === "image/png" ? PNG : JPEG;
    },
  };

  // req: ATT-06
  it("draws a photo again at most 2560 pixels long, with a small preview", async () => {
    draws.length = 0;
    const ready = await prepare(file("image/jpeg", "IMG_0001.HEIC.jpeg"), draw);
    expect(ready).toMatchObject({
      mime: "image/jpeg",
      name: "IMG_0001.HEIC.jpg",
      width: MAX_SIDE,
      height: 1536,
    });
    expect(draws[0]).toEqual({ width: 2560, height: 1536, type: "image/jpeg" });
    expect(Math.max(draws[1].width, draws[1].height)).toBe(24);
    expect(ready.preview.length).toBeLessThanOrEqual(MAX_PREVIEW_BYTES);
  });

  // req: ATT-06
  it("never sends the original bytes of a photo (they hold the place)", async () => {
    const withPlace = Uint8Array.from([
      ...JPEG,
      ...new TextEncoder().encode("GPSLatitude"),
    ]);
    const ready = await prepare(file("image/jpeg", "a.jpg", withPlace), draw);
    expect(ready.bytes).toEqual(JPEG);
  });

  it("sends a GIF or another file as it is", async () => {
    draws.length = 0;
    const moving = gif(4, 3);
    const pdfBytes = Uint8Array.from(ascii("%PDF-1.7 ..."));
    const sent = await prepare(file("image/gif", "x.gif", moving), draw);
    const pdf = await prepare(file("application/pdf", "x.pdf", pdfBytes), draw);
    expect(draws).toEqual([]);
    expect(sent.bytes).toEqual(moving);
    expect(pdf.bytes).toEqual(pdfBytes);
    expect(pdf).toMatchObject({ mime: "application/pdf", width: 0 });
  });

  // req: ATT-06
  it("a picture the browser cannot draw (HEIC) is refused, never sent with its place", async () => {
    const broken = {
      ...draw,
      bitmap: async () => {
        throw new Error("no");
      },
    };
    const heic = Uint8Array.from([
      0,
      0,
      0,
      24,
      ...ascii("ftypheic"),
      0,
      0,
      0,
      0,
      ...ascii("mif1heic"),
    ]);
    // With the browser's type, with no type (Chrome), and by the first bytes.
    for (const f of [
      file("image/heic", "IMG_1.HEIC", heic),
      file("", "IMG_2.HEIC", heic),
      file("application/octet-stream", "photo", heic),
      file("image/png", "x.png"),
    ]) {
      await expect(prepare(f, broken)).rejects.toMatchObject({
        code: "cannot_prepare",
      });
    }
    // A browser that can draw HEIC (Safari) sends a new JPEG.
    const ready = await prepare(file("image/heic", "IMG_1.HEIC", heic), draw);
    expect(ready).toMatchObject({ mime: "image/jpeg", name: "IMG_1.jpg" });
  });

  // req: ATT-04
  it("a file over 100 MB is refused before a byte of it is read", async () => {
    const huge = {
      ...file("video/mp4", "big.mp4"),
      size: MAX_FILE_BYTES + 1,
      slice: () => {
        throw new Error("read");
      },
      arrayBuffer: async () => {
        throw new Error("read");
      },
    };
    await expect(prepare(huge, draw)).rejects.toMatchObject({
      code: "too_large",
    });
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
  it("blanks the Android and iPhone place boxes and keeps everything else", () => {
    const bytes = movie();
    const length = bytes.length;
    expect(text(bytes)).toContain("+35.6586");
    expect(stripPlace(bytes)).toBe(true);
    expect(bytes.length).toBe(length);
    expect(text(bytes)).not.toContain("+35.6586");
    expect(text(bytes)).toContain("Apple");
    expect(text(bytes)).toContain("com.apple.quicktime.make");
  });

  // req: ATT-06
  it("refuses a movie with a place it does not know, or boxes it cannot read", () => {
    const xmp = box(
      "uuid",
      new Uint8Array(16),
      "<exif:GPSLatitude>35,39.5N</exif:GPSLatitude>",
    );
    expect(stripPlace(movie({ extra: xmp }))).toBe(false);
    const broken = movie();
    broken[3] = 0xff; // the ftyp box now says it is longer than the file
    expect(stripPlace(broken)).toBe(false);
  });

  // req: ATT-06
  it("prepare sends a phone movie with no place, by its type or its first bytes", async () => {
    for (const [type, name] of [
      ["video/quicktime", "IMG_0001.MOV"],
      ["", "clip"],
    ]) {
      const bytes = movie();
      const f = {
        type,
        name,
        size: bytes.length,
        slice: (a, b) => ({
          arrayBuffer: async () => bytes.slice(a, b).buffer,
        }),
        arrayBuffer: async () => bytes.slice().buffer,
      };
      const ready = await prepare(f);
      expect(text(ready.bytes)).not.toContain("+35.6586");
      expect(ready.bytes.length).toBe(bytes.length);
    }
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
    const server = blobServer();
    const id = await upload(server.api, "conv", sealed.blob);
    const stored = server.blobs.get(id);
    expect(stored.parts.length).toBe(3);
    expect(blobSegments(sealed.size)).toBe(3);

    // Nobody reads before the message names it.
    await expect(download(server.api, id, 3)).rejects.toThrow("404");
    stored.tied = true;

    const blob = await download(server.api, id, blobSegments(sealed.size));
    expect(blob).toEqual(sealed.blob);
    const opened = openFile(sealed.key, sealed.sha256, sealed.size, blob);
    expect(opened).toEqual(file);
    // The key round-trips through the message as base64.
    expect(base64.decode(base64.encode(sealed.key))).toEqual(sealed.key);
  });

  // req: ATT-01
  it("bytes the server changed do not open", async () => {
    const sealed = sealFile(new Uint8Array(5000).fill(9));
    const server = blobServer();
    const id = await upload(server.api, "conv", sealed.blob);
    server.blobs.get(id).tied = true;
    server.blobs.get(id).parts[0][100] ^= 1;
    const blob = await download(server.api, id, 1);
    expect(() =>
      openFile(sealed.key, sealed.sha256, sealed.size, blob),
    ).toThrow();
  });
});
