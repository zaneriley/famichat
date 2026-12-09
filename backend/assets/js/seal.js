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
