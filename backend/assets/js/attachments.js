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
 * Prepare (ATT-06, ATT-07, media spec rules R2 and R3): a JPEG, PNG, WebP,
 * GIF or HEIC is sent as it is, picture byte for byte, with its metadata
 * removed by the client core (`jpegWithoutMetadata`, `pngWithoutMetadata`,
 * `webpWithoutMetadata`, `gifWithoutMetadata`, `heifWithoutMetadata`), and
 * an MP3 keeps its sound and loses its tags (`mp3WithoutMetadata`); a file
 * the core refuses is not sent. Any other picture that the browser draws
 * (BMP, ...) is sent as a PNG of the same pixels (media round M9).
 *
 * Shows at once (ATT-08, rule R4): each picture has a preview (a ThumbHash
 * of about 25 bytes in the message, drawn as a blur) and, when the file is
 * large, a display copy (at most 1600 pixels long, JPEG; the named
 * lossy exception of R3) in a blob of its own. The receiver downloads both
 * when the message arrives: the display copy first.
 */

import { cleanPdf } from "./pdf";
import { pngOf } from "./png";

/** The most bytes of a preview (content.rs MAX_PREVIEW_BYTES). */
export const MAX_PREVIEW_BYTES = 64;
// The picture that a preview is made from: at most 100 x 100 (ThumbHash).
const PREVIEW_SIDE = 100;
/** The long side of a display copy. */
export const DISPLAY_SIDE = 1600;
/** A picture at most this large and at most DISPLAY_SIDE long has no display copy. */
export const DISPLAY_MIN_BYTES = 300_000;
const MAX_NAME_BYTES = 255;

export const PICTURES = ["image/jpeg", "image/png", "image/gif", "image/webp"];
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
  // A file kept as a Blob (a movie, a document) is never a picture here.
  if (!(bytes instanceof Uint8Array))
    return { kind: "file", type: "application/octet-stream" };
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

/** The largest file a person can send that is not a movie (Z's choice). */
export const MAX_FILE_BYTES = 100_000_000;
/**
 * The largest movie (Z, 2026-12-06: 500 MB; the server's limit for a
 * blob). A movie over `MAX_FILE_BYTES` is taken only when no device holds
 * it whole in memory: a worker cleans and seals it from parts of the file
 * (media round M4), and the receiver plays its display copy while the
 * original goes to a file (rounds M5, M6). See `prepareMovie`.
 */
export const MAX_MOVIE_BYTES = 500_000_000;

/**
 * Why a file is not sent: `too_large`, `cannot_prepare`, or `unusual_movie`
 * (a video that is not MP4 or MOV, or whose video no browser plays: Z,
 * 2026-12-06, "reject anything esoteric").
 */
export class PrepareError extends Error {
  constructor(code) {
    super(code);
    this.code = code;
  }
}

// ISO base media files (MP4, MOV, 3GP, HEIC, AVIF) start with an "ftyp"
// box; its brand says which.
const IMAGE_BRANDS = [
  "heic",
  "heix",
  "heim",
  "heis",
  "hevc",
  "hevx",
  "mif1",
  "msf1",
  "avif",
  "avis",
];

function brandOf(head) {
  if (String.fromCharCode(...head.subarray(4, 8)) !== "ftyp") return null;
  return String.fromCharCode(...head.subarray(8, 12));
}

// Video files that are not MP4 or MOV: refused (`unusual_movie`).
const UNUSUAL_MOVIES = [
  "webm",
  "mkv",
  "avi",
  "wmv",
  "flv",
  "mpg",
  "mpeg",
  "ts",
  "m2ts",
  "mts",
  "ogv",
  "vob",
  "rm",
  "rmvb",
  "asf",
];

/** Video codecs that the receivers' browsers play (the original is kept). */
const PLAYED_CODECS = ["avc", "hevc"];

/**
 * What a file to send is: `jpeg`, `png`, `webp`, `gif`, `heif` and `mp3`
 * (metadata removed by the core, picture or sound kept), `picture` (sent as
 * a PNG of the same pixels), `movie` (made again without metadata),
 * `unusual_movie` (refused) or `other`.
 * The first bytes decide first, then the type and the name: a browser may
 * give no type for HEIC.
 */
// `%PDF-`
const PDF_HEAD = [0x25, 0x50, 0x44, 0x46, 0x2d];

export function kindOf(head, mime, name) {
  const found = sniff(head);
  const brand = brandOf(head);
  const extension =
    String(name ?? "")
      .toLowerCase()
      .match(/\.([a-z0-9]+)$/)?.[1] ?? "";
  if (found === "image/gif") return "gif";
  if (found === "image/jpeg") return "jpeg";
  if (found === "image/png") return "png";
  if (found === "image/webp") return "webp";
  if (brand !== null) return IMAGE_BRANDS.includes(brand) ? "heif" : "movie";
  if (mime === "image/gif") return "gif";
  if (mime.startsWith("image/") && mime !== "image/svg+xml") return "picture";
  if (["heic", "heif", "avif", "tif", "tiff", "dng", "bmp"].includes(extension))
    return "picture";
  if (
    ["video/mp4", "video/quicktime", "video/3gpp", "audio/mp4"].includes(mime)
  )
    return "movie";
  if (["mp4", "mov", "m4v", "3gp", "m4a"].includes(extension)) return "movie";
  if (mime.startsWith("video/") || UNUSUAL_MOVIES.includes(extension))
    return "unusual_movie";
  if (["audio/mpeg", "audio/mp3"].includes(mime) || extension === "mp3")
    return "mp3";
  if (PDF_HEAD.every((byte, i) => head[i] === byte)) return "pdf";
  if (mime === "application/pdf" || extension === "pdf") return "pdf";
  return "other";
}

