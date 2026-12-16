import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { beforeAll, describe, expect, it } from "vitest";
import {
  cleanedMovie,
  fileOpener,
  sealFile,
  sealTwice,
} from "../../js/seal.js";
import * as core from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";

beforeAll(() => {
  core.initSync({ module: wasmBytes });
});

const SEGMENT = 1 << 20;
const STEP = SEGMENT + 16;
const fileOf = (length) => {
  const bytes = new Uint8Array(length);
  for (let i = 0; i < length; i++) bytes[i] = (i * 31 + (i >> 9)) & 0xff;
  return bytes;
};
const partsOf = (blob) => {
  const parts = [];
  for (let at = 0; at < blob.length; at += STEP)
    parts.push(blob.subarray(at, Math.min(at + STEP, blob.length)));
  return parts;
};
// Every segment pushed in order: the file bytes, then finish.
async function opened(sealed, parts, sha256 = sealed.sha256) {
  const opener = fileOpener(core, sealed.key, sha256, sealed.size);
  try {
    const out = [];
    for (const part of parts) out.push(await opener.push(part));
    opener.finish();
    return Buffer.concat(out);
  } finally {
    opener.free();
  }
}

// The page seals with the browser's AES-GCM under the core's rules (media
// round M2). The core's own AES-GCM (`sealFile`, `openFile` of the core) is
// the reference: each must open what the other sealed.
describe("a file sealed by the page with the browser's AES-GCM (ATT-01)", () => {
  // A last segment that is all padding comes with a file over 8 MiB.
  const sizes = [0, 1, 4096, SEGMENT - 1, SEGMENT, SEGMENT + 3000];

  // req: ATT-01
  it("is opened by the core's own AES-GCM to the same bytes, and has the core's layout", async () => {
    for (const size of [...sizes, 9 * SEGMENT + 7]) {
      const file = fileOf(size);
      const sealed = await sealFile(core, file);
      expect(sealed.key.length).toBe(32);
      expect(sealed.size).toBe(size);
      const reference = core.sealFile(file);
      expect(sealed.blob.length).toBe(reference.takeBlob().length);
      reference.free();
      const back = core.openFile(
        sealed.key,
        sealed.sha256,
        sealed.size,
        sealed.blob,
      );
      expect(Buffer.compare(back, file)).toBe(0);
    }
  });

  // req: ATT-01
  it("opens what the core's own AES-GCM sealed, and what it sealed itself", async () => {
    for (const size of sizes) {
      const file = fileOf(size);
      const reference = core.sealFile(file);
      const byCore = {
        key: reference.key,
        sha256: reference.sha256,
        size: reference.size,
        blob: reference.takeBlob(),
      };
      reference.free();
      for (const sealed of [byCore, await sealFile(core, file)]) {
        const back = await opened(sealed, partsOf(sealed.blob));
        expect(Buffer.compare(back, file)).toBe(0);
      }
    }
  });

  // req: ATT-01
  it("uses a new key each time, and the blob holds none of the file", async () => {
    const file = new TextEncoder().encode(
      "a family photo, with words that must not show. ".repeat(200),
    );
    const a = await sealFile(core, file);
    const b = await sealFile(core, file);
    expect(a.key).not.toEqual(b.key);
    expect(a.sha256).not.toEqual(b.sha256);
    expect(Buffer.compare(a.blob, b.blob)).not.toBe(0);
    expect(
      Buffer.from(a.blob).includes(Buffer.from(file.subarray(0, 16))),
    ).toBe(false);
  });

  // req: ATT-01
  it("refuses a changed bit, a segment out of place, a short blob and another hash", async () => {
    const file = fileOf(2 * SEGMENT + 10);
    const sealed = await sealFile(core, file);
    const parts = partsOf(sealed.blob);
    expect(parts.length).toBe(3);

    for (const at of [0, STEP + 5, sealed.blob.length - 1]) {
      const changed = sealed.blob.slice();
      changed[at] ^= 1;
      await expect(opened(sealed, partsOf(changed))).rejects.toThrow();
    }
    await expect(
      opened(sealed, [parts[1], parts[0], parts[2]]),
    ).rejects.toThrow();
    await expect(opened(sealed, parts.slice(0, 2))).rejects.toThrow();
    await expect(opened(sealed, [...parts, parts[2]])).rejects.toThrow();
    const otherHash = sealed.sha256.slice();
    otherHash[0] ^= 1;
    await expect(opened(sealed, parts, otherHash)).rejects.toThrow();
    const otherKey = sealed.key.slice();
    otherKey[0] ^= 1;
    await expect(opened({ ...sealed, key: otherKey }, parts)).rejects.toThrow();
    await expect(
      opened({ ...sealed, size: sealed.size - 1 }, parts),
    ).rejects.toThrow();
  });

  // req: ATT-01
  it("after a segment that did not open, the right segments and finish fail too", async () => {
    const sealed = await sealFile(core, fileOf(2 * SEGMENT + 10));
    const parts = partsOf(sealed.blob);
    const opener = fileOpener(core, sealed.key, sealed.sha256, sealed.size);
    const changed = parts[0].slice();
    changed[100] ^= 1;
    await expect(opener.push(changed)).rejects.toThrow();
    await expect(opener.push(parts[1])).rejects.toThrow();
    expect(() => opener.finish()).toThrow();
    opener.free();
  });

  // req: ATT-01
  it("the core gives each segment's nonce once and takes only its length", () => {
    const sealer = new core.FileSealer(2 * SEGMENT + 10);
    const seen = new Set();
    let count = 0;
    for (let step = sealer.step(); step; step = sealer.step()) {
      const nonce = step.nonce.join(",");
      expect(seen.has(nonce)).toBe(false);
      seen.add(nonce);
      const length = step.to - step.from + step.zeros + 16;
      expect(() => sealer.sealed(new Uint8Array(length - 1))).toThrow();
      expect(sealer.step().nonce.join(",")).toBe(nonce);
      sealer.sealed(new Uint8Array(length));
      count += 1;
    }
    expect(count).toBe(core.blobSegments(2 * SEGMENT + 10));
    expect(() => sealer.sealed(new Uint8Array(STEP))).toThrow();
    expect(sealer.finish().length).toBe(32);
    sealer.free();
    // Before every segment is sealed there is no hash.
    const early = new core.FileSealer(2 * SEGMENT + 10);
    expect(() => early.finish()).toThrow();
    early.free();
  });
});

