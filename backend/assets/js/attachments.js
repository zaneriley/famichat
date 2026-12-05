/**
 * Files in messages (ATT-01..06), the page's side. The client core seals
 * and opens the bytes (`sealFile`, `openFile`); this module prepares a file
 * before it is sealed, moves blobs to and from the server, and decides how a
 * received file may be shown.
 *
 * Safe display (ATT-05): a received file is shown as a picture only when
 * the sender called it a picture AND its first bytes are one of four
 * picture formats that browsers draw without running code (JPEG, PNG, GIF,
 * WebP; never SVG or HTML). Every other file is a download link of type
 * `application/octet-stream`, so the browser never opens it in the page.
 * Names and captions go in as text, never as HTML.
 *
 * Prepare (ATT-06, Z's choice): a photo is drawn again at most 2560 pixels
 * on its long side. Drawing again keeps only the pixels, so the place where
 * the photo was taken (and every other metadata field) is gone. A GIF is
 * sent as it is (drawing it again would stop it moving; GIF has no place
 * field).
 */

export const MAX_SIDE = 2560;
export const MAX_PREVIEW_BYTES = 2048;
const PREVIEW_SIDE = 24;
const PREVIEW_MAX_PIXELS = 64 * 64;
const MAX_NAME_BYTES = 255;

const PICTURES = ["image/jpeg", "image/png", "image/gif", "image/webp"];
// A picture larger than this is a download: drawing it could stop the page.
const MAX_PIXELS = 50_000_000;

/** The picture format of `bytes` from its first bytes, or null. */
export function sniff(bytes) {
  const at = (i, ...values) => values.every((v, j) => bytes[i + j] === v);
  if (at(0, 0xff, 0xd8, 0xff)) return "image/jpeg";
  if (at(0, 0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a)) return "image/png";
  if (at(0, 0x47, 0x49, 0x46, 0x38)) return "image/gif";
  if (at(0, 0x52, 0x49, 0x46, 0x46) && at(8, 0x57, 0x45, 0x42, 0x50))
    return "image/webp";
  return null;
}

/**
 * The size in pixels that a picture's header gives, read before the browser
 * draws it, or null when the header cannot be read. The sender's width and
 * height are not trusted: a small file can say it is 60,000 pixels across
 * and stop the page when it is drawn.
 */
export function pictureSize(bytes) {
  const be16 = (i) => (bytes[i] << 8) | bytes[i + 1];
  const be32 = (i) => be16(i) * 65536 + be16(i + 2);
  const le16 = (i) => bytes[i] | (bytes[i + 1] << 8);
  const le24 = (i) => le16(i) + bytes[i + 2] * 65536;
  const type = sniff(bytes);
  if (type === "image/png" && bytes.length >= 24)
    return { width: be32(16), height: be32(20) };
  if (type === "image/gif" && bytes.length >= 10)
    return { width: le16(6), height: le16(8) };
  if (type === "image/webp" && bytes.length >= 30) {
    const chunk = String.fromCharCode(...bytes.subarray(12, 16));
    if (chunk === "VP8X") return { width: le24(24) + 1, height: le24(27) + 1 };
    if (chunk === "VP8L") {
      const b = bytes.subarray(21, 25);
      return {
        width: 1 + (((b[1] & 0x3f) << 8) | b[0]),
        height: 1 + (((b[3] & 0x0f) << 10) | (b[2] << 2) | (b[1] >> 6)),
      };
    }
    if (chunk === "VP8 ")
      return { width: le16(26) & 0x3fff, height: le16(28) & 0x3fff };
    return null;
  }
  if (type === "image/jpeg") {
    // Walk the segments to the first start-of-frame (SOF0 to SOF15, not
    // DHT, JPG or DAC).
    let at = 2;
    while (at + 9 < bytes.length) {
      if (bytes[at] !== 0xff) return null;
      const marker = bytes[at + 1];
      if (marker === 0xff) {
        at += 1;
        continue;
      }
      if (
        marker >= 0xc0 &&
        marker <= 0xcf &&
        ![0xc4, 0xc8, 0xcc].includes(marker)
      )
        return { width: be16(at + 7), height: be16(at + 5) };
      at += 2 + be16(at + 2);
    }
  }
  return null;
}

