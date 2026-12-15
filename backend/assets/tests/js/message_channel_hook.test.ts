import { describe, expect, it, vi } from "vitest";
import MessageChannelHook, {
  mustWarnBeforeLeaving,
  storageWorks,
} from "../../js/hooks/message_channel_hook.js";

type HookContext = {
  el: {
    querySelector: () => null;
    dataset: {
      conversationType?: string;
      conversationId?: string;
      userId?: string;
    };
  };
  connected: boolean;
  conversationType: string;
  conversationId: string;
  userId: string;
  disconnect: ReturnType<typeof vi.fn>;
  connect: ReturnType<typeof vi.fn>;
  tell: ReturnType<typeof vi.fn>;
  startEncryption: ReturnType<typeof vi.fn>;
  seenMessageIds: Set<string>;
  topicFor: typeof MessageChannelHook.topicFor;
};

function buildContext(
  overrides: Partial<HookContext> = {},
  dataset: HookContext["el"]["dataset"] = {},
): HookContext {
  return {
    el: {
      querySelector: () => null,
      dataset: {
        conversationType: dataset.conversationType ?? "direct",
        conversationId: dataset.conversationId ?? "conv-1",
        userId: dataset.userId ?? "user-1",
      },
    },
    connected: false,
    conversationType: "direct",
    conversationId: "conv-1",
    userId: "user-1",
    disconnect: vi.fn(),
    connect: vi.fn(),
    tell: vi.fn(),
    startEncryption: vi.fn(),
    seenMessageIds: new Set(),
    topicFor: MessageChannelHook.topicFor,
    ...overrides,
  };
}

describe("MessageChannelHook", () => {
  it("formats self topic using actor user id", () => {
    const context = buildContext();

    expect(MessageChannelHook.topicFor.call(context, "self", "ignored")).toBe(
      "message:self:user-1",
    );
  });

  it("syncs latest dataset params even when disconnected", () => {
    const context = buildContext();
    context.connected = false;
    context.el.dataset.conversationType = "group";
    context.el.dataset.conversationId = "group-42";
    context.el.dataset.userId = "user-2";

    MessageChannelHook.updated.call(context);

    expect(context.conversationType).toBe("group");
    expect(context.conversationId).toBe("group-42");
    expect(context.userId).toBe("user-2");
    expect(context.disconnect).not.toHaveBeenCalled();
    expect(context.connect).not.toHaveBeenCalled();
  });

  it("reconnects when connected and topic changed", () => {
    const context = buildContext({ connected: true });
    context.el.dataset.conversationType = "direct";
    context.el.dataset.conversationId = "conv-2";

    MessageChannelHook.updated.call(context);

    // The hook leaves the old topic and asks the LiveView for a new token.
    // It cannot connect by itself: the token comes from the server.
    expect(context.disconnect).toHaveBeenCalledTimes(1);
    expect(context.tell).toHaveBeenCalledWith("connect-channel", {});
    expect(context.connect).not.toHaveBeenCalled();
    expect(context.conversationId).toBe("conv-2");
    // A new client core session for the new conversation.
    expect(context.startEncryption).toHaveBeenCalledTimes(1);
  });
});

describe("MessageChannelHook when the outbox cannot load", () => {
  it("puts the waiting text back in the box and tells the page", () => {
    const input = { value: "" };
    const context = {
      waiting: [
        { type: "restore", entries: [] },
        { type: "submit", cid: "a", body: "first" },
        { type: "submit", cid: "b", body: "second" },
      ],
      outboxFailed: false,
      el: { querySelector: () => input },
      tell: vi.fn(),
    };

    MessageChannelHook.outboxDidNotLoad.call(context);

    expect(input.value).toBe("first second");
    expect(context.waiting).toEqual([]);
    expect(context.outboxFailed).toBe(true);
    expect(context.tell).toHaveBeenCalledWith("socket_error", {
      reason: "outbox_unavailable",
    });
  });

  it("holds an event until the outbox is loaded and drops none", async () => {
    const { ready } = await import("../../js/outbox.js");
    await ready;
    const context = {
      waiting: [],
      outboxFailed: false,
      outbox: { entries: [], online: false },
      saveStoredEntries: vi.fn(),
      renderOutbox: vi.fn(),
      settleShown: vi.fn(),
      sendEntry: vi.fn(),
    };

    MessageChannelHook.dispatch.call(context, {
      type: "submit",
      cid: "a",
      body: "hello",
    });
    MessageChannelHook.dispatch.call(context, { type: "online" });

    expect(context.outbox.entries.map((entry) => entry.status)).toEqual([
      "sending",
    ]);
    expect(context.sendEntry).toHaveBeenCalledWith({
      type: "send",
      cid: "a",
      body: "hello",
    });
    expect(context.saveStoredEntries).toHaveBeenLastCalledWith([
      { cid: "a", body: "hello", status: "sending" },
    ]);
  });
});

describe("MessageChannelHook without storage", () => {
  it("finds out when storage refuses a value", () => {
    const refuses = {
      setItem: () => {
        throw new DOMException("denied", "SecurityError");
      },
      removeItem: () => {},
    };
    expect(storageWorks(() => refuses)).toBe(false);
    expect(
      storageWorks(() => {
        throw new DOMException("blocked", "SecurityError");
      }),
    ).toBe(false);
    expect(storageWorks(() => window.localStorage)).toBe(true);
  });

  it("asks before the page closes only when unsent text would be lost", () => {
    const unsent = { entries: [{ cid: "a", status: "queued" }] };
    const failed = { entries: [{ cid: "a", status: "failed" }] };
    const stored = { entries: [{ cid: "a", status: "acked" }] };
    const empty = { entries: [] };

    expect(mustWarnBeforeLeaving(unsent, true)).toBe(true);
    expect(mustWarnBeforeLeaving(failed, true)).toBe(true);
    expect(mustWarnBeforeLeaving(stored, true)).toBe(false);
    expect(mustWarnBeforeLeaving(empty, true)).toBe(false);
    // With storage the text comes back after a reload, so no question.
    expect(mustWarnBeforeLeaving(unsent, false)).toBe(false);
  });
});
