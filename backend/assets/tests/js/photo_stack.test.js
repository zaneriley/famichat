import { afterEach, describe, expect, it, vi } from "vitest";
import { bindStack } from "../../js/photo_stack";

function fixture(dir = "ltr", motion = false, total = 4) {
  const el = document.createElement("span");
  el.dir = dir;
  el.innerHTML = '<span class="ac-slides"></span><span></span>';
  const track = el.firstElementChild;
  const count = el.lastElementChild;
  const cards = Array.from({ length: total }, () => {
    const card = document.createElement("button");
    card.className = "ac-slide";
    track.append(card);
    return card;
  });
  Object.defineProperty(track, "clientWidth", { value: 200 });
  track.setPointerCapture = vi.fn();
  const stack = { el, index: 0 };
  bindStack(stack, track, count, () => motion);
  const event = {
    isPrimary: true,
    button: 0,
    pointerId: 1,
    clientX: 100,
    clientY: 50,
    timeStamp: 0,
  };
  const gesture = (samples, time, dx, end = "pointerup", dy = 0) => {
    track.onpointerdown(event);
    for (const [offset, timeStamp] of samples)
      track.onpointermove({
        ...event,
        clientX: 100 + offset,
        clientY: 50 + dy,
        timeStamp,
      });
    // On touch the button loses capture as the parent takes over.
    track.onlostpointercapture({ ...event, target: cards[0] });
    track[`on${end}`]({
      ...event,
      target: track,
      type: end,
      clientX: 100 + (dx ?? samples.at(-1)[0]),
      timeStamp: time ?? samples.at(-1)[1],
    });
  };
  const swipe = (dx, dy = 0, end = "pointerup") =>
    gesture([[dx, 200]], 320, dx, end, dy);
  return { cards, count, stack, track, swipe, gesture, event };
}

