import { describe, expect, it, vi } from "vitest";
import { bindStack } from "../../js/photo_stack";

function fixture(dir = "ltr") {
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
  bindStack(stack, track, count, () => false);
  const event = {
    isPrimary: true,
    button: 0,
    pointerId: 1,
    clientX: 100,
    clientY: 50,
    timeStamp: 0,
  };
  const swipe = (dx, dy = 0, end = "pointerup") => {
    track.onpointerdown(event);
    track.onpointermove({
      ...event,
      clientX: 100 + dx,
      clientY: 50 + dy,
      timeStamp: 200,
    });
    // On touch the button loses capture as the parent takes over.
    track.onlostpointercapture({ ...event, target: cards[0] });
    track[`on${end}`]({ ...event, type: end, timeStamp: 320 });
  };
  return { cards, count, stack, track, swipe };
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
