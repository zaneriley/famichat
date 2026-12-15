import { afterEach, beforeEach, expect, it, vi } from "vitest";
import { dictation } from "../../js/dictation";

let view, session, input, root;
const find = (name) => root.querySelector(`[data-${name}]`);
const click = (name) => find(name).click();
class Local {
  static available = vi.fn();
  start() {
    session = this;
    this.onstart();
  }
  abort = vi.fn();
  stop() {
    this.onend();
  }
}
Local.prototype.processLocally = false;

beforeEach(() => {
  vi.useFakeTimers();
  root = document.createElement("div");
  root.innerHTML = `
    <textarea id="message-input">Meet at noon</textarea>
    <div id="dictation-status"><button hidden></button>
      <span data-problem="permission" hidden></span>
      <span data-problem="audio-capture" hidden></span>
      <span data-problem="no-speech" hidden></span>
      <span data-problem="review" hidden></span>
      <span data-problem="interrupted" hidden></span>
    </div>
    <div id="dictation">
      <button data-mic hidden></button><button data-undo hidden></button>
      <div data-listening hidden>
        <span data-preview><span data-prompt></span><span data-stable></span>
          <span data-partial></span><span data-suffix></span></span>
        <button data-cancel></button><button data-finish data-keep-label="Keep" aria-label="Finish"></button>
      </div>
    </div>`;
  input = root.querySelector("textarea");
  input.setSelectionRange(8, 12);
  session = null;
  Local.available.mockReset().mockResolvedValue("available");
  vi.stubGlobal("SpeechRecognition", Local);
  vi.stubGlobal("navigator", {
    mediaDevices: {
      enumerateDevices: vi.fn().mockResolvedValue([{ kind: "audioinput" }]),
    },
  });
});

afterEach(() => {
  view?.destroy();
  view = null;
  vi.unstubAllGlobals();
  vi.useRealTimers();
  document.documentElement.lang = "";
});

async function mount() {
  view = dictation(root);
  await vi.advanceTimersByTimeAsync(0);
}

const phrase = (transcript, isFinal = true) => ({ 0: { transcript }, isFinal });

it("never opens the mic on load or falls back to remote recognition", async () => {
  Local.available.mockResolvedValue("downloadable");
  await mount();
  expect(Local.available).toHaveBeenCalledWith({
    langs: ["en-US"],
    processLocally: true,
  });
  expect(session).toBeNull();
  expect(find("mic").hidden).toBe(true);
  vi.stubGlobal("SpeechRecognition", { available: vi.fn(), prototype: {} });
  expect(dictation(root)).toBeUndefined();
});

it("does not probe speech services without an audio input", async () => {
  navigator.mediaDevices.enumerateDevices.mockResolvedValue([
    { kind: "audiooutput" },
  ]);
  await mount();
  expect(Local.available).not.toHaveBeenCalled();
  expect(find("mic").hidden).toBe(true);
});

it("inserts the final result at the selection, guards a double tap and supports undo", async () => {
  await mount();
  expect(session).toBeNull();
  click("mic");
  expect(session.processLocally).toBe(true);
  session.onresult({ results: [phrase("ten", false)] });
  expect(find("partial").textContent).toBe("ten");
  expect(input.value).toBe("Meet at noon");
  expect(view.blocksSubmit()).toBe(true);
  session.onresult({ results: [phrase("the park"), phrase("tomorrow")] });
  click("finish");
  expect(input.value).toBe("Meet at the park tomorrow");
  expect(view.blocksSubmit()).toBe(true);
  vi.advanceTimersByTime(500);
  expect(view.blocksSubmit()).toBe(false);
  click("undo");
  expect([input.value, input.selectionStart, input.selectionEnd]).toEqual([
    "Meet at noon",
    8,
    12,
  ]);
});

it("does not add English spaces to Japanese speech", async () => {
  document.documentElement.lang = "ja";
  input.value = "明日ね";
  input.setSelectionRange(2, 2);
  await mount();
  click("mic");
  expect(session.lang).toBe("ja-JP");
  session.onresult({ results: [phrase("公園で"), phrase("会おう")] });
  session.onend();
  expect(input.value).toBe("明日公園で会おうね");
});

it.each([
  ["not-allowed", "permission"],
  ["audio-capture", "audio-capture"],
  ["no-speech", "no-speech"],
  ["aborted", "interrupted"],
])(
  "preserves the draft on %s and clears feedback when typing",
  async (error, reason) => {
    await mount();
    click("mic");
    session.onresult({ results: [phrase("ten", false)] });
    session.onerror({ error });
    session.onend();
    expect(input.value).toBe("Meet at noon");
    const message = root.querySelector(`[data-problem=${reason}]`);
    expect(message.hidden).toBe(false);
    input.dispatchEvent(new Event("input"));
    expect(message.hidden).toBe(true);
  },
);