/**
 * How a received file may be shown: `{ kind: "picture", type }` or
 * `{ kind: "file", type: "application/octet-stream" }`. A picture needs the
 * sender's type and the first bytes to agree, and a header that says at
 * most `maxPixels` pixels.
 */
export function displayOf(mime, bytes, maxPixels = MAX_PIXELS) {
  const found = sniff(bytes);
  const size = pictureSize(bytes);
  if (
    PICTURES.includes(mime) &&
    found === mime &&
    size !== null &&
    size.width > 0 &&
    size.height > 0 &&
    size.width * size.height <= maxPixels
  )
    return { kind: "picture", type: found };
  return { kind: "file", type: "application/octet-stream" };
}

// Controls, direction marks and path signs, as content.rs refuses them.
function unsafe(char) {
  const code = char.codePointAt(0);
  return (
    code <= 0x1f ||
    (code >= 0x7f && code <= 0x9f) ||
    [0x200e, 0x200f, 0x061c].includes(code) ||
    (code >= 0x202a && code <= 0x202e) ||
    (code >= 0x2066 && code <= 0x2069) ||
    char === "/" ||
    char === "\\"
  );
}

/** A file name that the core accepts: no controls, no path, short. */
export function safeName(name) {
  let clean = Array.from(String(name ?? ""), (c) => (unsafe(c) ? "_" : c)).join(
    "",
  );
  if (clean === "." || clean === "..") clean = "";
  const encoder = new TextEncoder();
  while (encoder.encode(clean).length > MAX_NAME_BYTES)
    clean = Array.from(clean).slice(0, -1).join("");
  return clean;
}

/** The media type to send: what the browser says, if the core accepts it. */
export function safeMime(type) {
  return /^[!-~]{1,127}$/.test(type ?? "") && type.split("/").length === 2
    ? type
    : "application/octet-stream";
}

/**
 * The bytes and fields of a file to send. A JPEG, PNG or WebP photo is drawn
 * again (smaller, no metadata) with a small preview; any other file is sent
 * as it is. `draw` is the browser's drawing (stand-ins in tests):
 *   draw.bitmap(file)                       => { width, height, close() }
 *   draw.encode(bitmap, width, height, type, quality) => Promise<Uint8Array>
 */
export async function prepare(file, draw = browserDraw) {
  const mime = safeMime(file.type);
  const original = {
    bytes: new Uint8Array(await file.arrayBuffer()),
    mime,
    name: safeName(file.name),
    width: 0,
    height: 0,
    preview: new Uint8Array(0),
  };
  if (!["image/jpeg", "image/png", "image/webp"].includes(mime))
    return original;

  let bitmap;
  try {
    bitmap = await draw.bitmap(file);
  } catch {
    // The browser cannot read it as a picture: send it as a file.
    return { ...original, mime: "application/octet-stream" };
  }
  try {
    const scale = Math.min(1, MAX_SIDE / Math.max(bitmap.width, bitmap.height));
    const width = Math.max(1, Math.round(bitmap.width * scale));
    const height = Math.max(1, Math.round(bitmap.height * scale));
    const type = mime === "image/png" ? "image/png" : "image/jpeg";
    const bytes = await draw.encode(bitmap, width, height, type, 0.85);
    const small = PREVIEW_SIDE / Math.max(width, height);
    const preview = await draw.encode(
      bitmap,
      Math.max(1, Math.round(width * small)),
      Math.max(1, Math.round(height * small)),
      "image/jpeg",
      0.5,
    );
    return {
      bytes,
      mime: type,
      name: safeName(renamed(file.name, type)),
      width,
      height,
      preview:
        preview.length <= MAX_PREVIEW_BYTES ? preview : new Uint8Array(0),
    };
  } finally {
    bitmap.close?.();
  }
}

function renamed(name, type) {
  const extension = type === "image/png" ? ".png" : ".jpg";
  const base = String(name ?? "photo").replace(/\.[^.]*$/, "");
  return `${base || "photo"}${extension}`;
}

const browserDraw = {
  bitmap: (file) =>
    globalThis.createImageBitmap(file, { imageOrientation: "from-image" }),
  encode: async (bitmap, width, height, type, quality) => {
    const canvas = new OffscreenCanvas(width, height);
    canvas.getContext("2d").drawImage(bitmap, 0, 0, width, height);
    const blob = await canvas.convertToBlob({ type, quality });
    return new Uint8Array(await blob.arrayBuffer());
  },
};

