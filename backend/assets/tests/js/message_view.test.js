import { expect, it, vi } from "vitest";
import MessageChannelHook from "../../js/hooks/message_channel_hook";
import { MessageView } from "../../js/message_view";

function thread() {
  const el = document.createElement("main");
  el.innerHTML = `<div id="messages-scroll-container"><div id="messages-list">
    <div data-side="incoming" data-client-id="a"><span data-encrypted-seq="7"></span></div>
  </div></div>`;
  const hook = Object.assign(Object.create(MessageChannelHook), {
    el,
    pendingArrivals: new Set([7]),
    motion: { filled: vi.fn() },
    tell: vi.fn(),
  });
  const incoming = vi.fn();
  el.firstChild.addEventListener("chat:incoming", incoming);
  return { hook, incoming, slot: el.querySelector("span") };
}

it("revises text in place without a second entrance or alert", () => {
  const { hook, slot, incoming } = thread();
  hook.fillText(7, "first");
  hook.fillText(7, { text: "<b>second</b>", revision: 9, edited: true });
  hook.fillText(7, { text: "late", revision: 8 });
  hook.fillText(7, "first");
  expect(slot.textContent).toBe("<b>second</b>");
  expect(slot.querySelector("b")).toBeNull();
  expect(incoming).toHaveBeenCalledOnce();
  expect(hook.motion.filled).toHaveBeenCalledOnce();
});

it("does not roll a file back to a preview after a late history read", () => {
  const { hook } = thread();
  hook.showAttachment = vi.fn();
  const attachment = { caption: "Beach", blob: null };
  hook.fillText(7, { attachment });
  hook.fillText(7, {
    attachment: { ...attachment, blob: "original" },
    revision: 9,
  });
  hook.fillText(7, { attachment });
  expect(hook.showAttachment).toHaveBeenCalledTimes(2);
});

it("ignores a pending history read when the conversation changes", async () => {
  const { hook, slot, incoming } = thread();
  let finish;
  const text = vi.fn(
    () =>
      new Promise((resolve) => {
        finish = resolve;
      }),
  );
  hook.secure = Promise.resolve({ text });
  hook.fillAll();
  await Promise.resolve();
  hook.secure = Promise.resolve({});
  finish("other conversation");
  await Promise.resolve();
  expect(slot.textContent).toBe("");
  expect(incoming).not.toHaveBeenCalled();
});

it("removes the content immediately and refuses late fills after erasure", () => {
  const { hook, slot } = thread();
  hook.fillText(7, "private");
  hook.eraseMessage({
    message_seq: 7,
    client_message_id: "a",
    kind: "tombstone",
  });
  hook.fillText(7, { text: "late", revision: 10 });
  expect(slot.textContent).toBe("");
  expect(hook.tell).toHaveBeenCalledOnce();
});

it("resolves a reply against this conversation's latest visible target", () => {
  const view = new MessageView();
  const other = new MessageView();
  other.apply(7, "a", "elsewhere");
  const reply = view.apply(8, "b", { text: "when?", reply: "a" });
  expect(view.byId(reply.reply)).toBeUndefined();
  view.apply(7, "a", "first");
  expect(view.byId(reply.reply).text).toBe("first");
  const reactions = { "🌱": ["ben", "ann"] };
  view.apply(7, "a", {
    text: "later",
    revision: 9,
    edited: true,
    reactions,
    mentions: ["ann"],
  });
  expect(view.byId(reply.reply)).toMatchObject({
    text: "later",
    edited: true,
    reactions,
    mentions: ["ann"],
  });
  view.apply(7, "a", {
    text: "later",
    revision: 10,
    edited: true,
    reactions: {},
  });
  expect(view.byId(reply.reply).reactions).toEqual({});
  view.erase(7);
  expect(view.byId(reply.reply)).toBeUndefined();
  expect(other.byId("a").text).toBe("elsewhere");
});

it("rejects reassigned identities and hides continuation rows from lookups", () => {
  const view = new MessageView();
  view.apply(7, "a", "first");
  view.apply(7, "b", { text: "changed", revision: 8 });
  view.apply(8, "a", "other");
  view.apply(9, "c", { hidden: true });
  expect(view.byId("a").text).toBe("first");
  expect(view.byId("b")).toBeUndefined();
  expect(view.byId("c")).toBeUndefined();
  view.forget(7);
  expect(view.byId("a")).toBeUndefined();
  expect(view.get(7)).toBeUndefined();
});

