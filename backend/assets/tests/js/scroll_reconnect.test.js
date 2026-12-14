import { expect, it, vi } from "vitest";
import ChatScrollHook from "../../js/hooks/chat_scroll_hook.js";
import MessageChannelHook from "../../js/hooks/message_channel_hook.js";
import { initialState, ready } from "../../js/outbox.js";

// Allow both hooks to observe the same DOM mutation before asserting.
const nextTask = () => new Promise((resolve) => setTimeout(resolve, 0));

it.each([false, true])(
  "reconnecting with queued text respects follow mode (%s)",
  async (following) => {
    await ready;
    const pane = document.createElement("div");
    pane.id = "messages-scroll-container";
    pane.innerHTML = `
      <div id="outbox"></div>
      <template id="outbox-entry-template">
        <div><span data-outbox-body></span></div>
      </template>
    `;
    // jsdom needs synthetic dimensions. The extra height models a rewrap.
    let height = 1800;
    Object.defineProperties(pane, {
      clientHeight: { value: 300 },
      scrollHeight: { get: () => height },
    });
    document.body.append(pane);
    const scroll = Object.assign(Object.create(ChatScrollHook), { el: pane });
    const channel = Object.assign(Object.create(MessageChannelHook), {
      el: pane,
      outbox: initialState(),
      saveStoredEntries: vi.fn(),
      sendEntry: vi.fn(),
    });
    scroll.mounted();
    try {
      channel.dispatch({ type: "submit", cid: "one", body: "hello", at: 1 });
      await nextTask();
      expect(channel.outbox.entries[0].status).toBe("queued");
      if (!following) {
        pane.scrollTop = 120;
        pane.dispatchEvent(new Event("scroll"));
      }
      expect(scroll.follows).toBe(following);
      // A real rewrap changes size. Reconnecting alone no longer
      // replaces the pending row to trigger a mutation.
      height += 30;
      scroll.reflow();
      channel.dispatch({ type: "online" });
      await nextTask();
      expect(channel.sendEntry).toHaveBeenCalledOnce();
      expect(channel.outbox.entries[0].status).toBe("sending");
      expect(pane.querySelector("[data-outbox-body]").textContent).toBe(
        "hello",
      );
      expect(pane.scrollTop).toBe(following ? height : 120);
    } finally {
      scroll.destroyed();
      pane.remove();
    }
  },
);

it("keeps the same pending bubble until the matching text is readable", async () => {
  await ready;
  const el = document.createElement("div");
  el.innerHTML = `
    <div id="messages-list"></div>
    <div id="outbox"></div>
    <template id="outbox-entry-template">
      <div data-side="outgoing"><span data-outbox-body></span></div>
    </template>
  `;
  const chat = Object.assign(Object.create(MessageChannelHook), {
    el,
    outbox: initialState(),
    saveStoredEntries: vi.fn(),
    sendEntry: vi.fn(),
  });
  chat.dispatch({ type: "online" });
  chat.dispatch({ type: "submit", cid: "one", body: "hello", at: 1 });
  const pending = el.querySelector("[data-outbox-body]");
  chat.dispatch({ type: "ack", cid: "one" });
  expect(el.querySelector("[data-outbox-body]")).toBe(pending);
  const list = el.querySelector("#messages-list");
  list.innerHTML = `<div data-side="outgoing" data-client-id="one">
    <span data-encrypted-seq="1"></span></div>`;
  chat.settleShown();
  expect(el.querySelector("[data-outbox-body]")).toBe(pending);
  chat.fillSlot(list.querySelector("span"), "hello");
  expect(list.textContent.trim()).toBe("hello");
  expect(el.querySelector("[data-outbox-body]")).toBeNull();
});
