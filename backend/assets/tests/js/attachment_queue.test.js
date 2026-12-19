import { beforeAll, describe, expect, it, vi } from "vitest";
import { PrepareError } from "../../js/attachments";
import MessageChannelHook from "../../js/hooks/message_channel_hook";
import { initialState, ready } from "../../js/outbox";

beforeAll(() => ready);

function build(send, pending = new Map()) {
  const root = document.createElement("div");
  root.innerHTML = `<div id="messages-list"></div><textarea id="message-input"></textarea>
    <input type="file" multiple id="attach-input">
    <div id="attach-status" data-fallback="File">
      <div data-file-list></div>
      <template><div><bdi data-file-name></bdi><bdi data-file-size></bdi>
      <span data-when="sending">Sending</span><bdi data-file-caption></bdi>
      <button data-file-retry></button><button data-file-remove></button></div></template>
    </div>`;
  const chat = {
    pendingFiles: async () => Array.from(pending.values()),
    pendingFile: async (cid) => pending.get(cid),
    savePending: async (record, updateOnly) => {
      if (!updateOnly || pending.has(record.cid))
        pending.set(record.cid, record);
    },
    removePending: async (cid) => pending.delete(cid),
    sendFile: (cid, file, caption, announce) =>
      send(file, caption, announce, cid),
    send: vi.fn(),
  };
  const hook = {
    ...MessageChannelHook,
    el: root,
    secure: Promise.resolve(chat),
    outbox: initialState(),
    saveStoredEntries: vi.fn(),
    loadStoredEntries: () => [],
    waiting: [],
  };
  hook.mountFiles();
  hook.dispatch({ type: "online" });
  const queue = hook.files;
  const pick = (...names) => {
    Object.defineProperty(queue.picker, "files", {
      configurable: true,
      value: names.map((name) => new File(["hello"], name)),
    });
    queue.picker.dispatchEvent(new Event("change"));
  };
  return {
    queue,
    hook,
    chat,
    pending,
    pick,
    first: () => queue.list.firstElementChild,
  };
}

