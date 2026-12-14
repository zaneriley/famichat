import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import MessageChannelHook from "../../js/hooks/message_channel_hook.js";
import { MessageMotion } from "../../js/message_motion.js";

describe("message entrances", () => {
  let chat, motion, row, slot, animate, media;
  beforeEach(() => {
    media = Object.assign(new EventTarget(), { matches: true });
    vi.stubGlobal("matchMedia", () => media);
    chat = document.createElement("div");
    chat.dataset.appearance = "meadow";
    chat.innerHTML = `<div id="messages-scroll-container">
      <div data-side="incoming" data-client-id="local">
        <div data-message-body><span data-encrypted-seq="7"></span></div>
      </div></div>`;
    row = chat.querySelector("[data-side]");
    slot = row.querySelector("span");
    animate = vi.fn(() => ({ cancel: vi.fn() }));
    slot.parentElement.animate = animate;
    motion = new MessageMotion(chat);
  });
  afterEach(() => {
    motion.destroy();
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  it("ignores history and plays once when a live push becomes readable", () => {
    motion.filled(slot);
    expect(animate).not.toHaveBeenCalled();
    motion.receiving(7);
    expect(animate).not.toHaveBeenCalled();
    motion.filled(slot);
    motion.filled(slot);
    expect(animate).toHaveBeenCalledOnce();
  });

  it("waits for decrypted text and ignores a duplicate channel push", () => {
    const channel = Object.assign(Object.create(MessageChannelHook), {
      el: chat,
      motion,
      seenMessageIds: new Set(),
      pendingArrivals: new Set(),
      tell: vi.fn(),
      notify: vi.fn(),
      sendAcknowledgment: vi.fn(),
    });
    const payload = { message_id: "test", message_seq: 7, kind: "application" };
    channel.receiveMessage(payload);
    expect(animate).not.toHaveBeenCalled();
    channel.fillText(7, "hello");
    expect(slot.textContent).toBe("hello");
    channel.receiveMessage(payload);
    // Even a replacement node must not replay this delivery.
    motion.filled(slot);
    expect(animate).toHaveBeenCalledOnce();
  });

  it("moves earlier messages once per live batch and skips unrelated resizes", () => {
    const pane = chat.firstElementChild;
    Object.defineProperty(pane, "clientHeight", { value: 400 });
    const previous = document.createElement("div");
    previous.innerHTML = '<div data-side="outgoing"></div>';
    previous.getBoundingClientRect = () => ({ height: 44, bottom: 300 });
    previous.firstElementChild.animate = animate;
    const item = document.createElement("div");
    item.className = "ac-chat-item";
    item.append(row);
    pane.append(previous, item);
    const shift = () =>
      pane.dispatchEvent(new CustomEvent("chat:shift", { detail: 48 }));
    shift();
    expect(animate).not.toHaveBeenCalled();
    motion.receiving(7);
    motion.filled(slot);
    shift();
    shift();
    expect(animate).toHaveBeenCalledTimes(2);
    expect(animate.mock.calls[1][0][0].transform).toBe("translateY(48px)");
    media.matches = false;
    media.dispatchEvent(new Event("change"));
    expect(animate.mock.results[1].value.cancel).toHaveBeenCalledOnce();
    motion.receiving(8);
    slot.dataset.encryptedSeq = "8";
    motion.filled(slot);
    shift();
    expect(animate).toHaveBeenCalledTimes(2);
  });

  it("leaves arrival notification to the channel when motion is disabled", () => {
    const incoming = vi.fn();
    chat.firstElementChild.addEventListener("chat:incoming", incoming);
    media.matches = false;
    motion.filled(slot);
    motion.receiving(7);
    expect(incoming).not.toHaveBeenCalled();
    motion.filled(slot);
    motion.filled(slot);
    row.dataset.side = "outgoing";
    motion.receiving(7);
    motion.filled(slot);
    expect(incoming).not.toHaveBeenCalled();
    expect(animate).not.toHaveBeenCalled();
  });

  it("mirrors the entrance in RTL independently of the message text", () => {
    chat.dir = "rtl";
    slot.dir = "ltr";
    motion.receiving(7);
    motion.filled(slot);
    expect(animate.mock.calls[0][0][0].transform).toMatch(/^translate\(\d/);
  });

  it("continues from the outbox time on replacement and consumes the send", () => {
    const clock = vi.spyOn(performance, "now").mockReturnValue(100);
    row.dataset.side = "outgoing";
    motion.pending(row);
    expect(animate).not.toHaveBeenCalled();
    motion.submitting("local");
    motion.pending(row);
    clock.mockReturnValue(170);
    motion.receiving(7);
    motion.filled(slot);
    motion.filled(slot);
    motion.pending(row);
    expect(animate).toHaveBeenCalledTimes(2);
    expect(animate.mock.calls[1][1].delay).toBe(-70);
  });

  it("skips stale pushes, late acknowledgments, and restored sends", () => {
    const clock = vi.spyOn(performance, "now").mockReturnValue(0);
    motion.receiving(7);
    motion.submitting("local");
    clock.mockReturnValue(3000);
    motion.filled(slot);
    row.dataset.side = "outgoing";
    motion.filled(slot);
    motion.reset();
    motion.pending(row);
    expect(animate).not.toHaveBeenCalled();
  });

  it("protects readers and respects the system motion preference", () => {
    const pane = chat.firstElementChild;
    pane.setAttribute("data-reading-history", "");
    motion.receiving(7);
    pane.removeAttribute("data-reading-history");
    motion.filled(slot);
    expect(animate).not.toHaveBeenCalled();
    motion.receiving(7);
    motion.filled(slot);
    media.matches = false;
    media.dispatchEvent(new Event("change"));
    expect(animate.mock.results[0].value.cancel).toHaveBeenCalledOnce();
    motion.receiving(7);
    motion.filled(slot);
    expect(animate).toHaveBeenCalledOnce();
  });

  it("cancels active motion when switching to Plain", async () => {
    motion.enter(row);
    chat.dataset.appearance = "plain";
    await Promise.resolve();
    expect(animate.mock.results[0].value.cancel).toHaveBeenCalledOnce();
    motion.enter(row);
    expect(animate).toHaveBeenCalledOnce();
  });

  it("leaves delivery independent of the browser animation API", () => {
    animate.mockImplementation(() => {
      throw new Error("unavailable");
    });
    motion.submitting("local");
    expect(() => motion.pending(row)).not.toThrow();
  });
});
