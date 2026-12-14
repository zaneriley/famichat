import { afterEach, expect, it, vi } from "vitest";
import { chatProgress, report } from "../../js/chat_progress";

const rows = [2, 4, 5]; // The gaps are group commits.
const both = { incoming: rows, pending: rows };
const subset = (mask) =>
  new Set(rows.filter((_, index) => mask & (1 << index)));

// The three-row bound in Progress.tla. Independently enumerate every
// combination of recoverable data and presentation on this device.
it("reports exactly the continuous prefixes, including after storage loss", () => {
  for (let saved = 0; saved < 8; saved++) {
    for (let shown = 0; shown < 8; shown++) {
      const recovered = subset(saved);
      const seen = subset(shown);
      const facts = new Map(
        rows.map((seq) => [seq, { recoverable: recovered.has(seq) }]),
      );
      const prefix = (set) =>
        rows.filter((seq) => rows.every((i) => i > seq || set.has(i)));
      expect(report(both, facts, seen)).toEqual({
        read: prefix(seen),
        delivered: prefix(recovered),
      });
    }
  }
});

it("a visible preview does not confirm the original or the later text", () => {
  const facts = new Map([
    [2, { recoverable: false }],
    [4, { hidden: true, recoverable: true }],
    [5, { recoverable: true }],
  ]);
  expect(report(both, facts, new Set([2, 5]))).toEqual({
    read: rows,
    delivered: [],
  });
  expect(report({ incoming: [4, 5], pending: rows }, facts, new Set())).toEqual(
    { read: [], delivered: [] },
  );
  facts.get(2).recoverable = true;
  expect(report(both, facts, new Set([5]))).toEqual({
    read: [],
    delivered: rows,
  });
});

afterEach(() => {
  vi.useRealTimers();
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
});

it("discards stale storage work when the channel changes", async () => {
  vi.useFakeTimers();
  const root = document.createElement("main");
  const channel = () => ({
    push: vi.fn(() => ({
      receive(kind, callback) {
        if (kind === "ok") callback({ ...both, read: 0, delivered: 0 });
        return this;
      },
    })),
  });
  const old = channel(),
    next = channel();
  let finish;
  const evidence = vi
    .fn()
    .mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    )
    .mockResolvedValue(new Map());
  const progress = chatProgress(root, evidence);
  progress.connect(old);
  await vi.advanceTimersByTimeAsync(120);
  progress.connect(next);
  finish(new Map([[2, { recoverable: true }]]));
  await vi.advanceTimersByTimeAsync(250);
  expect(old.push).toHaveBeenCalledOnce();
  expect(next.push).toHaveBeenCalledExactlyOnceWith("progress", {});
  progress.destroy();
});

it("fast scrolling and losing focus cannot create reading evidence", async () => {
  vi.useFakeTimers();
  const root = document.createElement("main");
  root.innerHTML =
    '<div data-side="incoming"><span data-encrypted-seq="2"></span></div>';
  const slot = root.querySelector("span");
  const focus = vi.spyOn(document, "hasFocus").mockReturnValue(true);
  let intersect;
  vi.stubGlobal(
    "IntersectionObserver",
    class {
      constructor(fn) {
        intersect = fn;
      }
      observe() {}
      disconnect() {}
    },
  );
  const progress = chatProgress(root, async () => new Map());
  const push = vi.fn((_, payload) => ({
    receive(kind, callback) {
      if (kind === "ok")
        callback(
          payload.read
            ? { read: 2, incoming: [], pending: [] }
            : { read: 0, ...both },
        );
      return this;
    },
  }));
  progress.connect({ push });
  progress.watch(slot);
  const show = (isIntersecting) =>
    intersect([
      { target: slot.parentNode, isIntersecting, intersectionRatio: 1 },
    ]);
  show(true);
  await vi.advanceTimersByTimeAsync(150);
  show(false);
  await vi.advanceTimersByTimeAsync(300);
  show(true);
  focus.mockReturnValue(false);
  await vi.advanceTimersByTimeAsync(350);
  expect(push).toHaveBeenCalledOnce();
  focus.mockReturnValue(true);
  window.dispatchEvent(new Event("focus"));
  await vi.advanceTimersByTimeAsync(400);
  expect(push).toHaveBeenLastCalledWith("progress", {
    read: [2],
    delivered: [],
  });
  progress.destroy();
});

it("refreshes when a save races the first empty server window", async () => {
  vi.useFakeTimers();
  const root = document.createElement("main");
  const progress = chatProgress(root, async () => new Map());
  let reply;
  const push = vi.fn(() => ({
    receive(kind, callback) {
      if (kind === "ok") reply = callback;
      return this;
    },
  }));
  progress.connect({ push });
  await vi.advanceTimersByTimeAsync(50);
  progress.refresh();
  reply({ read: 0, pending: [], incoming: [] });
  await vi.advanceTimersByTimeAsync(100);
  expect(push).toHaveBeenCalledTimes(2);
  reply({ read: 0, pending: [], incoming: [] });
  progress.destroy();
});