describe("attachment composer", () => {
  it("keeps the file type visible when a long draft name is clipped", () => {
    const { pick, first } = build(vi.fn());
    pick("日曜日のハイキングとバスの時刻表・改訂版.pdf");
    expect(first().querySelector("[data-file-size]").textContent).toBe(
      "PDF · 5 B",
    );
  });

  it.each(["", "words"])(
    "hands both files to delivery once with caption '%s' if rendering fails",
    async (caption) => {
      const send = vi.fn();
      const { queue, hook, chat, pick } = build(send);
      pick("one", "two");
      hook.renderOutbox = () => {
        throw Error("visual fault");
      };
      const report = vi.spyOn(console, "error").mockImplementation(() => {});
      try {
        expect(queue.submit(caption)).toBe(true);
        expect(queue.submit(caption)).toBe(false);
        await vi.waitFor(() => expect(queue.list.children).toHaveLength(0));
        expect(
          send.mock.calls.map(([file, text]) => [file.name, text]),
        ).toEqual([
          ["one", caption],
          ["two", ""],
        ]);
        expect(chat.send).not.toHaveBeenCalled();
        expect(report).toHaveBeenCalled();
      } finally {
        report.mockRestore();
      }
    },
  );

  it("lets someone remove a selection before submitting, then sends the caption once", async () => {
    const send = vi.fn();
    const { queue, pick, first } = build(send);
    pick("no", "<b>pic.jpg", "pic.jpg");
    expect(send).not.toHaveBeenCalled();
    first().querySelector("[data-file-remove]").click();
    expect(first().querySelector("b")).toBeNull();
    expect(queue.list.children).toHaveLength(2);
    expect(queue.submit("hi")).toBe(true);
    expect(queue.submit("hi")).toBe(false);
    await vi.waitFor(() => expect(first()).toBeNull());
    expect(send.mock.calls.map(([f, c]) => [f.name, c])).toEqual([
      ["<b>pic.jpg", "hi"],
      ["pic.jpg", ""],
    ]);
  });

  it("keeps a failed caption beside its file across another send and a new draft", async () => {
    let fail;
    const send = vi.fn().mockImplementationOnce(
      () =>
        new Promise((_, no) => {
          fail = no;
        }),
    );
    const { queue, pick, first } = build(send);
    pick("a");
    queue.submit("first");
    pick("b");
    queue.submit("second");
    queue.input.value = "third";
    await vi.waitFor(() => expect(send).toHaveBeenCalledTimes(1));
    fail(new Error());
    await vi.waitFor(() => expect(queue.list.childElementCount).toBe(1));
    expect(first().dataset.state).toBe("failed");
    expect(first().querySelector("[data-file-caption]").textContent).toBe(
      "first",
    );
    first().querySelector("[data-file-retry]").click();
    await vi.waitFor(() => expect(first()).toBeNull());
    expect(send.mock.calls.map(([, c]) => c)).toEqual([
      "first",
      "second",
      "first",
    ]);
    expect(queue.input.value).toBe("third");
  });

  it("does not offer a duplicate send after a preview has already gone out", async () => {
    const { queue, pick, first } = build(async (_, __, announced) => {
      announced();
      throw new Error();
    });
    pick("a");
    queue.submit("");
    await vi.waitFor(() => expect(first().dataset.state).toBe("partial"));
    expect(first().querySelector("[data-file-retry]").hidden).toBe(true);
  });

  it.each(["family_limit", "too_large", "cannot_prepare", "unusual_movie"])(
    "keeps the %s explanation on the right file",
    async (code) => {
      const { queue, pick, first } = build(async () => {
        throw new PrepareError(code);
      });
      pick("a");
      queue.submit("words");
      await vi.waitFor(() => expect(first().dataset.state).toBe(code));
      expect(first().querySelector("[data-file-remove]").hidden).toBe(false);
    },
  );

  it.each(["", "new draft"])(
    "recovers an unsent caption when the draft is %j",
    async (draft) => {
      const { queue, pick, first } = build(async () => {
        throw new PrepareError("too_large");
      });
      pick("a");
      queue.submit("caption");
      queue.input.value = draft;
      await vi.waitFor(() => expect(first().dataset.state).toBe("too_large"));
      first().querySelector("[data-file-remove]").click();
      expect(queue.input.value).toBe(draft || "caption");
      await vi.waitFor(() => expect(first()).toBeNull());
    },
  );

  it("reserves the batch before later text, without serializing filenames as text", async () => {
    let finish;
    const send = vi.fn().mockImplementationOnce(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    );
    const { hook, queue, pick, chat, pending } = build(send);
    pick("a", "b");
    queue.submit("caption");
    hook.submitText("after");
    await vi.waitFor(() => expect(send).toHaveBeenCalledTimes(1));
    expect(pending.size).toBe(2);
    expect(hook.saveStoredEntries.mock.lastCall[0].map((e) => e.body)).toEqual([
      "after",
    ]);
    expect(chat.send).not.toHaveBeenCalled();
    finish();
    await vi.waitFor(() => expect(chat.send).toHaveBeenCalledTimes(1));
    expect(send.mock.calls.map(([file]) => file.name)).toEqual(["a", "b"]);
    expect(pending.size).toBe(0);
  });

  it("recovers an interrupted file, reuses its id, and clears the saved file on success", async () => {
    const initial = build(() => new Promise(() => {}));
    initial.pick("report.pdf");
    initial.queue.submit("caption");
    await vi.waitFor(() => expect(initial.pending.size).toBe(1));
    const [cid] = initial.pending.keys();
    initial.queue.destroy();
    const send = vi.fn();
    const resumed = build(send, initial.pending);
    await resumed.hook.restoreOutbox();
    await vi.waitFor(() => expect(resumed.pending.size).toBe(0));
    expect(send.mock.calls[0][1]).toBe("caption");
    expect(send.mock.calls[0][3]).toBe(cid);
  });

  it("drops remaining files when leaving a conversation", async () => {
    let finish;
    const send = vi.fn(
      () =>
        new Promise((resolve) => {
          finish = resolve;
        }),
    );
    const { queue, pick, first } = build(send);
    pick("a", "b");
    queue.submit("hello");
    await vi.waitFor(() => expect(send).toHaveBeenCalledTimes(1));
    queue.destroy();
    finish();
    await Promise.resolve();
    pick("c");
    expect(first()).toBeNull();
    expect(send).toHaveBeenCalledTimes(1);
  });
});

