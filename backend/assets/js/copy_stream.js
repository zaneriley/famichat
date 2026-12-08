// Plays a movie's display copy through Media Source while its pieces come
// (video loop V11, Z 2026-12-08: "No jump, it needs to feel smooth and
// instant"). One <video> plays from the first piece to the end: each
// opened segment of each piece is added to the same source buffer, in
// order, as soon as it is here. The person can jump at once to any time
// that has come, in full screen too, and the player is never changed.
// iPhone Safari has only ManagedMediaSource; a browser with neither uses
// the play worker (player.js).

const SEGMENT = 1024 * 1024;

/** The Media Source of this browser, or null. */
export function mediaSourceOf(win = globalThis) {
  return win.ManagedMediaSource ?? win.MediaSource ?? null;
}

// The top-level and nested boxes of `bytes` from `at` to `end`.
function* boxes(bytes, at, end) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  while (at + 8 <= end) {
    const size = view.getUint32(at);
    const type = String.fromCharCode(...bytes.subarray(at + 4, at + 8));
    if (size < 8 || at + size > end) return;
    yield { type, at, end: at + size };
    at += size;
  }
}

function child(bytes, box, type, skip = 0) {
  for (const b of boxes(bytes, box.at + 8 + skip, box.end))
    if (b.type === type) return b;
  return null;
}

const hex = (n) => n.toString(16).padStart(2, "0");

// The codec of a sound sample entry (`mp4a`): its object type and, for
// AAC, its audio object type (ISO 14496-1 descriptors in `esds`).
function soundCodec(bytes, entry) {
  if (entry.type === "Opus") return "opus";
  if (entry.type !== "mp4a") return null;
  const esds = child(bytes, entry, "esds", 28);
  if (!esds) return "mp4a.40.2";
  let at = esds.at + 12;
  const descriptor = () => {
    const tag = bytes[at++];
    let size = 0;
    for (let i = 0; i < 4; i++) {
      const b = bytes[at++];
      size = (size << 7) | (b & 0x7f);
      if (!(b & 0x80)) break;
    }
    return { tag, size };
  };
  if (descriptor().tag !== 3) return "mp4a.40.2";
  const flags = bytes[at + 2];
  at += 3;
  if (flags & 0x80) at += 2;
  if (flags & 0x40) at += 1 + bytes[at];
  if (flags & 0x20) at += 2;
  if (descriptor().tag !== 4) return "mp4a.40.2";
  const object = bytes[at];
  at += 13;
  if (object !== 0x40) return `mp4a.${hex(object).toUpperCase()}`;
  if (descriptor().tag !== 5) return "mp4a.40.2";
  return `mp4a.40.${bytes[at] >> 3 || 2}`;
}

/**
 * The MIME type with codecs of an MP4 whose `moov` is in `bytes` (the
 * first segment of a display copy), for `addSourceBuffer`, or null.
 */
export function mimeOf(bytes) {
  const top = [...boxes(bytes, 0, bytes.length)];
  const moov = top.find((b) => b.type === "moov");
  if (!moov) return null;
  const codecs = [];
  for (const trak of boxes(bytes, moov.at + 8, moov.end)) {
    if (trak.type !== "trak") continue;
    const stsd = ["mdia", "minf", "stbl"].reduce(
      (box, type) => box && child(bytes, box, type),
      trak,
    );
    const list = stsd && child(bytes, stsd, "stsd");
    const entry = list && [...boxes(bytes, list.at + 16, list.end)][0];
    if (!entry) continue;
    if (entry.type === "avc1" || entry.type === "avc3") {
      const avcC = child(bytes, entry, "avcC", 78);
      if (!avcC) return null;
      const at = avcC.at + 8;
      codecs.push(
        `${entry.type}.${hex(bytes[at + 1])}${hex(bytes[at + 2])}${hex(bytes[at + 3])}`,
      );
    } else {
      const sound = soundCodec(bytes, entry);
      if (sound) codecs.push(sound);
    }
  }
  return codecs.length ? `video/mp4; codecs="${codecs.join(",")}"` : null;
}

/**
 * A display copy played through Media Source. `blobs` grows as pieces come
 * (`extend`); `part(blob, n, bytes)` gives segment `n` of a piece, in any
 * order; `whole(blob, bytes)` gives a whole piece. `url` goes in the
 * <video>; `managed` is true for ManagedMediaSource (the <video> must then
 * have `disableRemotePlayback`).
 */
export class CopyStream {
  constructor(MediaSourceType, url = URL) {
    this.source = new MediaSourceType();
    this.managed = MediaSourceType.name === "ManagedMediaSource";
    this.url = url.createObjectURL(this.source);
    this.blobs = [];
    this.sizes = new Map();
    this.parts = new Map();
    this.done = false;
    this.at = { piece: 0, n: 0 };
    this.buffer = null;
    this.failed = false;
    this.source.addEventListener("sourceopen", () => this.pump());
  }

  /** The pieces in order (`refs`: { blob, size }) and whether that is all. */
  extend(refs, done) {
    const fresh = [];
    for (const ref of refs.slice(this.blobs.length)) {
      this.blobs.push(ref.blob);
      this.sizes.set(ref.blob, ref.size);
      if (!this.parts.has(ref.blob)) this.parts.set(ref.blob, []);
      fresh.push(ref);
    }
    this.done = done;
    this.pump();
    return fresh;
  }

  part(blob, n, bytes) {
    if (!this.parts.has(blob)) this.parts.set(blob, []);
    this.parts.get(blob)[n] ??= bytes;
    this.pump();
  }

  whole(blob, bytes) {
    for (let n = 0; n * SEGMENT < bytes.length; n++)
      this.part(blob, n, bytes.subarray(n * SEGMENT, (n + 1) * SEGMENT));
  }

  // The next segment to add, or null when it has not come; advances past
  // the end of each piece.
  next() {
    for (;;) {
      const blob = this.blobs[this.at.piece];
      if (!blob) return null;
      const count = Math.max(1, Math.ceil(this.sizes.get(blob) / SEGMENT));
      if (this.at.n >= count) {
        this.at = { piece: this.at.piece + 1, n: 0 };
        continue;
      }
      return this.parts.get(blob)?.[this.at.n] ?? null;
    }
  }

  pump() {
    if (this.failed || this.source.readyState !== "open") return;
    if (this.buffer?.updating) return;
    const bytes = this.next();
    if (!bytes) {
      if (this.done && this.at.piece >= this.blobs.length && this.buffer)
        this.source.endOfStream();
      return;
    }
    try {
      if (!this.buffer) {
        const mime = mimeOf(bytes);
        if (!mime) throw new Error(`copy: no codecs in its first part`);
        this.buffer = this.source.addSourceBuffer(mime);
        this.buffer.addEventListener("updateend", () => this.pump());
      }
      this.at.n += 1;
      this.buffer.appendBuffer(bytes);
    } catch (error) {
      this.failed = true;
      console.error("[player] copy stream", error);
    }
  }
}
