import { beforeEach, describe, expect, it } from "vitest";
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
    // 1000 - 560 - 400 = 40, inside the margin of 80.
    hook.el.scrollTop = 560;
    hook.el.dispatchEvent(new Event("scroll"));

    hook.el.grow(60);
    await nextTask();

    expect(hook.el.scrollTop).toBe(1060);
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
