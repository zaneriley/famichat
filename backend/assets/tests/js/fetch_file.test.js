import { beforeAll, describe, expect, it } from "vitest";
import { diskStore, fetchFile, openStore } from "../../js/encrypted_chat.js";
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
    expect(waited).toBe("Storage write aborted");
  });
});

// A stand-in for the browser's private file system: folders and files in
// a Map, with the writer that puts bytes in place only on close.
function fakeDisk({ move = true } = {}) {
  const files = new Map();
  const missing = () => {
    throw new DOMException("not here", "NotFoundError");
  };
  const handleOf = (name) => {
    const handle = {
      name,
      getFile: async () =>
        files.has(handle.name)
          ? new File(files.get(handle.name), "f")
          : missing(),
      createWritable: async () => {
        const written = [];
        return {
          write: async (bytes) => void written.push(bytes.slice()),
          close: async () => void files.set(handle.name, written),
          abort: async () => {},
        };
      },
    };
    if (move)
      handle.move = async (...to) => {
        // "folder": the form of WebKit, which refuses the name alone.
        if (move === "folder" && to.length < 2)
          throw new TypeError("Not enough arguments");
        const name = to.at(-1);
        files.set(name, files.get(handle.name));
        files.delete(handle.name);
        handle.name = name;
      };
    return handle;
  };
  const folder = {
    getFileHandle: async (name, { create = false } = {}) => {
      if (!files.has(name) && !create) missing();
      if (!files.has(name)) files.set(name, []);
      return handleOf(name);
    },
    removeEntry: async (name) => void files.delete(name),
  };
  const storage = {
    getDirectory: async () => ({ getDirectoryHandle: async () => folder }),
  };
  return { storage, files };
}

// Media round M6: where the browser can, each opened segment goes to a
// file on the disk. The file has the blob's name only when it is whole
// and checked.
describe("a file that the receiver writes to the disk as it comes (ATT-01)", () => {
  const file = fileOf(2 * SEGMENT + 4321);
  const movie = { mime: "video/mp4", name: "m.mp4" };
  const storeOn = (s, disk) => ({ ...s.store, ...diskStore(disk.storage) });

  // req: ATT-01
  it("is the same bytes, is found again without a download, and is not kept a second time", async () => {
    const s = await sent(file);
    const disk = fakeDisk();
    const store = storeOn(s, disk);
    const ref = { ...s.ref, ...movie, blob: "blob_1-A" };
    const got = await fetchFile(s.api, core, store, ref);
    expect(got).toBeInstanceOf(File);
    expect(Buffer.compare(await bytesOf(got), file)).toBe(0);
    expect([...disk.files.keys()]).toEqual(["blob_1-A"]);
    // The store has only the mark that the file is on the disk: the
    // proof of delivery reads the store, not the disk.
    expect([...s.files.entries()]).toEqual([["blob_1-A", { disk: true }]]);
    const again = await store.getFile("blob_1-A");
    expect(Buffer.compare(await bytesOf(again), file)).toBe(0);
  });

  // req: ATT-01
  it("is kept also where the browser renames a file only with its folder (WebKit)", async () => {
    const s = await sent(file);
    const disk = fakeDisk({ move: "folder" });
    const ref = { ...s.ref, ...movie, blob: "blob_w" };
    const got = await fetchFile(s.api, core, storeOn(s, disk), ref);
    expect(Buffer.compare(await bytesOf(got), file)).toBe(0);
    expect([...disk.files.keys()]).toEqual(["blob_w"]);
    expect([...s.files.entries()]).toEqual([["blob_w", { disk: true }]]);
  });

  // req: ATT-01
  it("leaves no file, under no name, when the check fails", async () => {
    for (const change of [
      (blob) => {
        const out = blob.slice();
        out[2 * STEP + 3] ^= 1;
        return out;
      },
      (blob) => blob.slice(0, 2 * STEP),
    ]) {
      const s = await sent(file, change);
      const disk = fakeDisk();
      const ref = { ...s.ref, ...movie, blob: "blob2" };
      await expect(
        fetchFile(s.api, core, storeOn(s, disk), ref),
      ).rejects.toThrow();
      expect([...disk.files.keys()]).toEqual([]);
      expect(await diskStore(disk.storage).getFile("blob2")).toBe(null);
    }
    // Another hash in the message: every segment opens, the whole fails.
    const s = await sent(file);
    const disk = fakeDisk();
    const ref = {
      ...s.ref,
      ...movie,
      blob: "blob3",
      sha256: b64(new Uint8Array(32).fill(7)),
    };
    await expect(
      fetchFile(s.api, core, storeOn(s, disk), ref),
    ).rejects.toThrow();
    expect([...disk.files.keys()]).toEqual([]);
  });

  // req: ATT-01
  it("goes to a Blob when the name is not a plain id or the browser cannot write files", async () => {
    const cases = [
      [fakeDisk(), "../up"],
      [fakeDisk(), "a.part"],
      [fakeDisk(), ""],
      [fakeDisk({ move: false }), "blob4"],
      [{ storage: undefined, files: new Map() }, "blob5"],
    ];
    for (const [disk, blob] of cases) {
      const s = await sent(file);
      const ref = { ...s.ref, ...movie, blob };
      const got = await fetchFile(s.api, core, storeOn(s, disk), ref);
      expect(got).not.toBeInstanceOf(File);
      expect(Buffer.compare(await bytesOf(got), file)).toBe(0);
      expect(
        [...disk.files.keys()].filter((k) => !k.endsWith(".part")),
      ).toEqual([]);
      expect(s.files.get(blob)).toBe(got);
    }
  });

  // A picture is bytes in the page: nothing goes to the disk this way.
  // req: ATT-01
  it("is not used for a picture", async () => {
    const s = await sent(file);
    const disk = fakeDisk();
    const ref = { ...s.ref, mime: "image/jpeg", name: "p.jpg", blob: "blob6" };
    const got = await fetchFile(s.api, core, storeOn(s, disk), ref);
    expect(got).toBeInstanceOf(Uint8Array);
    expect(disk.files.size).toBe(0);
  });
});

