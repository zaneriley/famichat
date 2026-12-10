import { beforeAll, describe, expect, it } from "vitest";
import { fetchFile, openStore } from "../../js/encrypted_chat.js";
import { sealFile } from "../../js/seal.js";
import * as core from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";

beforeAll(() => {
  core.initSync({ module: wasmBytes });
});

const SEGMENT = 1 << 20;
const STEP = SEGMENT + 16;
const b64 = (bytes) => Buffer.from(bytes).toString("base64");
const fileOf = (length) => {
  const bytes = new Uint8Array(length);
  for (let i = 0; i < length; i++) bytes[i] = (i * 29 + (i >> 11)) & 0xff;
  return bytes;
};

// A server that has one blob, and a device store.
async function sent(file, change = (blob) => blob) {
  const sealed = await sealFile(core, file);
  const blob = change(sealed.blob);
  const asked = [];
  const api = async (_method, path) => {
    const n = Number(path.split("/").pop());
    asked.push(n);
    return { status: 200, body: blob.slice(n * STEP, (n + 1) * STEP) };
  };
  const files = new Map();
  const store = {
    getFile: async (key) => files.get(key) ?? null,
    putFile: async (key, value) => void files.set(key, value),
  };
  const ref = {
    blob: `blob-${Math.random()}`,
    key: b64(sealed.key),
    sha256: b64(sealed.sha256),
    size: file.length,
    packing: null,
  };
  return { api, store, files, ref, asked };
}
const bytesOf = async (blob) => new Uint8Array(await blob.arrayBuffer());

// Media round M5: the receiver does not hold a movie or a document whole
// in the page. Each opened segment goes into a Blob.
describe("a file that the receiver downloads and opens (ATT-01)", () => {
  const file = fileOf(2 * SEGMENT + 4321);

  // req: ATT-01
  it("is a Blob of the same bytes for a movie or a document, and this device keeps that Blob", async () => {
    for (const mime of ["video/mp4", "application/pdf", "image/heic"]) {
      const s = await sent(file);
      const ref = { ...s.ref, mime, name: "a file" };
      const got = await fetchFile(s.api, core, s.store, ref);
      expect(got).toBeInstanceOf(Blob);
      expect(Buffer.compare(await bytesOf(got), file)).toBe(0);
      expect(s.files.get(ref.blob)).toBe(got);
      expect(s.asked).toEqual([0, 1, 2]);
      // The second time: from this device, no download.
      expect(await fetchFile(s.api, core, s.store, ref)).toBe(got);
      expect(s.asked).toEqual([0, 1, 2]);
    }
  });

  // req: ATT-01
  it("is bytes for a picture, for a display copy and for a piece of one", async () => {
    for (const more of [
      { mime: "image/jpeg", name: "photo.jpg" },
      { mime: "video/mp4", width: 1280, height: 720 },
      { index: 1, last: false },
    ]) {
      const s = await sent(file);
      const got = await fetchFile(s.api, core, s.store, { ...s.ref, ...more });
      expect(got).toBeInstanceOf(Uint8Array);
      expect(Buffer.compare(got, file)).toBe(0);
    }
  });

  // Nothing of a file that fails its check is given or kept.
  // req: ATT-01
  it("gives and keeps nothing when a segment was changed, is missing, or the blob has another hash", async () => {
    const movie = { mime: "video/mp4", name: "m.mp4" };
    const changes = [
      (blob) => {
        const out = blob.slice();
        out[STEP + 9] ^= 1;
        return out;
      },
      (blob) => blob.slice(0, 2 * STEP),
      // Two segments change places.
      (blob) =>
        Buffer.concat([
          blob.subarray(STEP, 2 * STEP),
          blob.subarray(0, STEP),
          blob.subarray(2 * STEP),
        ]),
    ];
    for (const change of changes) {
      const s = await sent(file, change);
      await expect(
        fetchFile(s.api, core, s.store, { ...s.ref, ...movie }),
      ).rejects.toThrow();
      expect(s.files.size).toBe(0);
    }
    const s = await sent(file);
    const other = new Uint8Array(32).fill(7);
    await expect(
      fetchFile(s.api, core, s.store, {
        ...s.ref,
        ...movie,
        sha256: b64(other),
      }),
    ).rejects.toThrow();
    expect(s.files.size).toBe(0);
  });

  // req: ATT-01
  it("is still given when this device has no room to keep it", async () => {
    const s = await sent(file);
    const store = {
      getFile: async () => null,
      putFile: async () => {
        throw new Error("no room");
      },
    };
    const ref = { ...s.ref, mime: "video/mp4", name: "m.mp4" };
    const got = await fetchFile(s.api, core, store, ref);
    expect(Buffer.compare(await bytesOf(got), file)).toBe(0);
  });
});

// A stand-in for IndexedDB whose write the browser stops: Chrome does
// that for a value of bytes over 127 MiB, and when there is no room. It
// tells the transaction's `onabort`, not its `onerror`.
describe("the device store", () => {
  it("rejects a write that the browser stops, and does not wait for ever", async () => {
    const tx = { error: null, objectStore: () => ({ put: () => ({}) }) };
    const db = {
      objectStoreNames: { contains: () => true },
      transaction: () => {
        queueMicrotask(() => tx.onabort?.());
        return tx;
      },
    };
    const indexedDB = {
      open: () => {
        const request = { result: db };
        queueMicrotask(() => request.onsuccess());
        return request;
      },
    };
    const store = await openStore(indexedDB);
    const waited = await Promise.race([
      store.putFile("blob", new Uint8Array(1)).then(
        () => "kept",
        (error) => error.message,
      ),
      new Promise((done) => setTimeout(() => done("no answer"), 200)),
    ]);
    expect(waited).toBe("the store stopped the write");
  });
});