/**
 * The bytes and fields of a file to send:
 *   { bytes, mime, name, width, height, preview, display }
 * where `display` is null or { bytes, mime, width, height }. A file over
 * `MAX_FILE_BYTES` is refused before it is read. A JPEG or HEIC keeps its
 * picture and loses its metadata (`core`); a file that the core refuses is
 * refused (`cannot_prepare`), never sent with its metadata. The same holds
 * for a PNG, a WebP, a GIF and an MP3. Any other picture is drawn as a PNG
 * of the same size, which has its pixels and no metadata; one the browser
 * cannot draw is refused. A movie is made again by the core without its metadata
 * (`movieWithoutMetadata`); one the core refuses is refused
 * (`cannot_prepare`). A movie with a first frame gives
 * `bytes: null` and `later()`, a promise of its bytes (`prepareMovie`), and
 * `copy(each)` when it gets a display copy (`movieCopy`). Any other file
 * is sent as it is.
 *
 * A JPEG is also packed (`pack`, see packing.js): `packed` is a promise of
 * the smaller blob that unpacks to `bytes`, or null when it is sent as it is
 * (always null when not a JPEG). The display copy is sent as it is: packing
 * it cost more time than its smaller upload saved (photo loop round 6b).
 *
 * `core` is the client core (`jpegWithoutMetadata`, `heifWithoutMetadata`,
 * `previewOf`). `draw` is the browser's drawing (stand-ins in tests):
 *   draw.bitmap(blob)                         => { width, height, close() }
 *   draw.encode(bitmap, width, height, type, quality) => { bytes, type }
 *   draw.rgba(bitmap, width, height)          => Uint8Array (RGBA)
 *   draw.seeThrough(bitmap)                   => true when a pixel is not opaque
 *   draw.unmultiplied(file)     => { width, height, rgba } with alpha apart
 */
export async function prepare(
  file,
  core,
  draw = browserDraw,
  pack = noPack,
  pdf = cleanPdf,
) {
  if (file.size > MAX_MOVIE_BYTES) throw new PrepareError("too_large");
  const head = new Uint8Array(await file.slice(0, 64).arrayBuffer());
  const mime = safeMime(file.type);
  const kind = kindOf(head, mime, file.name);
  if (file.size > MAX_FILE_BYTES && kind !== "movie")
    throw new PrepareError("too_large");
  if (kind === "unusual_movie") throw new PrepareError("unusual_movie");
  if (kind === "movie") return prepareMovie(file, mime, core, draw);
  if (kind === "pdf") return preparePdf(file, pdf);
  // A picture with no rule of its own goes on as a PNG of its pixels.
  const drawn = kind === "picture";
  const as = drawn ? "png" : kind;
  const bytes = drawn
    ? await asPng(file, draw)
    : new Uint8Array(await file.arrayBuffer());
  const name = safeName(drawn ? renamed(file.name) : file.name);
  if (as in WITHOUT_METADATA) {
    let clean;
    try {
      clean = WITHOUT_METADATA[as](core, bytes);
    } catch {
      throw new PrepareError("cannot_prepare");
    }
    const type = TYPES[as] ?? heifType(head);
    // An animation and a sound get no preview and no display copy (a
    // display copy is one still picture).
    if (as === "gif" || as === "mp3" || (as === "webp" && movingWebp(clean)))
      return asItIs(clean, type, name);
    // Packing runs in a worker while the page draws the preview and the
    // display copy. It is not waited for here, so that the display copy can
    // go first.
    const packed = as === "jpeg" ? pack(clean) : Promise.resolve(null);
    const shown = await describe(clean, type, core, draw);
    return { bytes: clean, packed, mime: type, name, ...shown };
  }
  return asItIs(bytes, mime, name);
}

// Media round M13 (Z's decision of 2026-12-11): a PDF is written again
// by the PDF module in its own worker (`pdf.js`), without its metadata and
// old versions. A PDF with a password or a digital signature cannot be
// written again (the first cannot be read, any change breaks the second):
// it goes as it is. A PDF that the module does not read is not sent.
async function preparePdf(file, pdf) {
  const picked = new Uint8Array(await file.arrayBuffer());
  const { what, bytes } = await pdf(picked);
  if (what === "refused") throw new PrepareError("cannot_prepare");
  return asItIs(
    what === "clean" ? bytes : picked,
    "application/pdf",
    safeName(file.name),
  );
}

function asItIs(bytes, mime, name) {
  return {
    bytes,
    mime,
    name,
    width: 0,
    height: 0,
    preview: new Uint8Array(0),
    display: null,
  };
}

// The type that goes in the message for each kind the core cleans (a HEIF
// file: `heifType`).
const TYPES = {
  jpeg: "image/jpeg",
  png: "image/png",
  webp: "image/webp",
  gif: "image/gif",
  mp3: "audio/mpeg",
};

/** True for a WebP whose header says it is an animation. */
function movingWebp(bytes) {
  const isExtended = String.fromCharCode(...bytes.subarray(12, 16)) === "VP8X";
  return isExtended && (bytes[20] & 0x02) !== 0;
}

const noPack = async () => null;