// Peer review 2026-12-11, R3: a tab that closes before the last segment
// leaves an unfinished file.
describe("unfinished files on the disk", () => {
  it("an old one is removed at the next start; a new one and whole files stay", async () => {
    const now = 1_800_000_000_000;
    const hour = 60 * 60 * 1000;
    const files = new Map([
      ["old.part", now - 25 * hour],
      ["new.part", now - 1 * hour],
      ["whole", now - 90 * 24 * hour],
    ]);
    const folder = {
      async *entries() {
        for (const [name, lastModified] of [...files])
          yield [
            name,
            { kind: "file", getFile: async () => ({ lastModified }) },
          ];
      },
      removeEntry: async (name) => void files.delete(name),
    };
    const storage = {
      getDirectory: async () => ({ getDirectoryHandle: async () => folder }),
    };
    expect(await diskStore(storage).sweep(now)).toBe(1);
    expect([...files.keys()]).toEqual(["new.part", "whole"]);
    // A browser with no such file system: nothing to do, no error.
    expect(await diskStore(undefined).sweep(now)).toBe(0);
    expect(await diskStore(fakeDisk().storage).sweep(now)).toBe(0);
  });

  // The removal must run when the page opens its store: a removal that no
  // start calls removes nothing (the test above alone passed without the
  // call).
  it("the page runs the removal when it opens its store", async () => {
    const day = 24 * 60 * 60 * 1000;
    const files = new Map([
      ["old.part", Date.now() - 2 * day],
      ["new.part", Date.now()],
    ]);
    const folder = {
      async *entries() {
        for (const [name, lastModified] of [...files])
          yield [
            name,
            { kind: "file", getFile: async () => ({ lastModified }) },
          ];
      },
      removeEntry: async (name) => void files.delete(name),
    };
    const storage = {
      getDirectory: async () => ({ getDirectoryHandle: async () => folder }),
    };
    // The database never opens here: only the start of the store counts.
    void openStore({ open: () => ({}) }, storage);
    await expect.poll(() => [...files.keys()]).toEqual(["new.part"]);
  });
});
