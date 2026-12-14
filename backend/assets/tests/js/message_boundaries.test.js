import { expect, it, vi } from "vitest";
import MessageChannelHook from "../../js/hooks/message_channel_hook.js";
import { MessageMotion } from "../../js/message_motion.js";
import { initialState, ready } from "../../js/outbox.js";

function fixture() {
  const el = document.createElement("main");
  el.dataset.appearance = "meadow";
  el.innerHTML =
    '<div id="messages-scroll-container" data-reading-history><div data-side="incoming"><span data-encrypted-seq="7"></span></div></div>';
  const incoming = vi.fn();
  el.firstElementChild.addEventListener("chat:incoming", incoming);
  const hook = Object.assign(Object.create(MessageChannelHook), {
    el,
    seenMessageIds: new Set(),
    pendingArrivals: new Set(),
    tell: vi.fn(),
    notify: vi.fn(),
    sendAcknowledgment: vi.fn(),
  });
  return { el, hook, incoming };
}
const payload = { message_id: "fresh", message_seq: 7, kind: "application" };
it.each(["cutout", "homelab", "plain", "without artwork"])(
  "announces a newly readable arrival once after switching to %s",
  async (theme) => {
    const { el, hook, incoming } = fixture();
    if (theme !== "without artwork") hook.motion = new MessageMotion(el);
    try {
      hook.receiveMessage(payload);
      el.dataset.appearance = theme;
      await Promise.resolve();
      expect(incoming).not.toHaveBeenCalled();
      hook.fillText(7, "hello");
      hook.receiveMessage(payload);
      hook.fillText(7, "hello");
      expect(incoming).toHaveBeenCalledOnce();
    } finally {
      hook.motion?.destroy();
    }
  },
);

it.each(["outgoing", "hidden", "history", "conversation switch"])(
  "excludes %s from incoming notifications",
  (scenario) => {
    const { el, hook, incoming } = fixture();
    if (scenario !== "history") hook.receiveMessage(payload);
    if (scenario === "outgoing")
      el.querySelector("[data-side]").dataset.side = "outgoing";
    if (scenario === "conversation switch") {
      Object.assign(hook, {
        conversationType: "direct",
        conversationId: "a",
        startEncryption: vi.fn(),
        restoreOutbox: vi.fn(),
        mountFiles: vi.fn(),
      });
      el.dataset.conversationId = "b";
      hook.updated();
    }
    hook.fillText(7, scenario === "hidden" ? { hidden: true } : "hello");
    expect(incoming).not.toHaveBeenCalled();
    expect(hook.pendingArrivals.size).toBe(0);
  },
);

it.each(["motion", "renderer", "none"])(
  "hands accepted text to delivery once despite a fault in %s",
  async (fault) => {
    await ready;
    const { hook } = fixture();
    const fail = () => {
      throw Error("visual fault");
    };
    const report = vi.spyOn(console, "error").mockImplementation(() => {});
    try {
      Object.assign(hook, {
        outbox: { ...initialState(), online: true },
        saveStoredEntries: vi.fn(),
        motion: { submitting: fault === "motion" ? fail : vi.fn() },
        renderOutbox: fault === "renderer" ? fail : vi.fn(),
        sendEntry: vi.fn(),
      });
      hook.dispatch({ type: "submit", cid: "m1", body: "confirmed", at: 1 });
      expect(hook.sendEntry).toHaveBeenCalledExactlyOnceWith({
        type: "send",
        cid: "m1",
        body: "confirmed",
      });
      expect(hook.saveStoredEntries).toHaveBeenCalledBefore(hook.sendEntry);
      expect(report).toHaveBeenCalledTimes(fault === "none" ? 0 : 1);
    } finally {
      report.mockRestore();
    }
  },
);
