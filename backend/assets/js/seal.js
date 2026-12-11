// Seals and opens a file with the browser's own AES-256-GCM (WebCrypto),
// under the rules of the client core (media round M2).
//
// The core (`FileSealer`, `FileOpener`: seal.rs `Sealer`, `Checker`) makes
// the key, says which segment is next, gives its nonce and additional
// data, says which file bytes and how many zero bytes it holds, and keeps
// the SHA-256 of the blob. This module only runs AES-GCM on what the core
// names. WebCrypto uses the processor's AES instructions: 64 MiB seals in
// about 0.4 s; the same AES-GCM inside the core's WebAssembly took 2.9 s.
//
// `core` is the loaded client core module.

const subtle = globalThis.crypto.subtle;
const aesKey = (bytes, use) =>
  subtle.importKey("raw", bytes, "AES-GCM", false, [use]);
const aesGcm = (step) => ({
  name: "AES-GCM",
  iv: step.nonce,
  additionalData: step.aad,
});

/**
 * Seals `bytes` with a new key: `{ key, sha256, size, blob }`. `key`,
 * `sha256` and `size` go in the message; `blob` goes to the server.
 */
export async function sealFile(core, bytes) {
  const sealer = new core.FileSealer(bytes.length);
  try {
    const key = sealer.key;
    const cipher = await aesKey(key, "encrypt");
    const blob = new Uint8Array(sealer.sealedSize);
    let at = 0;
    for (let step = sealer.step(); step; step = sealer.step()) {
      try {
        let plain = bytes.subarray(step.from, step.to);
        if (step.zeros > 0) {
          const padded = new Uint8Array(plain.length + step.zeros);
          padded.set(plain);
          plain = padded;
        }
        const sealed = new Uint8Array(
          await subtle.encrypt(aesGcm(step), cipher, plain),
        );
        // The core takes each segment once, in order, and only with the
        // length of its step: a nonce is never used for other bytes.
        sealer.sealed(sealed);
        blob.set(sealed, at);
        at += sealed.length;
      } finally {
        step.free?.();
      }
    }
    return { key, sha256: sealer.finish(), size: bytes.length, blob };
  } finally {
    sealer.free?.();
  }
}

// A movie is read from the picked file this many bytes at a time (or as
// many as the core asks for, when that is more).
const WINDOW = 1024 * 1024;

/**
 * Reads a picked movie without its metadata, and never holds it whole
 * (media round M4): the core (`MovieCleaner`) says which bytes of the file
 * it needs, and gives the bytes of the new file in order.
 *
 * `size()` gives the length of the new file. `read(n, room)` gives its
 * next `n` bytes at the start of a new array of `room` bytes. `again()`
 * starts from the first byte once more. All reject with `metadata` when
 * the core refuses the movie.
 */
export function cleanedMovie(core, file, window = WINDOW) {
  const cleaner = new core.MovieCleaner(file.size);
  let parts = [];
  let held = 0;
  const more = async () => {
    const at = cleaner.wantAt;
    if (at === undefined) throw new Error("metadata");
    const want = cleaner.wantLength;
    const to =
      want === 0 ? at : Math.min(at + Math.max(want, window), file.size);
    const bytes = new Uint8Array(await file.slice(at, to).arrayBuffer());
    const out = cleaner.give(bytes);
    if (out.length > 0) {
      parts.push(out);
      held += out.length;
    }
  };
  return {
    async size() {
      while (cleaner.size === undefined) await more();
      return cleaner.size;
    },
    async read(n, room = n) {
      while (held < n) await more();
      const out = new Uint8Array(room);
      let at = 0;
      while (at < n) {
        const part = parts[0];
        const take = Math.min(part.length, n - at);
        out.set(part.subarray(0, take), at);
        at += take;
        if (take === part.length) parts.shift();
        else parts[0] = part.subarray(take);
      }
      held -= n;
      return out;
    },
    again() {
      cleaner.again();
      parts = [];
      held = 0;
    },
    free: () => cleaner.free?.(),
  };
}

/**
 * Seals a file that is not held whole, from a reader (`cleanedMovie`):
 * `{ key, sha256, size, length, next, free }`. The message needs the
 * SHA-256 of the blob before the first segment goes up, so the file is
 * sealed two times with one key: once for the SHA-256, then `next()` gives
 * each sealed segment for the upload (null after the last one).
 *
 * A nonce must never seal two texts. So the core (`FileRepeat`) checks
 * each segment of the second time against the first, and `next` rejects,
 * for good, when the file changed in between: those bytes never leave.
 * `plain(bytes)`, when given, gets the file bytes of each segment that
 * passed.
 */
export async function sealTwice(core, reader, plain = null) {
  const size = await reader.size();
  const sealer = new core.FileSealer(size);
  let repeat = null;
  try {
    const key = sealer.key;
    const cipher = await aesKey(key, "encrypt");
    const length = sealer.sealedSize;
    const sealStep = async (step) => {
      const fileBytes = step.to - step.from;
      const text = await reader.read(fileBytes, fileBytes + step.zeros);
      const sealed = new Uint8Array(
        await subtle.encrypt(aesGcm(step), cipher, text),
      );
      return { sealed, text: text.subarray(0, fileBytes) };
    };
    for (let step = sealer.step(); step; step = sealer.step()) {
      try {
        sealer.sealed((await sealStep(step)).sealed);
      } finally {
        step.free?.();
      }
    }
    repeat = sealer.repeat();
    const again = repeat;
    reader.again();
    return {
      key,
      sha256: again.sha256,
      size,
      length,
      async next() {
        const step = again.step();
        if (!step) {
          if (!again.done) throw new Error("seal");
          return null;
        }
        try {
          const { sealed, text } = await sealStep(step);
          // Throws unless these are the bytes of the first time.
          again.same(sealed);
          plain?.(text);
          return sealed;
        } finally {
          step.free?.();
        }
      },
      free: () => again.free?.(),
    };
  } catch (error) {
    repeat?.free?.();
    throw error;
  } finally {
    sealer.free?.();
  }
}

/**
 * Opens the blob that a message names (`key`, `sha256` as bytes, `size`),
 * segment by segment as it downloads. `push(segment)` gives a promise of
 * the file bytes of the next segment and rejects when it is not that
 * segment; push the next one after it resolves. `finish()` throws unless
 * every segment came and opened and the blob has the message's SHA-256.
 * Until `finish` passes, the bytes are only as sure as one segment's tag.
 */
export function fileOpener(core, key, sha256, size) {
  const opener = new core.FileOpener(sha256, size);
  const cipher = aesKey(key, "decrypt");
  cipher.catch(() => {});
  return {
    async push(segment) {
      const step = opener.push(segment);
      try {
        const plain = new Uint8Array(
          await subtle.decrypt(aesGcm(step), await cipher, segment),
        );
        return plain.subarray(0, step.to - step.from);
      } catch (error) {
        opener.refuse();
        throw error;
      } finally {
        step.free?.();
      }
    },
    finish: () => opener.finish(),
    free: () => opener.free?.(),
  };
}