// Video loop V1: the first frame of a movie goes in the message (the inline
// copy and the blur), so the receiver sees it before the movie. The frame
// is read from the picked file (it holds no metadata). With a frame, the
// movie's bytes are read and cleaned only when `later()` is called: after
// the message has gone (video loop V2: cleaning 46 MB first cost the
// receiver's frame 100 ms). Without one, `bytes` is ready at once.
//
// Video loop V5 (Z decision 2026-12-06, "720p copy first"): the movie
// worker looks at the movie while the page takes its frame. A movie whose
// video is in no codec a receiver plays, and that this browser cannot
// make a copy of, is refused (`unusual_movie`). A movie that is not
// already low bit rate H.264 gets a display copy (`copy`): H.264, 720
// pixels on the short side, made after the message has gone, and without
// metadata (the core again). The receiver plays the copy; the original
// follows for saving.
async function prepareMovie(file, mime, core, draw) {
  const read = async () =>
    movieWithoutMetadata(new Uint8Array(await file.arrayBuffer()), core);
  // The copy starts as soon as the look says it is needed, while the page
  // still takes the first frame (video loop V11): its first piece is then
  // ready sooner after the message.
  let early = null;
  const looking = draw.movieLook
    ? draw.movieLook(file).then(
        (look) => {
          if (look?.needed && look.decodable && draw.movieCopy)
            early = movieCopy(file, look, core, draw);
          return look;
        },
        () => "unreadable",
      )
    : null;
  const [frame, look] = await Promise.all([
    draw.movieFrame ? draw.movieFrame(file).catch(() => null) : null,
    looking,
  ]);
  if (
    look === "unreadable" ||
    (look?.video && !look.decodable && !PLAYED_CODECS.includes(look.codec))
  ) {
    frame?.bitmap.close?.();
    throw new PrepareError("unusual_movie");
  }
  // The copy is made only with a frame: the message goes first with the
  // frame, and the copy's pieces follow it.
  const copy = frame ? early : null;
  const name = safeName(file.name);
  // A movie over the limit of other files goes only the way that holds it
  // whole nowhere: sealed from parts by the worker, and played from a
  // display copy on the receiver.
  const large = file.size > MAX_FILE_BYTES;
  if (large && !(copy && draw.sealMovie)) {
    frame?.bitmap.close?.();
    throw new PrepareError("too_large");
  }
  if (!frame) {
    return {
      bytes: await read(),
      mime,
      name,
      width: 0,
      height: 0,
      preview: new Uint8Array(0),
      display: null,
    };
  }
  try {
    return {
      bytes: null,
      // The whole-file way (when the worker cannot seal it) is not for a
      // large movie.
      later: large ? () => Promise.reject(new PrepareError("too_large")) : read,
      sealed: draw.sealMovie ? () => draw.sealMovie(file) : null,
      copy,
      mime,
      name,
      width: frame.width,
      height: frame.height,
      duration_ms: frame.duration_ms,
      preview: previewOf(frame.bitmap, core, draw),
      inline: await inlineCopy(frame.bitmap, draw),
      display: null,
    };
  } finally {
    frame.bitmap.close?.();
  }
}

// The display copy of a movie, made while it is sent (video loop V7):
// `copy(each)` runs the movie worker and gives each part of the copy, as
// soon as the encoder wrote it and the core removed its metadata
// (`MoviePieces`), to `each(bytes)`: whole MP4 parts, in file order. Its
// promise gives true at the end, or false when the browser or the core
// could not finish the copy (no more parts come).
function movieCopy(file, look, core, draw) {
  // The parts made before `copy(each)` is called wait here.
  const waiting = [];
  let give = (clean) => waiting.push(clean);
  const pieces = new core.MoviePieces(look.duration_ms ?? 0);
  let refused = null;
  const made = draw
    .movieCopy(file, (chunk) => {
      if (refused) return;
      try {
        const clean = pieces.piece(chunk);
        if (clean.length > 0) give(clean);
      } catch (error) {
        refused = error;
      }
    })
    .then(() => {
      if (refused) throw refused;
      return true;
    })
    .catch((error) => {
      console.warn("[attachments] the display copy stopped:", error);
      return false;
    })
    .finally(() => pieces.free?.());
  return async (each) => {
    for (const clean of waiting.splice(0)) each(clean);
    give = each;
    return made;
  };
}

/**
 * The size of the picture of an MP4 whose tracks are in `bytes`: the width
 * and height of its H.264 sample entry (`avc1`: 24 bytes after its type, 2
 * bytes each), or zeros.
 */
export function moviePicture(bytes) {
  for (let at = 0; at + 32 <= bytes.length; at++) {
    if (
      bytes[at] === 0x61 &&
      bytes[at + 1] === 0x76 &&
      bytes[at + 2] === 0x63 &&
      bytes[at + 3] === 0x31
    )
      return {
        width: (bytes[at + 28] << 8) | bytes[at + 29],
        height: (bytes[at + 30] << 8) | bytes[at + 31],
      };
  }
  return { width: 0, height: 0 };
}

// Video loop V2: the core makes the movie again with only its video and
// sound, its index first (so it can play from its first bytes) and no
// metadata. A movie the core refuses (a fragmented one, or samples in
// another file) is refused: no movie goes out as it was picked, because
// only the core's result is known to be without the place, the make, the
// model, the serial number and the encoder's text (media spec R2).
function movieWithoutMetadata(bytes, core) {
  try {
    return core.movieWithoutMetadata(bytes);
  } catch {
    throw new PrepareError("cannot_prepare");
  }
}

// The core's metadata removal per kind: each keeps the picture or the
// sound byte for byte (a PNG keeps its pixels: photo loop round 4; WebP,
// GIF and MP3: media rounds M7, M8 and M10).
const WITHOUT_METADATA = {
  jpeg: (core, bytes) => core.jpegWithoutMetadata(bytes),
  png: (core, bytes) => core.pngWithoutMetadata(bytes),
  webp: (core, bytes) => core.webpWithoutMetadata(bytes),
  gif: (core, bytes) => core.gifWithoutMetadata(bytes),
  mp3: (core, bytes) => core.mp3WithoutMetadata(bytes),
  heif: (core, bytes) => core.heifWithoutMetadata(bytes),
};

function heifType(head) {
  return ["avif", "avis"].includes(brandOf(head)) ? "image/avif" : "image/heic";
}

/**
 * The size, preview and display copy of a picture whose bytes are sent as
 * they are. A browser that cannot draw it (HEIC outside Safari) gives no
 * preview and no display copy: the file is still sent, without metadata.
 */