// A reader over bytes that are held (a stand-in for `cleanedMovie`).
// `second` is what the second time reads.
function readerOf(first, second = first) {
  let bytes = first;
  let at = 0;
  return {
    size: async () => first.length,
    read: async (n, room = n) => {
      const out = new Uint8Array(room);
      out.set(bytes.subarray(at, at + n));
      at += n;
      return out;
    },
    again: () => {
      bytes = second;
      at = 0;
    },
  };
}
async function segmentsOf(sealed) {
  const parts = [];
  for (let part = await sealed.next(); part; part = await sealed.next())
    parts.push(part);
  return parts;
}

// Media round M4: a sender that does not hold the file seals it two times
// with one key. The first time gives the SHA-256 for the message; the
// second gives the segments for the upload.
describe("a file sealed two times from a reader (ATT-01)", () => {
  // req: ATT-01
  it("gives a blob that the core's own AES-GCM opens to the same bytes", async () => {
    for (const size of [0, 1, SEGMENT, 2 * SEGMENT + 3000, 9 * SEGMENT + 7]) {
      const file = fileOf(size);
      const plain = [];
      const sealed = await sealTwice(core, readerOf(file), (text) =>
        plain.push(text.slice()),
      );
      const parts = await segmentsOf(sealed);
      const blob = Buffer.concat(parts);
      expect(blob.length).toBe(sealed.length);
      const back = core.openFile(sealed.key, sealed.sha256, sealed.size, blob);
      expect(Buffer.compare(back, file)).toBe(0);
      expect(Buffer.compare(Buffer.concat(plain), file)).toBe(0);
      expect(Buffer.compare(await opened(sealed, parts), file)).toBe(0);
      expect(await sealed.next()).toBe(null);
      sealed.free();
    }
  });

  // A nonce must never seal two texts: bytes sealed the second time leave
  // only when they are the bytes of the first time.
  // req: ATT-01
  it("gives no segment from the first one that differs, when the file changed in between", async () => {
    const file = fileOf(3 * SEGMENT + 10);
    for (const [at, passed] of [
      [0, 0],
      [SEGMENT + 5, 1],
      [file.length - 1, 3],
    ]) {
      const changed = file.slice();
      changed[at] ^= 1;
      const sealed = await sealTwice(core, readerOf(file, changed));
      let got = 0;
      let refusals = 0;
      for (let n = 0; n < 6; n++) {
        try {
          if (await sealed.next()) got++;
        } catch {
          refusals++;
        }
      }
      expect([at, got]).toEqual([at, passed]);
      expect(refusals).toBe(6 - passed);
      sealed.free();
    }
  });
});

describe("a movie read from the picked file some bytes at a time (ATT-06)", () => {
  const movie = new Uint8Array(
    readFileSync(resolve("../../verification/media/corpus/movie-phone.mp4")),
  );

  // req: ATT-06
  it("is the movie that the core makes from the whole file, for any size of the parts, the second time too", async () => {
    const whole = core.movieWithoutMetadata(movie);
    expect(Buffer.from(movie).includes("loci")).toBe(true);
    expect(Buffer.from(whole).includes("loci")).toBe(false);
    for (const window of [1, 7, 500, 1 << 20]) {
      for (const step of [1, 333, whole.length]) {
        const reader = cleanedMovie(core, new Blob([movie]), window);
        expect(await reader.size()).toBe(whole.length);
        for (const _ of [1, 2]) {
          const parts = [];
          for (let at = 0; at < whole.length; at += step)
            parts.push(await reader.read(Math.min(step, whole.length - at)));
          expect(Buffer.compare(Buffer.concat(parts), whole)).toBe(0);
          reader.again();
        }
        reader.free();
      }
    }
  });

  // req: ATT-06
  it("sealed two times, opens to the movie without metadata", async () => {
    const whole = core.movieWithoutMetadata(movie);
    const reader = cleanedMovie(core, new Blob([movie]), 64);
    const sealed = await sealTwice(core, reader);
    const parts = await segmentsOf(sealed);
    expect(Buffer.compare(await opened(sealed, parts), whole)).toBe(0);
    sealed.free();
    reader.free();
  });

  // req: ATT-06
  it("is refused when the core refuses the movie, also a file cut short", async () => {
    for (const bytes of [fileOf(5000), movie.subarray(0, movie.length - 40)]) {
      const reader = cleanedMovie(core, new Blob([bytes]));
      await expect(sealTwice(core, reader)).rejects.toThrow("metadata");
      reader.free();
    }
  });
});