/**
 * Uploads sealed bytes as a blob of a conversation and gives its id. `api`
 * is the device API (`deviceApi`); a segment is sent as raw bytes.
 */
export async function upload(api, conversationId, sealed) {
  const made = await api(
    "POST",
    `/api/v1/conversations/${conversationId}/blobs`,
    { size: sealed.length },
  );
  if (made.status !== 201) throw new Error(`blob: ${made.status}`);
  const { id, segments, segment_bytes: step } = made.body.data;
  for (let n = 0; n < segments; n++) {
    const part = sealed.subarray(
      n * step,
      Math.min((n + 1) * step, sealed.length),
    );
    const put = await api("PUT", `/api/v1/blobs/${id}/segments/${n}`, part);
    if (put.status !== 204) throw new Error(`segment ${n}: ${put.status}`);
  }
  return id;
}

/** Downloads the `count` segments of a blob, as one array of bytes. */
export async function download(api, blobId, count) {
  const parts = [];
  for (let n = 0; n < count; n++) {
    const got = await api(
      "GET",
      `/api/v1/blobs/${blobId}/segments/${n}`,
      null,
      {
        bytes: true,
      },
    );
    if (got.status !== 200) throw new Error(`segment ${n}: ${got.status}`);
    parts.push(got.body);
  }
  const all = new Uint8Array(parts.reduce((sum, p) => sum + p.length, 0));
  let at = 0;
  for (const part of parts) {
    all.set(part, at);
    at += part.length;
  }
  return all;
}

const base64 = {
  encode: (bytes) => {
    let text = "";
    for (const byte of bytes) text += String.fromCharCode(byte);
    return btoa(text);
  },
  decode: (text) => Uint8Array.from(atob(text), (c) => c.charCodeAt(0)),
};

export { base64 };

/**
 * Puts a received file in `slot`: the caption as text, then the picture or
 * a download link. `url(bytes, type)` makes an object URL (stand-in in
 * tests). Only text nodes and attributes are set: never HTML.
 */
export function render(slot, attachment, bytes, url) {
  const doc = slot.ownerDocument;
  slot.replaceChildren();
  const shown = displayOf(attachment.mime, bytes);
  if (shown.kind === "picture") {
    const img = doc.createElement("img");
    img.src = url(bytes, shown.type);
    img.alt = attachment.name || "Photo";
    img.className = "ac-attachment-picture";
    if (attachment.width > 0 && attachment.height > 0) {
      img.width = attachment.width;
      img.height = attachment.height;
    }
    slot.append(img);
  } else {
    const link = doc.createElement("a");
    link.href = url(bytes, shown.type);
    link.download = attachment.name || "file";
    link.rel = "noopener";
    link.className = "ac-attachment-file";
    link.textContent = `${attachment.name || "file"} (${sizeText(attachment.size)})`;
    slot.append(link);
  }
  if (attachment.caption) {
    const caption = doc.createElement("span");
    caption.className = "ac-attachment-caption";
    caption.textContent = attachment.caption;
    slot.append(caption);
  }
}

/** Before the file arrives: the preview (if it is a safe picture) and the caption. */
export function renderWaiting(slot, attachment, url) {
  const doc = slot.ownerDocument;
  slot.replaceChildren();
  const preview = base64.decode(attachment.preview || "");
  // The preview is a tiny JPEG: anything larger than 64 x 64 is not drawn.
  if (
    preview.length > 0 &&
    displayOf("image/jpeg", preview, PREVIEW_MAX_PIXELS).kind === "picture"
  ) {
    const img = doc.createElement("img");
    img.src = url(preview, "image/jpeg");
    img.alt = "";
    img.className = "ac-attachment-preview";
    slot.append(img);
  } else {
    const note = doc.createElement("span");
    note.textContent = `${attachment.name || "file"} (${sizeText(attachment.size)})`;
    slot.append(note);
  }
  if (attachment.caption) {
    const caption = doc.createElement("span");
    caption.className = "ac-attachment-caption";
    caption.textContent = attachment.caption;
    slot.append(caption);
  }
}

function sizeText(size) {
  if (size < 1000) return `${size} B`;
  if (size < 1_000_000) return `${Math.round(size / 1000)} kB`;
  return `${(size / 1_000_000).toFixed(1)} MB`;
}