it("checks every five-step order of original, revisions, replay and erasure", () => {
  // Independent oracle over the prefix, including duplicate deliveries.
  const events = [7, 8, 9, 10, null];
  let checked = 0;
  for (let trace = 0; trace < events.length ** 5; trace++) {
    const view = new MessageView();
    const prefix = [];
    let code = trace;
    for (let i = 0; i < 5; i++) {
      const revision = events[code % events.length];
      code = Math.floor(code / events.length);
      prefix.push(revision);
      if (revision === null) view.erase(7);
      else view.apply(7, "a", { text: String(revision), revision });
      const expected = prefix.includes(null)
        ? undefined
        : String(Math.max(...prefix));
      if (view.byId("a")?.text !== expected)
        throw new Error(JSON.stringify(prefix));
      checked++;
    }
  }
  expect(checked).toBe(15625);
});

it("does not replace the text node or replay motion for a reaction", () => {
  const { hook, slot } = thread();
  hook.fillText(7, "first");
  const text = slot.firstChild;
  hook.fillText(7, {
    text: "first",
    revision: 8,
    reactions: { "🌱": ["ann"] },
  });
  expect(slot.firstChild).toBe(text);
  expect(hook.messages.byId("a").reactions).toEqual({ "🌱": ["ann"] });
  expect(hook.motion.filled).toHaveBeenCalledOnce();
});

it("updates a caption through a late download without replacing a focused control", async () => {
  const { hook, slot } = thread();
  const file = Promise.withResolvers();
  const chat = { blur: async () => null, file: vi.fn(() => file.promise) };
  hook.objectUrl = () => "blob:test";
  hook.secure = Promise.resolve(chat);
  const attachment = {
    caption: "one",
    name: "menu.pdf",
    mime: "application/pdf",
    blob: "full",
    size: 1,
  };
  hook.fillText(7, { attachment, text: "one" });
  await vi.waitFor(() => expect(chat.file).toHaveBeenCalledOnce());
  hook.fillText(7, { attachment, text: "two", revision: 8 });
  expect(slot.querySelector("[data-attachment-caption]").textContent).toBe(
    "two",
  );
  file.resolve(new Uint8Array([0]));
  await vi.waitFor(() => expect(slot.querySelector("a")).not.toBeNull());
  expect(slot.querySelector("[data-attachment-caption]").textContent).toBe(
    "two",
  );
  document.body.append(hook.el);
  try {
    const link = slot.querySelector("a");
    link.focus();
    hook.fillText(7, { attachment, text: "", revision: 9 });
    expect(slot.querySelector("[data-attachment-caption]")).toBeNull();
    expect(document.activeElement).toBe(link);
    expect(chat.file).toHaveBeenCalledOnce();
  } finally {
    hook.el.remove();
  }
});

it("ignores an old result when the replacement slot has a different ID", () => {
  const { hook, slot } = thread();
  hook.fillText(7, "original");
  slot.parentNode.dataset.clientId = "b";
  const replacement = document.createElement("span");
  replacement.dataset.encryptedSeq = "7";
  slot.replaceWith(replacement);
  hook.fillText(7, null);
  expect(replacement.textContent).toBe("");
});

it("accepts only additive file updates from a tab without revision numbers", () => {
  const view = new MessageView();
  view.apply(7, "a", { attachment: { blob: null } });
  view.apply(7, "a", { attachment: { blob: "full" } });
  view.apply(7, "a", { attachment: { blob: null, display: {} } });
  expect(view.byId("a").attachment.blob).toBe("full");
});

it("ignores an erasure for another message at the same position", () => {
  const { hook, slot } = thread();
  hook.fillText(7, "current");
  hook.eraseMessage({ message_seq: 7, client_message_id: "old" });
  expect(slot.textContent).toBe("current");
  expect(hook.tell).not.toHaveBeenCalledWith("entry_erased", expect.anything());
});

it("leaves a reconnecting channel before reusing a position in another chat", () => {
  const { hook, slot } = thread();
  const previous = { leave: vi.fn() };
  const socket = { disconnect: vi.fn() };
  Object.assign(hook, {
    channel: previous,
    socket,
    conversationType: "group",
    conversationId: "old",
    connected: false,
    seenMessageIds: new Set(["previous"]),
    dispatch: vi.fn(),
    startEncryption: vi.fn(),
    restoreOutbox: vi.fn(),
    mountFiles: vi.fn(),
    motion: null,
  });
  hook.el.dataset.conversationId = "new";
  hook.updated();
  expect(previous.leave).toHaveBeenCalledOnce();
  expect(socket.disconnect).toHaveBeenCalledOnce();
  expect(hook.channel).toBeNull();
  expect(hook.seenMessageIds.size).toBe(0);
  expect(hook.tell).toHaveBeenCalledWith("connect-channel", {});
  hook.fillText(7, "new chat");
  expect(slot.textContent).toBe("new chat");
});
