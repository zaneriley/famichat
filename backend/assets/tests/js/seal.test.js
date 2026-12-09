import { beforeAll, describe, expect, it } from "vitest";
import { fileOpener, sealFile } from "../../js/seal.js";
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
