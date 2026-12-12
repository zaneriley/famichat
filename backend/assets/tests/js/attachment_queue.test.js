import { describe, expect, it, vi } from "vitest";
import { AttachmentQueue } from "../../js/attachment_queue";
import { PrepareError } from "../../js/attachments";

function build(send) {
  const root = document.createElement("div");
  root.innerHTML = `<textarea id="message-input"></textarea>
    <input type="file" multiple id="attach-input">
    <div id="attach-status" data-fallback="File">
      <div data-file-list></div>
      <template><div><bdi data-file-name></bdi><bdi data-file-size></bdi>
      <span data-when="sending">Sending</span><bdi data-file-caption></bdi>
      <button data-file-retry></button><button data-file-remove></button></div></template>
    </div>`;
  const queue = new AttachmentQueue(root, send);
  const pick = (...names) => {
    Object.defineProperty(queue.picker, "files", {
      configurable: true,
      value: names.map((name) => new File(["hello"], name)),
    });
    queue.picker.dispatchEvent(new Event("change"));
  };
  return { queue, pick, first: () => queue.list.firstElementChild };
}

describe("attachment composer", () => {
  it("lets someone remove a selection before submitting, then sends the caption once", async () => {
    const send = vi.fn();
    const { queue, pick, first } = build(send);
    pick("no", "<b>pic.jpg", "pic.jpg");
    expect(send).not.toHaveBeenCalled();
    first().querySelector("[data-file-remove]").click();
    expect(first().querySelector("b")).toBeNull();
    expect(queue.panel.hasAttribute("data-batch")).toBe(true);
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
    expect(send).toHaveBeenCalledTimes(1);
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
    },
  );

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
    queue.destroy();
    finish();
    await Promise.resolve();
    pick("c");
    expect(first()).toBeNull();
    expect(send).toHaveBeenCalledTimes(1);
  });
});
