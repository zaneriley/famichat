import { beforeAll, describe, expect, it } from "vitest";
import {
  Core,
  FileOpener,
  initSync,
  openFile,
  pieceInto,
  sealFile,
} from "../../wasm/core/famichat_mls_core.js";
import wasmBytes from "../../wasm/core/famichat_mls_core_bg.wasm";
import {
  ALICE,
  BOB,
  CONVERSATION,
  host,
  LAPTOP,
  PHONE,
  server,
} from "./fixture-core.mjs";

/**
 * The client core as the browser runs it: the WebAssembly in `wasm/core/`
 * (made by `scripts/build-core-wasm.sh`), through its JavaScript binding.
 *
 * Two devices make a group and send each other a message. A small stand-in
 * for the server keeps the log in order. The real server is checked with
 * the same JSON in `test/famichat_web/real_core_test.exs`; here the point
 * is that the core runs in a JavaScript engine: its random bytes, its
 * saved form, and the JSON it gives and takes.
 */

beforeAll(() => {
  initSync({ module: wasmBytes });
});

const now = () => Math.floor(Date.now() / 1000);

describe("the client core as WebAssembly", () => {
  for (const restart of [false, true]) {
    it(`two devices make a group and read each other's messages${restart ? " (restart after each step)" : ""}`, () => {
      const srv = server([
        [PHONE, ALICE],
        [LAPTOP, BOB],
      ]);
      const cores = {
        [PHONE]: new Core(PHONE, ALICE),
        [LAPTOP]: new Core(LAPTOP, BOB),
      };
      for (const [id, core] of Object.entries(cores)) {
        srv.upload(id, [core.keyPackage(now(), false)]);
      }
      const h = host(srv, cores, { restart });

      h.step(PHONE, { type: "new_conversation" });
      h.settle();
      h.step(PHONE, {
        type: "send",
        client_message_id: "4a5b6c7d-8e9f-4a0b-9c1d-2e3f4a5b6c7d",
        text: "hello from the phone",
      });
      h.settle();
      h.step(LAPTOP, {
        type: "send",
        client_message_id: "5b6c7d8e-9f0a-4b1c-8d2e-3f4a5b6c7d8e",
        text: "hello from the laptop",
      });
      h.settle();

      expect(h.seen[LAPTOP]).toEqual(["hello from the phone"]);
      expect(h.seen[PHONE]).toEqual(["hello from the laptop"]);
      expect(srv.log.map((row) => [row.kind, row.epoch])).toEqual([
        ["commit", 0],
        ["application", 1],
        ["application", 1],
      ]);
      // The first commit carries the GroupInfo; the server never sees text.
      expect(srv.log[0].group_info).toBeTypeOf("string");
      for (const row of srv.log) {
        const bytes = atob(row.ciphertext);
        expect(bytes.includes("hello")).toBe(false);
      }
    });
  }

  it("makes different keys for two devices (random bytes reach the core)", () => {
    const a = JSON.parse(new Core(PHONE, ALICE).save());
    const b = JSON.parse(new Core(PHONE, ALICE).save());
    expect(a.signature_key).not.toEqual(b.signature_key);
  });

  it("refuses a saved form that is not one", () => {
    expect(() => Core.load("{}")).toThrow();
    const saved = JSON.parse(new Core(PHONE, ALICE).save());
    saved.conversations = { [CONVERSATION]: btoa("not a saved form") };
    expect(() => Core.load(JSON.stringify(saved))).toThrow(/not a saved form/);
  });
});

// req: ATT-01
describe("a file sealed in the page", () => {
  const SEGMENT = 1 << 20;
  const TAG = 16;
  const file = Uint8Array.from({ length: SEGMENT + 3000 }, (_, i) => i % 251);

  it("opens to the same bytes, and only with its key, hash and size", () => {
    const sealed = sealFile(file);
    expect(sealed.size).toBe(file.length);
    expect(sealed.key.length).toBe(32);
    expect(sealed.sha256.length).toBe(32);
    // Two segments: 1 MiB and the padded rest, each with its tag.
    expect(sealed.blob.length).toBeGreaterThan(file.length + 2 * TAG);
    const blob = sealed.blob;

    expect(openFile(sealed.key, sealed.sha256, sealed.size, blob)).toEqual(
      file,
    );

    const flipped = blob.slice();
    flipped[SEGMENT + TAG + 1] ^= 1;
    expect(() =>
      openFile(sealed.key, sealed.sha256, sealed.size, flipped),
    ).toThrow();
    const otherKey = sealed.key.slice();
    otherKey[0] ^= 1;
    expect(() =>
      openFile(otherKey, sealed.sha256, sealed.size, blob),
    ).toThrow();
    expect(() =>
      openFile(sealed.key, sealed.sha256, sealed.size - 1, blob),
    ).toThrow();
    expect(() => openFile(sealed.key, sealed.sha256, 0.5, blob)).toThrow();
  });

  it("opens segment by segment to the same bytes, and finish checks the hash", () => {
    const sealed = sealFile(file);
    const step = SEGMENT + TAG;
    const parts = [0, step].map((at) => sealed.blob.slice(at, at + step));
    const opener = new FileOpener(sealed.key, sealed.sha256, sealed.size);
    const out = [...opener.push(parts[0]), ...opener.push(parts[1])];
    expect(Uint8Array.from(out)).toEqual(file);
    opener.finish();

    const otherHash = sealed.sha256.slice();
    otherHash[0] ^= 1;
    const wrong = new FileOpener(sealed.key, otherHash, sealed.size);
    wrong.push(parts[0]);
    wrong.push(parts[1]);
    expect(() => wrong.finish()).toThrow();

    const swapped = new FileOpener(sealed.key, sealed.sha256, sealed.size);
    expect(() => swapped.push(parts[1])).toThrow();
  });

  it("uses a new key each time", () => {
    const a = sealFile(file);
    const b = sealFile(file);
    expect(a.key).not.toEqual(b.key);
    expect(a.blob).not.toEqual(b.blob);
  });
});

describe("the pieces of a movie's display copy (ATT-12, video loop V7)", () => {
  const b64 = btoa(String.fromCharCode(...new Uint8Array(32).fill(7)));
  const piece = (index, last, blob) => ({
    index,
    last,
    file: {
      blob: `00000000-0000-4000-8000-0000000000${blob}`,
      key: b64,
      sha256: b64,
      size: 100,
      packing: null,
    },
  });
  const into = (pieces, given) => {
    const out = pieceInto(JSON.stringify(pieces), JSON.stringify(given));
    return out === undefined ? undefined : JSON.parse(out);
  };

  // req: ATT-12
  it("the page keeps pieces by the core's rule: in index order, the first of an index wins", () => {
    const two = into([], piece(2, true, "02"));
    expect(two).toEqual([piece(2, true, "02")]);
    const both = into(two, piece(1, false, "01"));
    expect(both.map((p) => p.index)).toEqual([1, 2]);
    expect(into(both, piece(1, true, "09"))).toBe(undefined);
    // An index past the most, or a packed piece, is refused.
    expect(() => into([], piece(17, false, "03"))).toThrow();
    expect(() => into([], piece(0, false, "03"))).toThrow();
    const packed = piece(3, false, "03");
    packed.file.packing = "lepton";
    expect(() => into([], packed)).toThrow();
  });
});