// `display` is the display copy, null, or (when an inline copy goes first)
// a promise of one of those.
async function describe(bytes, type, core, draw) {
  // A JPEG is decoded at a smaller scale inside the decoder (photo loop
  // round 10): the full photo is never decoded on the page.
  if (type === "image/jpeg" && draw.smallJpeg) {
    const small = await draw
      .smallJpeg(bytes, INLINE_SIDES[0])
      .catch(() => null);
    if (small) {
      try {
        return await describeSmall(bytes, core, draw, small);
      } finally {
        small.bitmap.close?.();
      }
    }
  }
  let bitmap;
  try {
    bitmap = await draw.bitmap(new Blob([bytes], { type }));
  } catch {
    return {
      width: 0,
      height: 0,
      preview: new Uint8Array(0),
      inline: new Uint8Array(0),
      display: null,
    };
  }
  let closeNow = true;
  try {
    const { width, height } = bitmap;
    const preview = previewOf(bitmap, core, draw);
    const long = Math.max(width, height);
    const drawable = PICTURES.includes(type);
    if (!(long > DISPLAY_SIDE || bytes.length > DISPLAY_MIN_BYTES || !drawable))
      return {
        width,
        height,
        preview,
        inline: new Uint8Array(0),
        display: null,
      };
    const scale = Math.min(1, DISPLAY_SIDE / long);
    const w = Math.max(1, Math.round(width * scale));
    const h = Math.max(1, Math.round(height * scale));
    // A copy that is not smaller is no help, unless the receiver cannot
    // draw the file itself.
    const makeDisplay = async () => {
      const copy = await displayCopy(bitmap, w, h, draw);
      return copy.bytes.length < bytes.length || !drawable
        ? { ...copy, width: w, height: h }
        : null;
    };
    const inline = await inlineCopy(bitmap, draw);
    if (inline.length === 0)
      return { width, height, preview, inline, display: await makeDisplay() };
    // The display copy is drawn in a worker while the message goes
    // (photo loop round 9): `display` is then a promise.
    closeNow = false;
    const display = makeDisplay().finally(() => bitmap.close?.());
    return { width, height, preview, inline, display };
  } finally {
    if (closeNow) bitmap.close?.();
  }
}

// `small`: a bitmap at least `INLINE_SIDES[0]` long (or the whole photo),
// and the photo's own width and height. The display copy is decoded and
// drawn in a worker (`draw.jpegCopyApart`).
async function describeSmall(bytes, core, draw, { bitmap, width, height }) {
  const preview = previewOf(bitmap, core, draw);
  const long = Math.max(width, height);
  if (long <= DISPLAY_SIDE && bytes.length <= DISPLAY_MIN_BYTES)
    return { width, height, preview, inline: new Uint8Array(0), display: null };
  const scale = Math.min(1, DISPLAY_SIDE / long);
  const w = Math.max(1, Math.round(width * scale));
  const h = Math.max(1, Math.round(height * scale));
  const display = draw
    .jpegCopyApart(bytes, w, h, DISPLAY_QUALITY)
    .then((copy) =>
      copy.bytes.length < bytes.length
        ? { bytes: copy.bytes, mime: "image/jpeg", width: w, height: h }
        : null,
    );
  const inline = await inlineCopy(bitmap, draw);
  return {
    width,
    height,
    preview,
    inline,
    display: inline.length > 0 ? display : await display,
  };
}

/**
 * The width and height in the frame header of a JPEG (before its
 * orientation turns it), or null.
 */
export function jpegSize(bytes) {
  let at = 2;
  while (at + 9 < bytes.length) {
    if (bytes[at] !== 0xff) return null;
    const marker = bytes[at + 1];
    if (marker === 0xff) {
      at += 1;
      continue;
    }
    const isFrame =
      marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker);
    if (isFrame)
      return {
        height: (bytes[at + 5] << 8) | bytes[at + 6],
        width: (bytes[at + 7] << 8) | bytes[at + 8],
      };
    at += 2 + ((bytes[at + 2] << 8) | bytes[at + 3]);
  }
  return null;
}

/**
 * The size to ask a JPEG decoder for, so that it decodes at the smallest
 * scale of n/8 that keeps the long side at least `side`.
 */
export function jpegScale(size, side) {
  const long = Math.max(size.width, size.height);
  const eighths = Math.min(8, Math.ceil((side * 8) / long));
  return {
    desiredWidth: Math.ceil((size.width * eighths) / 8),
    desiredHeight: Math.ceil((size.height * eighths) / 8),
  };
}

// JPEG of quality 0.65: as close to the photo, seen at chat size, as WebP
// of quality 0.8, 13% smaller, 6 times faster to make, the same in every
// browser, and it packs (photo loop round 3, verification/media/loop.md).
export const DISPLAY_QUALITY = 0.65;

async function displayCopy(bitmap, width, height, draw) {
  // In a worker when the browser has one (the page then keeps working).
  const encode = draw.encodeApart ?? draw.encode;
  const jpeg = await encode(
    bitmap,
    width,
    height,
    "image/jpeg",
    DISPLAY_QUALITY,
  );
  return { bytes: jpeg.bytes, mime: "image/jpeg" };
}

// The inline copy goes inside the message, so it shows before any blob
// arrives (photo loop round 8): 800 pixels long at JPEG quality 0.5 is about
// 50 kB (SSIM 0.85 at chat size); the display copy sharpens it after.
export const INLINE_SIDES = [800, 640, 480];
export const INLINE_QUALITY = 0.5;
/** The core's MAX_INLINE_BYTES: a message is at most 64 KiB. */
export const MAX_INLINE_BYTES = 60_000;