describe("file and text delivery (ATT-03, MSG-02)", () => {
  it.each([false, true])(
    "removes a failed file before reconnect, disconnected = %s",
    async (disconnected) => {
      const upload = Promise.withResolvers();
      const send = vi.fn(() => upload.promise);
      const { hook, queue, pick, first, chat, pending } = build(send);
      pick("private-doc.pdf");
      queue.submit("caption");
      await vi.waitFor(() => expect(send).toHaveBeenCalledTimes(1));
      const [cid] = pending.keys();
      if (disconnected) hook.dispatch({ type: "offline" });
      upload.reject(new Error("interrupted"));
      await vi.waitFor(() => expect(first().dataset.state).toBe("failed"));
      first().querySelector("[data-file-remove]").click();
      await vi.waitFor(() => expect(first()).toBeNull());
      expect(pending.size).toBe(0);
      hook.dispatch({ type: "online" });
      hook.submitText("next");
      await vi.waitFor(() => expect(chat.send).toHaveBeenCalled());
      expect(chat.send.mock.calls).toEqual([
        [expect.not.stringMatching(cid), "next"],
      ]);
      for (const [stored] of hook.saveStoredEntries.mock.calls)
        expect(stored.some((entry) => entry.cid === cid)).toBe(false);
      expect(send).toHaveBeenCalledTimes(1);
      const resumed = build(send, pending);
      await resumed.hook.restoreOutbox();
      expect(resumed.first()).toBeNull();
      expect(send).toHaveBeenCalledTimes(1);
    },
  );

  it("returns submitted text and preserves newer typing if startup fails during file recovery", async () => {
    const { hook, chat, queue } = build(vi.fn());
    const read = Promise.withResolvers();
    chat.pendingFiles = () => read.promise;
    hook.tell = vi.fn();
    const restoring = hook.restoreOutbox();
    hook.submitText("first draft");
    queue.input.value = "second draft";
    hook.outboxDidNotLoad();
    read.resolve([]);
    await restoring;
    expect(queue.input.value).toBe("first draft second draft");
    expect(chat.send).not.toHaveBeenCalled();
  });
});

it("keeps the card until deletion commits and lets the person retry a failed removal", async () => {
  const send = vi.fn();
  const { hook, queue, pick, chat, first, pending } = build(send);
  hook.dispatch({ type: "offline" });
  pick("private-doc.pdf");
  queue.submit("caption");
  await vi.waitFor(() => expect(pending.size).toBe(1));
  const deletion = Promise.withResolvers();
  const remove = first().querySelector("[data-file-remove]");
  chat.removePending = vi
    .fn(chat.removePending)
    .mockImplementationOnce(() => deletion.promise);
  remove.click();
  expect(queue.input.value).toBe("caption");
  queue.input.value = "keep typing";
  await vi.waitFor(() => expect(chat.removePending).toHaveBeenCalledOnce());
  expect(remove.disabled).toBe(true);
  expect(first()).not.toBeNull();
  hook.dispatch({ type: "online" });
  deletion.reject(new Error("write aborted"));
  await vi.waitFor(() => expect(remove.disabled).toBe(false));
  expect(hook.storageOff).toBe(true);
  expect(pending.size).toBe(1);
  expect(queue.input.value).toBe("keep typing");
  remove.click();
  await vi.waitFor(() => expect(first()).toBeNull());
  expect(queue.input.value).toBe("keep typing");
  expect(pending.size).toBe(0);
  expect(send).not.toHaveBeenCalled();
  expect(chat.send).not.toHaveBeenCalled();
});

it("does not recreate a file another tab removed when a stale tab retries", async () => {
  const send = vi.fn().mockRejectedValue(new Error("offline"));
  const a = build(send);
  a.pick("private-doc.pdf");
  a.queue.submit("");
  await vi.waitFor(() =>
    expect([...a.pending.values()][0]?.state).toBe("failed"),
  );
  const b = build(send, a.pending);
  await b.hook.restoreOutbox();
  a.first().querySelector("[data-file-remove]").click();
  await vi.waitFor(() => expect(a.first()).toBeNull());
  b.first().querySelector("[data-file-retry]").click();
  await vi.waitFor(() => expect(b.first()).toBeNull());
  expect(a.pending.size).toBe(0);
  expect(send).toHaveBeenCalledOnce();
  expect(b.chat.send).not.toHaveBeenCalled();
});

it("does not send a file removed while startup waits, even with identical typed text", async () => {
  const send = vi.fn();
  const { hook, queue, pick, chat, first, pending } = build(send);
  const read = Promise.withResolvers();
  chat.pendingFiles = () => read.promise;
  const restoring = hook.restoreOutbox();
  pick("private-doc.pdf");
  queue.submit("");
  await vi.waitFor(() => expect(pending.size).toBe(1));
  const stale = Array.from(pending.values());
  first().querySelector("[data-file-remove]").click();
  hook.submitText("private-doc.pdf");
  read.resolve(stale);
  await restoring;
  await vi.waitFor(() => expect(first()).toBeNull());
  expect(send).not.toHaveBeenCalled();
  expect(chat.send.mock.calls.map(([, body]) => body)).toEqual([
    "private-doc.pdf",
  ]);
  expect(pending.size).toBe(0);
});