it.each(["cancel", "leave", "hide"])(
  "ignores late events after %s",
  async (action) => {
    await mount();
    click("mic");
    if (action === "cancel") click("cancel");
    else if (action === "leave") view.destroy();
    else window.dispatchEvent(new Event("pagehide"));
    expect(session.abort).toHaveBeenCalledOnce();
    session.onresult({ results: [phrase("wrong conversation")] });
    session.onend();
    expect(input.value).toBe("Meet at noon");
    expect(find("listening").hidden).toBe(true);
  },
);

it("stops the mic when another dialog takes focus", async () => {
  await mount();
  click("mic");
  document.dispatchEvent(new Event("focusin"));
  expect(session.abort).toHaveBeenCalledOnce();
  expect(input.value).toBe("Meet at noon");
  expect(find("listening").hidden).toBe(true);
});

it.each(["keep", "cancel", "hide", "destroy"])(
  "offers only confirmed words after an interruption until %s",
  async (choice) => {
    await mount();
    click("mic");
    session.onresult({
      results: [phrase("the park"), phrase("tomorrow", false)],
    });
    session.onerror({ error: "audio-capture" });
    session.onresult({ results: [phrase("late words")] });
    session.onend();
    expect(input.value).toBe("Meet at noon");
    expect(view.blocksSubmit()).toBe(true);
    expect(find("stable").textContent).toBe("Meet at the park");
    expect(find("partial").textContent).toBe("");
    expect(find("listening").hasAttribute("data-live")).toBe(false);
    expect(find("finish").getAttribute("aria-label")).toBe("Keep");
    const review = root.querySelector('[data-problem="review"]');
    expect(review.hidden).toBe(false);
    if (choice === "keep") {
      click("finish");
      expect(input.value).toBe("Meet at the park");
      click("undo");
    } else if (choice === "cancel") click("cancel");
    else if (choice === "hide") window.dispatchEvent(new Event("pagehide"));
    else view.destroy();
    session.onend();
    expect(session.abort).toHaveBeenCalledOnce();
    expect(find("finish").getAttribute("aria-label")).toBe("Finish");
    expect(review.hidden).toBe(true);
    expect(find("stable").textContent).toBe("");
    expect([input.value, input.selectionStart, input.selectionEnd]).toEqual([
      "Meet at noon",
      8,
      12,
    ]);
  },
);

it("leaves confirmed words for review if the engine never finishes stopping", async () => {
  await mount();
  click("mic");
  session.stop = vi.fn();
  session.onresult({ results: [phrase("ten"), phrase("thirty", false)] });
  click("finish");
  vi.advanceTimersByTime(1600);
  session.onend();
  expect(input.value).toBe("Meet at noon");
  expect(view.blocksSubmit()).toBe(true);
  click("finish");
  expect(input.value).toBe("Meet at ten");
});

it.each(["natural", "finish"])(
  "never accepts interim words on %s end",
  async (end) => {
    await mount();
    click("mic");
    session.onresult({ results: [phrase("maybe", false)] });
    if (end === "finish") click("finish");
    else session.onend();
    vi.advanceTimersByTime(500);
    expect([input.value, input.selectionStart, input.selectionEnd]).toEqual([
      "Meet at noon",
      8,
      12,
    ]);
    expect(find("undo").hidden).toBe(true);
    expect(find("listening").hidden).toBe(true);
  },
);

it("offers only confirmed words when recognition ends with an interim suffix", async () => {
  await mount();
  click("mic");
  session.onresult({
    results: [phrase("the park"), phrase("tomorrow", false)],
  });
  session.onend();
  expect(view.blocksSubmit()).toBe(true);
  expect(input.value).toBe("Meet at noon");
  expect(find("partial").textContent).toBe("");
  expect(find("stable").textContent).toBe("Meet at the park");
  click("finish");
  expect(input.value).toBe("Meet at the park");
  click("undo");
  expect(input.value).toBe("Meet at noon");
});

it("a replacement result list can finalize or withdraw a tentative suffix while stopping", async () => {
  await mount();
  click("mic");
  session.stop = vi.fn();
  session.onresult({ results: [phrase("ten"), phrase("twenty", false)] });
  click("finish");
  session.onresult({ results: [phrase("ten")] });
  session.onend();
  expect(input.value).toBe("Meet at ten");
  click("undo");
  click("mic");
  session.onresult({ results: [phrase("tentative", false)] });
  session.onresult({ results: [] });
  session.onend();
  expect(input.value).toBe("Meet at noon");
});