async function inlineCopy(bitmap, draw) {
  const long = Math.max(bitmap.width, bitmap.height);
  for (const side of INLINE_SIDES) {
    const scale = Math.min(1, side / long);
    const w = Math.max(1, Math.round(bitmap.width * scale));
    const h = Math.max(1, Math.round(bitmap.height * scale));
    const jpeg = await draw.encode(bitmap, w, h, "image/jpeg", INLINE_QUALITY);
    const bytes = jpeg.bytes;
    // The core takes only a JPEG (it starts FF D8 FF) of at most this size.
    const isJpeg = bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff;
    if (isJpeg && bytes.length <= MAX_INLINE_BYTES) return bytes;
  }
  return new Uint8Array(0);
}

function previewOf(bitmap, core, draw) {
  const scale = Math.min(
    1,
    PREVIEW_SIDE / Math.max(bitmap.width, bitmap.height),
  );
  const w = Math.max(1, Math.round(bitmap.width * scale));
  const h = Math.max(1, Math.round(bitmap.height * scale));
  try {
    return core.previewOf(w, h, draw.rgba(bitmap, w, h));
  } catch {
    return new Uint8Array(0);
  }
}

// A picture with no rule of its own (BMP, ICO, ...), as a PNG of the same
// size (media round M9): the pixels that the browser draws, and no
// metadata. It was a JPEG of quality 0.85 at most 2560 pixels long before.
//
// A picture with see-through pixels does not go through the canvas: the
// canvas keeps each colour times its alpha, and a PNG made from it does
// not give the colours back (peer review 2026-12-11, R1: 3,041 of 4,096
// pixels of a BMP; the same for an ICO). Its pixels are read with alpha
// apart (`draw.unmultiplied`) and written by `pngOf`. A browser that cannot read
// them so does not send the picture: never a changed picture, and never
// the picked file as it is (words can be after the pixels of a BMP).
async function asPng(file, draw) {
  let bitmap;
  try {
    bitmap = await draw.bitmap(file);
  } catch {
    // The browser cannot draw it, so it cannot take the place out.
    throw new PrepareError("cannot_prepare");
  }
  try {
    const { width, height } = bitmap;
    if (draw.seeThrough(bitmap))
      return await pngOf(await draw.unmultiplied(file));
    const png = await draw.encode(bitmap, width, height, "image/png");
    if (png.type !== "image/png") throw new Error("not a PNG");
    return png.bytes;
  } catch {
    throw new PrepareError("cannot_prepare");
  } finally {
    bitmap.close?.();
  }
}

function renamed(name) {
  const base = String(name ?? "photo").replace(/\.[^.]*$/, "");
  return `${base || "photo"}.png`;
}

// One worker makes movie copies (video loop V5); it starts on first use.
let movieWorker = null;
let movieId = 0;
const movieWaiting = new Map();

function askMovieWorker(op, file, each = noop) {
  // No workers (a test page): no look and no copy.
  if (typeof Worker === "undefined") return Promise.resolve(null);
  if (!movieWorker) {
    movieWorker = new Worker("/js/movie_worker.js");
    movieWorker.onmessage = ({ data }) => {
      movieWaiting.get(data.id)?.(data);
    };
  }
  const id = ++movieId;
  return new Promise((done, failed) => {
    movieWaiting.set(id, (answer) => {
      // A copy comes as chunks, then its end.
      if (answer.chunk) return each(answer.chunk);
      movieWaiting.delete(id);
      if (answer.error) failed(new Error(answer.error));
      else done(answer[op]);
    });
    movieWorker.postMessage({ id, op, file });
  });
}

// One worker prepares the originals of movies (video loop V8); it starts
// on first use. It gives null when there is no worker or it could not
// prepare the movie (the page then does it), or the sealed movie:
// `{ key, sha256, size, blob, kept, drop }`. `blob` is `{ length, next() }`:
// `next()` gives each sealed segment in order (see `upload`); the movie is
// never held whole (media round M4). `kept` is a promise of a Blob of the
// movie without metadata, there when the last segment was taken (null
// when the worker failed).
let sealWorker = null;
let sealId = 0;
const sealWaiting = new Map();

function askSealWorker(file) {
  if (typeof Worker === "undefined") return Promise.resolve(null);
  if (!sealWorker) {
    sealWorker = new Worker("/js/seal_worker.js");
    sealWorker.onmessage = ({ data }) => {
      const done = sealWaiting.get(data.id);
      sealWaiting.delete(data.id);
      done?.(data);
    };
    sealWorker.onerror = () => {
      for (const done of sealWaiting.values()) done({ error: "worker" });
      sealWaiting.clear();
    };
  }
  const id = ++sealId;
  const ask = (message) =>
    new Promise((done) => {
      sealWaiting.set(id, done);
      sealWorker.postMessage({ id, ...message });
    });
  return ask({ file }).then(({ made }) => {
    if (!made) return null;
    let keep;
    const kept = new Promise((done) => {
      keep = done;
    });
    const next = async () => {
      const answer = await ask({ next: true });
      if (answer.error) {
        keep(null);
        throw new Error(`seal: ${answer.error}`);
      }
      if (answer.segment === null) keep(answer.kept);
      return answer.segment;
    };
    // After a failed upload: the worker lets go of the movie.
    const drop = () => {
      keep(null);
      sealWorker.postMessage({ id, drop: true });
    };
    const { key, sha256, size, length } = made;
    return { key, sha256, size, blob: { length, next }, kept, drop };
  });
}

// One worker draws display copies (`encodeApart`); it starts on first use.
let drawWorker = null;
let drawId = 0;
const drawWaiting = new Map();

function askDrawWorker(job, moved) {
  if (!drawWorker) {
    drawWorker = new Worker("/js/draw_worker.js");
    drawWorker.onmessage = ({ data }) => {
      drawWaiting.get(data.id)?.(data);
      drawWaiting.delete(data.id);
    };
  }
  const id = ++drawId;
  return new Promise((done, failed) => {
    drawWaiting.set(id, (answer) =>
      answer.failed
        ? failed(new Error("draw"))
        : done({ bytes: answer.bytes, type: answer.type }),
    );
    drawWorker.postMessage({ id, ...job }, moved);
  });
}

