import { beforeEach, describe, expect, it, vi } from "vitest";

// player.js keeps its state per module: load a fresh one for each test.
async function freshPlayer(nav) {
  vi.resetModules();
  vi.stubGlobal("navigator", nav);
  return import("../../js/player.js");
}

function fakeNavigator() {
  const posted = [];
  const worker = { postMessage: (m) => posted.push(m) };
  return {
    posted,
    nav: {
      serviceWorker: {
        controller: worker,
        ready: Promise.resolve({ active: worker }),
        register: async () => ({}),
        addEventListener: () => {},
      },
    },
  };
}

describe("a movie plays while it downloads (ATT-11, video loop V4)", () => {
  beforeEach(() => vi.unstubAllGlobals());

  // req: ATT-11
  it("gives the play URL and passes each opened segment to the play worker, also those before", async () => {
    const { posted, nav } = fakeNavigator();
    const player = await freshPlayer(nav);
    const ref = { blob: "b1", size: 3 };
    player.opened("b1", 0, Uint8Array.of(1));
    expect(await player.playUrl(ref, "video/mp4")).toBe("/play/b1");
    player.opened("b1", 1, Uint8Array.of(2));
    expect(posted.map((m) => [m.type, m.n ?? null])).toEqual([
      ["play", null],
      ["part", 0],
      ["part", 1],
    ]);
    expect(posted[0]).toMatchObject({ size: 3, step: player.PLAIN_SEGMENT });
  });

  // req: ATT-11
  it("stops the player when the whole file's check fails (Z decision DV2)", async () => {
    const { posted, nav } = fakeNavigator();
    const player = await freshPlayer(nav);
    await player.playUrl({ blob: "b2", size: 1 }, "video/mp4");
    player.opened("b2", 0, Uint8Array.of(9));
    player.finished("b2", false);
    expect(posted.at(-1)).toEqual({ type: "stop", id: "b2" });
    // Nothing more goes to the worker for this file.
    player.opened("b2", 1, Uint8Array.of(9));
    expect(posted.at(-1)).toEqual({ type: "stop", id: "b2" });
  });

  // req: ATT-11
  it("gives a kept file to the worker in segments, and no URL without a worker", async () => {
    const { posted, nav } = fakeNavigator();
    const player = await freshPlayer(nav);
    await player.playUrl({ blob: "b3", size: 10 }, "video/mp4");
    const kept = new Uint8Array(player.PLAIN_SEGMENT + 10);
    player.finished("b3", true, kept);
    const parts = posted.filter((m) => m.type === "part");
    expect(parts.map((m) => m.bytes.length)).toEqual([
      player.PLAIN_SEGMENT,
      10,
    ]);
    const none = await freshPlayer({});
    expect(await none.playUrl({ blob: "b4", size: 1 }, "video/mp4")).toBe(null);
  });
});

describe("a movie's display copy plays from its pieces in order (ATT-12, video loop V7)", () => {
  const piece = (index, last = false) => ({ index, last, blob: `b${index}` });

  // req: ATT-12
  it("only pieces 1, 2, ... without a gap play, and the copy is whole at the last piece", async () => {
    const { chainOf } = await freshPlayer(fakeNavigator().nav);
    expect(chainOf([])).toEqual({ inOrder: [], done: false });
    expect(chainOf([piece(2), piece(1)])).toEqual({
      inOrder: [piece(1), piece(2)],
      done: false,
    });
    // Piece 3 is here before piece 2: it waits.
    expect(chainOf([piece(1), piece(3, true)])).toEqual({
      inOrder: [piece(1)],
      done: false,
    });
    expect(chainOf([piece(1), piece(3, true), piece(2)]).done).toBe(true);
  });

  // req: ATT-12
  it("the play worker learns each blob once and the chain each time a piece came", async () => {
    const { posted, nav } = fakeNavigator();
    const player = await freshPlayer(nav);
    const first = { blob: "copy", size: 500 };
    const one = { index: 1, last: false, blob: "b1", size: 300 };
    const two = { index: 2, last: true, blob: "b2", size: 200 };
    // A segment of the copy that came before the player asked.
    player.opened("copy", 0, new Uint8Array([1]));
    const start = await player.playChain(first, [], "video/mp4");
    expect(start.url).toBe("/play/copy");
    expect(start.fresh).toEqual([first]);
    const next = await player.playChain(first, [two, one], "video/mp4");
    expect(next.fresh.map((ref) => ref.blob)).toEqual(["b1", "b2"]);
    const kinds = posted.map((m) => `${m.type}:${m.id}`);
    expect(kinds).toEqual([
      "play:copy",
      "part:copy",
      "chain:copy",
      "play:b1",
      "play:b2",
      "chain:copy",
    ]);
    expect(posted[2]).toMatchObject({ blobs: ["copy"], done: false });
    expect(posted[5]).toMatchObject({
      blobs: ["copy", "b1", "b2"],
      done: true,
    });
  });
});