describe("photo stack", () => {
  it("shows only the front and two peeks, then cycles in both directions", () => {
    const { cards, count, swipe } = fixture();
    const depths = () => cards.map((card) => card.dataset.depth);
    expect(depths()).toEqual(["0", "1", "2", undefined]);
    swipe(100);
    expect(depths()).toEqual(["1", "2", undefined, "0"]);
    expect(count.textContent).toBe("4 / 4");
    swipe(-100);
    expect(depths()).toEqual(["0", "1", "2", undefined]);
    expect(cards.map((card) => card.tabIndex)).toEqual([0, -1, -1, -1]);
  });

  it("leaves vertical scroll to the browser and ignores short or cancelled drags", () => {
    const { track, stack, swipe } = fixture();
    swipe(22, 64);
    expect(track.setPointerCapture).not.toHaveBeenCalled();
    swipe(-20);
    swipe(-125, 0, "pointercancel");
    expect(stack.index).toBe(0);
    const click = new MouseEvent("click", {
      cancelable: true,
      bubbles: true,
      detail: 1,
    });
    track.firstElementChild.dispatchEvent(click);
    expect(click.defaultPrevented).toBe(true);
  });

  it("follows the hand back across the origin after locking horizontally", () => {
    for (const dir of ["ltr", "rtl"]) {
      const { gesture, stack } = fixture(dir);
      gesture([
        [9, 18],
        [-32, 72],
        [-98, 210],
      ]);
      expect(stack.index).toBe(dir === "ltr" ? 1 : 3);
      gesture([
        [-12, 20],
        [80, 210],
      ]);
      expect(stack.index).toBe(0);
    }
  });

  it("keeps a quick flick through a final tiny sample but ignores a pause", () => {
    const { gesture, stack } = fixture();
    const flick = [
      [-18, 15],
      [-43, 32],
      [-44, 42],
    ];
    gesture(flick, 45);
    expect(stack.index).toBe(1);
    gesture(flick, 170);
    expect(stack.index).toBe(1);
  });

  it("uses the final position on lift and never commits on capture loss", () => {
    const { gesture, stack } = fixture();
    gesture([[-15, 100]], 150, -62);
    expect(stack.index).toBe(1);
    gesture([[78, 80]], 120, 78, "lostpointercapture");
    expect(stack.index).toBe(1);
  });

  // WebKit on iOS starts its scroll pan under pan-y pinch-zoom and cancels
  // the pointer at the first vertical point after about 10 px, unless the
  // page cancelled a touchmove (WKContentViewInteraction.mm and
  // ScrollingTreeScrollingNodeDelegateIOS.mm). A hand is never level.
  function iosDrag(view, points, touches = 1) {
    const { track, event } = view;
    let owned = false;
    let cancelled = false;
    track.onpointerdown(event);
    for (const [dx, dy, timeStamp] of points) {
      const at = { ...event, clientX: 100 + dx, clientY: 50 + dy, timeStamp };
      track.onpointermove(at);
      const move = new Event("touchmove", { cancelable: true });
      move.touches = { length: touches };
      track.dispatchEvent(move);
      owned ||= move.defaultPrevented;
      if (!owned && Math.hypot(dx, dy) >= 10 && dy !== 0) {
        track.onpointercancel({ ...at, type: "pointercancel" });
        cancelled = true;
        break;
      }
    }
    if (!cancelled) {
      const [dx, dy, timeStamp] = points.at(-1);
      track.onpointerup({
        ...event,
        type: "pointerup",
        clientX: 100 + dx,
        clientY: 50 + dy,
        timeStamp,
      });
    }
    return { owned, cancelled };
  }

  it("keeps a horizontal drag when the hand drifts vertically on iOS", () => {
    const arc = Array.from({ length: 10 }, (_, i) => [
      -8 * (i + 1),
      Math.round(((i + 1) / 10) ** 2 * 12),
      16 * (i + 1),
    ]);
    for (const dir of ["ltr", "rtl"]) {
      const view = fixture(dir);
      const sign = dir === "ltr" ? 1 : -1;
      const result = iosDrag(
        view,
        arc.map(([x, y, t]) => [x * sign, y, t]),
      );
      expect(result).toEqual({ owned: true, cancelled: false });
      expect(view.stack.index).toBe(1);
    }
  });

  it("leaves vertical scrolling and two-finger zoom to the browser", () => {
    const view = fixture();
    expect(
      iosDrag(view, [
        [2, 4, 16],
        [3, 20, 32],
        [3, 60, 48],
      ]),
    ).toEqual({
      owned: false,
      cancelled: true,
    });
    const pinch = iosDrag(
      view,
      [
        [-8, 0, 16],
        [-30, 1, 32],
      ],
      2,
    );
    expect(pinch.owned).toBe(false);
    expect(view.stack.index).toBe(0);
  });

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  function movingStack(total = 4, dir = "ltr") {
    const view = fixture(dir, true, total);
    const active = new Map();
    const callbacks = new Set();
    let now = 0;
    vi.spyOn(performance, "now").mockImplementation(() => now);
    vi.stubGlobal("requestAnimationFrame", (callback) => {
      callbacks.add(callback);
      return callback;
    });
    vi.stubGlobal("cancelAnimationFrame", (callback) =>
      callbacks.delete(callback),
    );
    const advance = (ms) => {
      now += ms;
      for (const run of [...callbacks]) {
        callbacks.delete(run);
        run(now);
      }
    };
    for (const [i, card] of view.cards.entries())
      card.animate = (frames) => {
        const animation = {
          frames,
          pause() {},
          cancel: () => active.delete(i),
        };
        active.set(i, animation);
        return animation;
      };
    const positions = () =>
      view.cards.map((_, i) => active.get(i)?.currentTime);
    return { ...view, active, advance, positions };
  }

  it.each([2, 3, 4, 7])(
    "retraces the same path with %i photos in both reading directions",
    (n) => {
      for (const dir of ["ltr", "rtl"]) {
        const { stack, swipe, active, advance, positions } = movingStack(
          n,
          dir,
        );
        const sign = dir === "ltr" ? 1 : -1;
        swipe(-120 * sign);
        const forward = positions();
        expect(stack.index).toBe(1);
        advance(500);
        expect(active.size).toBe(0);
        swipe(80 * sign);
        expect(stack.index).toBe(0);
        expect(positions()).toEqual(forward);
        const frames = active.get(0).frames;
        const incoming = frames.at(-2);
        expect(incoming.transform.startsWith("translate(-")).toBe(
          dir === "ltr",
        );
        expect(incoming.zIndex).toBeGreaterThan(frames[0].zIndex);
        expect(frames.at(-3).opacity).toBe(0);
        expect(frames.at(-4).opacity).toBe(0);
        advance(500);
        expect(active.size).toBe(0);
      }
    },
  );

  it("carries release speed into the remaining travel", () => {
    const travel = (time) => {
      const { gesture, advance, positions } = movingStack();
      gesture(
        [
          [-40, time / 2],
          [-80, time],
        ],
        time,
      );
      advance(50);
      return positions()[0];
    };
    expect(travel(60)).toBeLessThan(travel(350));
  });

  it("regrabs at the visible position and cancels every pending frame on teardown", () => {
    const { swipe, stack, advance, positions, active } = movingStack();
    stack.el.dataset.grew = "";
    swipe(-80);
    advance(70);
    const at = positions()[0];
    swipe(80);
    expect(positions()[0]).toBeCloseTo(at + 400);
    expect(stack.index).toBe(0);
    expect(stack.el.dataset.grew).toBeUndefined();
    stack.cancel();
    advance(500);
    expect(active.size).toBe(0);
  });

  it("retains a new press across the last frame of the previous swipe", () => {
    const { track, swipe, event, stack, advance } = movingStack();
    swipe(-80);
    track.onpointerdown(event);
    advance(500);
    const move = { ...event, clientX: 180, timeStamp: 80 };
    track.onpointermove(move);
    track.onpointerup({ ...move, type: "pointerup" });
    expect(stack.index).toBe(0);
  });

  it("keeps the same previous photo when a download arrives mid-turn", () => {
    const { swipe, track, stack, count, advance } = movingStack();
    swipe(80);
    const photo = document.createElement("button");
    track.append(photo);
    stack.grow(true);
    expect(photo.tabIndex).toBe(-1);
    advance(500);
    expect(stack.index).toBe(3);
    expect(photo.dataset.depth).toBe("1");
    expect(count.textContent).toBe("4 / 5");
  });

  it("mirrors touch and keyboard navigation in RTL", () => {
    const { track, stack, swipe } = fixture("rtl");
    swipe(90);
    expect(stack.index).toBe(1);
    track.onkeydown(new KeyboardEvent("keydown", { key: "ArrowLeft" }));
    expect(stack.index).toBe(2);
  });

  it("promotes an exposed photo on tap and lets a front tap open the viewer", () => {
    const { cards, stack } = fixture();
    const tap = (card) =>
      card.dispatchEvent(
        new MouseEvent("click", { bubbles: true, cancelable: true }),
      );
    expect(tap(cards[2])).toBe(false);
    expect(stack.index).toBe(2);
    expect(tap(cards[2])).toBe(true);
    stack.go(3);
    expect(cards[3].dataset.depth).toBe("0");
  });
});