function encodeApart(bitmap, width, height, type, quality) {
  // The bitmap moves to the worker: the page has no more use for it.
  return askDrawWorker({ bitmap, width, height, type, quality }, [bitmap]);
}

// A JPEG decoded at a smaller scale (`ImageDecoder`, which also turns it as
// its orientation says), as a bitmap, with the photo's own size; or null
// when the browser has no `ImageDecoder` or the header has no size.
async function smallJpeg(bytes, side) {
  if (!globalThis.ImageDecoder) return null;
  const size = jpegSize(bytes);
  if (!size) return null;
  const decoder = new ImageDecoder({
    data: bytes,
    type: "image/jpeg",
    ...jpegScale(size, side),
  });
  try {
    const { image } = await decoder.decode();
    try {
      const bitmap = await createImageBitmap(image);
      const turned = image.rotation % 180 !== 0;
      return {
        bitmap,
        width: turned ? size.height : size.width,
        height: turned ? size.width : size.height,
      };
    } finally {
      image.close();
    }
  } finally {
    decoder.close();
  }
}

// The display copy of a JPEG, decoded at a smaller scale and drawn in the
// worker. `width` and `height` are the copy's, turned.
function jpegCopyApart(bytes, width, height, quality) {
  const size = jpegSize(bytes);
  const desired = size ? jpegScale(size, Math.max(width, height)) : {};
  return askDrawWorker({
    bytes,
    ...desired,
    width,
    height,
    type: "image/jpeg",
    quality,
  });
}

// The first frame of a movie, from a <video> element: { bitmap, width,
// height, duration_ms }. A movie the browser cannot decode (HEVC in some
// browsers) gives an error, and the movie goes without a frame.
async function movieFrame(file, wait = 3000) {
  const url = URL.createObjectURL(file);
  const video = document.createElement("video");
  video.muted = true;
  video.preload = "auto";
  try {
    await new Promise((ok, fail) => {
      video.onloadeddata = ok;
      video.onerror = () => fail(new Error("movie: cannot decode"));
      setTimeout(() => fail(new Error("movie: no frame in time")), wait);
      video.src = url;
    });
    const bitmap = await globalThis.createImageBitmap(video);
    return {
      bitmap,
      width: video.videoWidth,
      height: video.videoHeight,
      duration_ms: Number.isFinite(video.duration)
        ? Math.round(video.duration * 1000)
        : 0,
    };
  } finally {
    video.removeAttribute("src");
    video.load();
    URL.revokeObjectURL(url);
  }
}

const browserDraw = {
  movieFrame,
  movieLook: (file) => askMovieWorker("look", file),
  movieCopy: (file, each) => askMovieWorker("copy", file, each),
  sealMovie: (file) => askSealWorker(file),
  encodeApart,
  smallJpeg,
  jpegCopyApart,
  bitmap: (file) =>
    globalThis.createImageBitmap(file, { imageOrientation: "from-image" }),
  encode: async (bitmap, width, height, type, quality) => {
    const canvas = new OffscreenCanvas(width, height);
    canvas.getContext("2d").drawImage(bitmap, 0, 0, width, height);
    const blob = await canvas.convertToBlob({ type, quality });
    return { bytes: new Uint8Array(await blob.arrayBuffer()), type: blob.type };
  },
  rgba: (bitmap, width, height) => {
    const canvas = new OffscreenCanvas(width, height);
    const context = canvas.getContext("2d");
    context.drawImage(bitmap, 0, 0, width, height);
    return new Uint8Array(
      context.getImageData(0, 0, width, height).data.buffer,
    );
  },
  // True when a pixel of the picture is not opaque. Read in bands, so
  // that a large picture is not held a second time.
  seeThrough: (bitmap) => {
    const band = Math.max(1, Math.min(bitmap.height, 256));
    const canvas = new OffscreenCanvas(bitmap.width, band);
    const context = canvas.getContext("2d", { willReadFrequently: true });
    for (let top = 0; top < bitmap.height; top += band) {
      const rows = Math.min(band, bitmap.height - top);
      context.clearRect(0, 0, bitmap.width, band);
      context.drawImage(
        bitmap,
        0,
        top,
        bitmap.width,
        rows,
        0,
        0,
        bitmap.width,
        rows,
      );
      const { data } = context.getImageData(0, 0, bitmap.width, rows);
      for (let i = 3; i < data.length; i += 4) if (data[i] !== 255) return true;
    }
    return false;
  },
  // The picture's pixels with alpha apart ({ width, height, rgba }): a
  // WebGL texture takes them as they are, where the 2D canvas multiplies.
  unmultiplied: async (file) => {
    const bitmap = await globalThis.createImageBitmap(file, {
      imageOrientation: "from-image",
      premultiplyAlpha: "none",
      colorSpaceConversion: "none",
    });
    try {
      const { width, height } = bitmap;
      const gl = new OffscreenCanvas(1, 1).getContext("webgl2");
      if (!gl || Math.max(width, height) > gl.getParameter(gl.MAX_TEXTURE_SIZE))
        throw new Error("unmultiplied: cannot read");
      gl.pixelStorei(gl.UNPACK_PREMULTIPLY_ALPHA_WEBGL, false);
      gl.pixelStorei(gl.UNPACK_COLORSPACE_CONVERSION_WEBGL, gl.NONE);
      const texture = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, texture);
      gl.texImage2D(
        gl.TEXTURE_2D,
        0,
        gl.RGBA,
        gl.RGBA,
        gl.UNSIGNED_BYTE,
        bitmap,
      );
      gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer());
      gl.framebufferTexture2D(
        gl.FRAMEBUFFER,
        gl.COLOR_ATTACHMENT0,
        gl.TEXTURE_2D,
        texture,
        0,
      );
      const rgba = new Uint8Array(width * height * 4);
      gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, rgba);
      if (gl.getError() !== gl.NO_ERROR)
        throw new Error("unmultiplied: cannot read");
      gl.getExtension("WEBGL_lose_context")?.loseContext();
      return { width, height, rgba };
    } finally {
      bitmap.close();
    }
  },
};

