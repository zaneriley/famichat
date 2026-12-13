import { beforeEach, describe, expect, it, vi } from "vitest";
import ChatScrollHook from "../../js/hooks/chat_scroll_hook.js";

// jsdom has no layout, so the test gives the list its sizes.
function buildList({ scrollHeight, clientHeight }) {
  const el = document.createElement("div");
  let height = scrollHeight;
  Object.defineProperty(el, "scrollHeight", { get: () => height });
  Object.defineProperty(el, "clientHeight", { get: () => clientHeight });
  el.grow = (by) => {
    height += by;
    el.append(document.createElement("div"));
  };
  document.body.append(el);
  return el;
}

// A MutationObserver callback runs after the current task.
const nextTask = () => new Promise((resolve) => setTimeout(resolve, 0));

describe("ChatScrollHook", () => {
  let hook;

  beforeEach(() => {
    document.body.replaceChildren();
    hook = Object.create(ChatScrollHook);
    hook.el = buildList({ scrollHeight: 1000, clientHeight: 400 });
    hook.mounted();
  });

  it("opens at the newest message", () => {
    expect(hook.el.scrollTop).toBe(1000);
  });

  it("follows a new message when the person is at the bottom", async () => {
    hook.el.grow(60);
    await nextTask();

    expect(hook.el.scrollTop).toBe(1060);
  });

  it("does not move a person who reads old messages", async () => {
    hook.el.scrollTop = 100;
    hook.el.dispatchEvent(new Event("scroll"));

    hook.el.grow(60);
    await nextTask();

    expect(hook.el.scrollTop).toBe(100);
  });

  it("follows again after the person comes back to the bottom", async () => {
    hook.el.scrollTop = 100;
    hook.el.dispatchEvent(new Event("scroll"));
    hook.el.scrollTop = 599;
    hook.el.dispatchEvent(new Event("scroll"));

    hook.el.grow(60);
    await nextTask();

    expect(hook.el.scrollTop).toBe(1060);
  });

  it("holds a short upward scroll until an explicit jump", async () => {
    hook.el.scrollTop = 545;
    hook.el.dispatchEvent(new Event("scroll"));
    hook.el.grow(56);
    await nextTask();
    expect(hook.el.scrollTop).toBe(545);
    hook.el.dispatchEvent(new Event("chat:latest"));
    expect(hook.el.scrollTop).toBe(1056);
    expect(hook.el.hasAttribute("data-reading-history")).toBe(false);
  });

  it("restores only the remaining offset after reflow while reading", () => {
    const row = document.createElement("div");
    row.id = "message-25";
    row.className = "ac-chat-item";
    hook.list = hook.el.appendChild(document.createElement("div"));
    hook.list.append(row);
    const doc = row.ownerDocument;
    const previous = doc.elementFromPoint;
    doc.elementFromPoint = () => row;
    let top = 12;
    row.getBoundingClientRect = () => ({ top });
    try {
      hook.el.scrollTop = 100;
      hook.el.dispatchEvent(new Event("scroll"));
      top = 212;
      hook.reflow();
      expect(hook.el.scrollTop).toBe(300);
      top = 12;
      hook.reflow();
      expect(hook.el.scrollTop).toBe(300);
      row.remove();
      doc.elementFromPoint = () => null;
      hook.reflow();
      expect(hook.el.scrollTop).toBe(300);
    } finally {
      doc.elementFromPoint = previous;
    }
  });

  it("stops when the page goes away", async () => {
    hook.destroyed();
    hook.el.scrollTop = 0;

    hook.el.grow(60);
    await nextTask();

    expect(hook.el.scrollTop).toBe(0);
  });
});

it("follows keyboard resize and pan in one frame without fighting pinch zoom", () => {
  const viewport = Object.assign(new EventTarget(), {
    height: 852,
    offsetTop: 0,
    scale: 1,
  });
  const frame = vi.fn(() => 1);
  const cancel = vi.fn();
  vi.stubGlobal("visualViewport", viewport);
  vi.stubGlobal("requestAnimationFrame", frame);
  vi.stubGlobal("cancelAnimationFrame", cancel);
  const hook = Object.create(ChatScrollHook);
  hook.el = buildList({ scrollHeight: 1000, clientHeight: 400 });
  const measure = () =>
    ["--chat-top", "--chat-height"].map((name) =>
      document.documentElement.style.getPropertyValue(name),
    );
  try {
    hook.mounted();
    expect(measure()).toEqual(["0px", "852px"]);
    viewport.height = 354;
    viewport.dispatchEvent(new Event("resize"));
    viewport.offsetTop = 146;
    viewport.dispatchEvent(new Event("scroll"));
    expect(frame).toHaveBeenCalledTimes(1);
    frame.mock.lastCall[0]();
    expect(measure()).toEqual(["146px", "354px"]);

    viewport.scale = 2;
    viewport.height = 177;
    viewport.dispatchEvent(new Event("resize"));
    frame.mock.lastCall[0]();
    expect(measure()).toEqual(["146px", "354px"]);

    Object.assign(viewport, { scale: 1, height: 852, offsetTop: 0 });
    window.dispatchEvent(new Event("pageshow"));
    frame.mock.lastCall[0]();
    expect(measure()).toEqual(["0px", "852px"]);

    viewport.dispatchEvent(new Event("scroll"));
    hook.destroyed();
    expect(cancel).toHaveBeenCalledWith(1);
    expect(measure()).toEqual(["", ""]);
    frame.mockClear();
    viewport.dispatchEvent(new Event("resize"));
    viewport.dispatchEvent(new Event("scroll"));
    window.dispatchEvent(new Event("pageshow"));
    expect(frame).not.toHaveBeenCalled();
  } finally {
    vi.unstubAllGlobals();
    hook.el.remove();
  }
});

it("defers burst measurements until layout and scrolls once per resize batch", async () => {
  let resize;
  vi.stubGlobal(
    "ResizeObserver",
    class {
      constructor(callback) {
        resize = callback;
      }
      observe() {}
      disconnect() {}
    },
  );
  const el = buildList({ scrollHeight: 1000, clientHeight: 400 });
  const hook = Object.assign(Object.create(ChatScrollHook), { el });
  const scroll = vi.spyOn(el, "scrollTop", "set");
  try {
    hook.mounted();
    el.scrollTop = 600;
    scroll.mockClear();
    for (let i = 0; i < 5; i++) el.grow(45);
    await nextTask();
    expect(scroll).not.toHaveBeenCalled();
    resize([]);
    expect(scroll).toHaveBeenCalledOnce();
    expect(scroll).toHaveBeenCalledWith(1225);
  } finally {
    hook.destroyed();
    scroll.mockRestore();
    vi.unstubAllGlobals();
    el.remove();
  }
});
