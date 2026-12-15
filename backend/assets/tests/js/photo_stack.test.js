import { describe, expect, it, vi } from "vitest";
import { bindStack } from "../../js/photo_stack";

function fixture(dir = "ltr", motion = false) {
  const el = document.createElement("span");
  el.dir = dir;
  el.innerHTML = '<span class="ac-slides"></span><span></span>';
  const track = el.firstElementChild;
  const count = el.lastElementChild;
  const cards = Array.from({ length: 4 }, () => {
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

  function movingStack() {
    const { cards, stack, swipe, track, event, gesture } = fixture("ltr", true);
    stack.el.dataset.grew = "";
    const active = new Set();
    for (const card of cards)
      card.animate = (frames, options) => {
        const animation = {
          frames,
          options,
          card,
          pause: vi.fn(),
          cancel: () => active.delete(animation),
        };
        active.add(animation);
        return animation;
      };
    return { active, track, stack, swipe, event, gesture };
  }

  it("carries release speed into the turn and passes behind at clearance", () => {
    const release = (time) => {
      const { active, gesture } = movingStack();
      gesture(
        [
          [-40, time / 2],
          [-80, time],
        ],
        time,
      );
      return [...active].find((a) => a.id === "photo-flight");
    };
    const fast = release(60);
    const slow = release(350);
    expect(fast.options.duration).toBeLessThan(slow.options.duration);
    const [start, out, back, end] = fast.frames;
    expect(start.easing).not.toBe(slow.frames[0].easing);
    expect(out.transform).toBe(back.transform);
    expect(out.offset).toBe(back.offset);
    expect(out.zIndex).toBeGreaterThan(back.zIndex);
    expect(end.visibility).toBe("visible");
    expect(end.transform).toBeUndefined();
  });

  it("lets the first card finish moving during a second swipe", () => {
    const { active, swipe } = movingStack();
    swipe(-80);
    const first = [...active].find((a) => a.id === "photo-flight");
    swipe(-80);
    expect(active.has(first)).toBe(true);
    expect([...active].filter((a) => a.id === "photo-flight")).toHaveLength(2);
  });

  it("keeps a turn in flight on retouch and does not replay photo arrival", () => {
    const { active, track, stack, swipe, event } = movingStack();
    swipe(-80);
    expect(stack.el.dataset.grew).toBeUndefined();
    const turning = active.size;
    expect(turning).toBeGreaterThan(0);
    track.onpointerdown(event);
    expect(active.size).toBe(turning);
    stack.cancel();
    expect(active.size).toBe(0);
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