/**
 * Uploads sealed bytes as a blob of a conversation and gives its id. `api`
 * is the device API (`deviceApi`); a segment is sent as raw bytes. `sealed`
 * is the bytes, or `{ length, next() }` for a blob that is not held whole:
 * `next()` gives a promise of each segment in order.
 * `made(id)` runs once the blob exists, before the first segment: the page
 * names the blob in a message then, so the receiver downloads each segment
 * while the rest uploads (video loop V3).
 */
export async function upload(
  api,
  conversationId,
  sealed,
  made = noop,
  turn = noop,
) {
  const created = await api(
    "POST",
    `/api/v1/conversations/${conversationId}/blobs`,
    { size: sealed.length },
  );
  if (created.status === 413 && created.body?.error?.code === "family_limit")
    throw new PrepareError("family_limit");
  if (created.status !== 201) throw new Error(`blob: ${created.status}`);
  const { id, segments, segment_bytes: step } = created.body.data;
  await made(id);
  for (let n = 0; n < segments; n++) {
    // `turn` lets another upload go first (the pieces of a movie's copy
    // before its original, video loop V8).
    await turn();
    const part = sealed.next
      ? await sealed.next()
      : sealed.subarray(n * step, Math.min((n + 1) * step, sealed.length));
    if (!part || part.length !== Math.min(step, sealed.length - n * step))
      throw new Error(`segment ${n}: not the bytes of the blob`);
    const put = await api("PUT", `/api/v1/blobs/${id}/segments/${n}`, part);
    if (put.status !== 204) throw new Error(`segment ${n}: ${put.status}`);
  }
  // A blob given by segments ends here (its maker then lets go of it).
  if (sealed.next && (await sealed.next()) !== null)
    throw new Error("blob: more segments than its size");
  return id;
}

const noop = async () => {};

// A segment that the sender has not uploaded yet: the server waits for it
// (15 s), then answers 404, and the page asks again, this many times.
const SEGMENT_TRIES = 8;

/**
 * Downloads the `count` segments of a blob, as one array of bytes, or,
 * with `each`, gives each segment to `each(bytes, n)` as it comes and keeps
 * none. A segment still to come is asked for again (`SEGMENT_TRIES`).
 */
export async function download(api, blobId, count, each = null) {
  const parts = [];
  for (let n = 0; n < count; n++) {
    let got;
    for (let tries = 0; tries < SEGMENT_TRIES; tries++) {
      got = await api("GET", `/api/v1/blobs/${blobId}/segments/${n}`, null, {
        bytes: true,
      });
      if (got.status !== 404) break;
    }
    if (got.status !== 200) throw new Error(`segment ${n}: ${got.status}`);
    if (each) await each(got.body, n);
    else parts.push(got.body);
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
 * Puts a received file in `slot`: the picture (the display copy when there
 * is one) or a download link, then the caption. `shown` is the bytes of the
 * display copy, or of the file when there is no display copy. `original`
 * is the bytes of the file once it is here: with a display copy, the
 * picture becomes a link that saves the full file. `url(bytes, type)` makes
 * an object URL (stand-in in tests). Only text nodes and attributes are
 * set: never HTML.
 */
export function render(slot, attachment, shown, url, original = null) {
  const doc = slot.ownerDocument;
  frameShape(slot, attachment);
  const display = attachment.display ?? null;
  const picture = displayOf(display?.mime ?? attachment.mime, shown);
  // A higher quality copy or its download replaces only this photo's
  // control. The gallery may be holding pointer capture in the same slot.
  const previous =
    picture.kind === "picture" && !isMovie(attachment.mime)
      ? slot.querySelector("img[data-attachment-picture]:not([data-movie])")
      : null;
  if (!previous) slot.replaceChildren();
  if (picture.kind === "picture") {
    const img = doc.createElement("img");
    if (isMovie(attachment.mime)) img.dataset.movie = "";
    img.src = url(shown, picture.type);
    img.alt = attachment.name || "Photo";
    img.className = "ac-attachment-picture";
    img.dataset.attachmentPicture = "";
    const width = display?.width ?? attachment.width;
    const height = display?.height ?? attachment.height;
    if (width > 0 && height > 0) {
      img.width = width;
      img.height = height;
    }
    const control =
      !display || original
        ? fileLink(doc, attachment, original ?? shown, url, img)
        : img;
    if (previous) {
      const old =
        previous.parentElement === slot ? previous : previous.parentElement;
      old.replaceWith(control);
      updateCaption(slot, attachment.caption);
      return;
    }
    slot.append(control);
  } else {
    // A movie's first frame (its inline copy) stays as the face of the link.
    const frame = attachment.inline ? base64.decode(attachment.inline) : null;
    let still = null;
    if (
      frame?.length > 0 &&
      displayOf("image/jpeg", frame).kind === "picture"
    ) {
      still = doc.createElement("img");
      still.src = url(frame, "image/jpeg");
      still.alt = attachment.name || "Movie";
      still.className = "ac-attachment-picture";
      still.dataset.attachmentPicture = "";
      still.dataset.copy = "inline";
      if (isMovie(attachment.mime)) still.dataset.movie = "";
      if (attachment.width > 0 && attachment.height > 0) {
        still.width = attachment.width;
        still.height = attachment.height;
      }
    }
    slot.append(fileLink(doc, attachment, original ?? shown, url, still));
    // The player that takes the still's place has the line of its save
    // link under it: the still keeps that line too, so nothing moves.
    if (still && !original && isMovie(attachment.mime))
      slot.append(waitingLine(doc, attachment));
  }
  appendCaption(doc, slot, attachment);
}

/** True for a movie this page may try to play (MP4, MOV, 3GP, M4V). */
export function isMovie(mime) {
  return ["video/mp4", "video/quicktime", "video/3gpp", "video/x-m4v"].includes(
    mime,
  );
}

/**
 * Puts a movie that plays while it downloads in `slot` (video loop V4):
 * a <video> on `src` (the play worker's `/play/<blob>`), with the first
 * frame of the message as its poster, then the caption. Gives the video.
 */
export function renderMovie(slot, attachment, src, url, { managed } = {}) {
  const doc = slot.ownerDocument;
  frameShape(slot, attachment);
  slot.replaceChildren();
  const video = doc.createElement("video");
  video.className = "ac-attachment-movie";
  video.controls = true;
  video.playsInline = true;
  video.preload = "auto";
  const frame = attachment.inline ? base64.decode(attachment.inline) : null;
  if (frame?.length > 0 && displayOf("image/jpeg", frame).kind === "picture")
    video.poster = url(frame, "image/jpeg");
  if (attachment.width > 0 && attachment.height > 0) {
    video.width = attachment.width;
    video.height = attachment.height;
  }
  // ManagedMediaSource (iPhone) plays only without AirPlay.
  if (managed) video.disableRemotePlayback = true;
  video.src = src;
  // The line of the save link holds its place while the file comes, so
  // the page does not move when the link arrives.
  slot.append(video, waitingLine(doc, attachment));
  appendCaption(doc, slot, attachment);
  return video;
}

/** Adds the link that saves the whole file, once it is here and checked. */
export function appendSaveLink(slot, attachment, bytes, url) {
  const link = fileLink(slot.ownerDocument, attachment, bytes, url, null);
  const waiting = slot.querySelector(".ac-attachment-file[data-waiting]");
  if (waiting) waiting.replaceWith(link);
  else slot.insertBefore(link, slot.querySelector("[data-attachment-caption]"));
}

// A link that saves the file, as `application/octet-stream`: the browser
// never opens it in the page.
function fileLink(doc, attachment, bytes, url, inside) {
  const link = doc.createElement("a");
  link.href = url(bytes, "application/octet-stream");
  link.download = attachment.name || "file";
  link.dir = "auto";
  link.rel = "noopener";
  link.className = "ac-attachment-file";
  if (inside) link.append(inside);
  else link.textContent = fileText(attachment);
  return link;
}

// Keep the slot stable as a preview, display copy and movie arrive.
// A sender can choose the image dimensions, but never an arbitrary CSS size.
function frameShape(slot, attachment) {
  const { width, height } = attachment;
  if (!(width > 0 && height > 0)) return;
  const ratio = width / height;
  slot.dataset.frame =
    ratio < 0.85
      ? "portrait"
      : ratio > 1.55
        ? "landscape"
        : ratio > 1.2
          ? "standard"
          : "square";
}

function waitingLine(doc, attachment) {
  const waiting = doc.createElement("span");
  waiting.className = "ac-attachment-file";
  waiting.dataset.waiting = "1";
  waiting.textContent = fileText(attachment);
  return waiting;
}

// The size is known once the file's follow came; before, only the name.
function fileText(attachment) {
  const name = attachment.name || "file";
  return attachment.size > 0 ? `${name} (${sizeText(attachment.size)})` : name;
}

// Keep the file control, playback and keyboard focus during a revision.
export function updateCaption(slot, text) {
  const caption = slot.querySelector("[data-attachment-caption]");
  if (!text) caption?.remove();
  else if (caption) caption.textContent = text;
  else appendCaption(slot.ownerDocument, slot, { caption: text });
}

function appendCaption(doc, slot, attachment) {
  if (!attachment.caption) return;
  const caption = doc.createElement("span");
  caption.className = "ac-attachment-caption";
  caption.dataset.attachmentCaption = "";
  caption.dir = "auto";
  caption.textContent = attachment.caption;
  slot.append(caption);
}

/**
 * Before any file arrives: the blur of the preview when `blur` is given
 * ({ width, height, rgba }, from the core's `previewPixels`), else the name
 * and size, then the caption.
 */
export function renderWaiting(slot, attachment, blur = null) {
  const doc = slot.ownerDocument;
  frameShape(slot, attachment);
  slot.replaceChildren();
  const canvas = blur ? doc.createElement("canvas") : null;
  const context = canvas?.getContext?.("2d");
  if (canvas && context && blur.width > 0 && blur.height > 0) {
    canvas.width = blur.width;
    canvas.height = blur.height;
    canvas.className = "ac-attachment-preview";
    canvas.setAttribute("aria-hidden", "true");
    context.putImageData(
      new ImageData(new Uint8ClampedArray(blur.rgba), blur.width, blur.height),
      0,
      0,
    );
    slot.append(canvas);
  } else {
    const note = doc.createElement("span");
    note.className = "ac-attachment-waiting";
    note.dir = "auto";
    const size = attachment.size ?? attachment.display?.size ?? 0;
    note.textContent = `${attachment.name || "file"} (${sizeText(size)})`;
    slot.append(note);
  }
  appendCaption(doc, slot, attachment);
}

/** The `{ width, height, rgba }` of the core's `previewPixels` bytes. */
export function blurOf(bytes) {
  if (!bytes || bytes.length < 4) return null;
  const width = (bytes[0] << 8) | bytes[1];
  const height = (bytes[2] << 8) | bytes[3];
  const rgba = bytes.subarray(4);
  return rgba.length === width * height * 4 ? { width, height, rgba } : null;
}

export function sizeText(size) {
  if (size < 1000) return `${size} B`;
  if (size < 1_000_000) return `${Math.round(size / 1000)} kB`;
  return `${(size / 1_000_000).toFixed(1)} MB`;
}
