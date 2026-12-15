// Only installed, on-device recognition. Older recognizers may silently
// process audio elsewhere, so never fall back to the default service.
export function dictation(root) {
  const controls = root.querySelector("#dictation");
  const Speech = window.SpeechRecognition ?? window.webkitSpeechRecognition;
  if (
    !controls ||
    !Speech?.available ||
    !Speech.prototype ||
    !("processLocally" in Speech.prototype)
  )
    return;
  const lang = document.documentElement.lang.startsWith("ja")
    ? "ja-JP"
    : "en-US";
  const find = (selector) => controls.querySelector(selector);
  const input = root.querySelector("#message-input");
  const mic = find("[data-mic]");
  const undo = find("[data-undo]");
  const finish = find("[data-finish]");
  const finishLabel = finish.getAttribute("aria-label");
  const tray = find("[data-listening]");
  const prompt = find("[data-prompt]");
  const fixed = find("[data-stable]");
  const partial = find("[data-partial]");
  const suffix = find("[data-suffix]");
  const notice = root.querySelector("#dictation-status");
  const life = new AbortController();
  const { signal } = life;
  let active,
    previous,
    supported = false,
    guardUntil = 0;

  async function probe() {
    try {
      // Some engines expose recognition even on machines without audio
      // input. Check for an input without opening it or requesting access.
      const devices = await navigator.mediaDevices.enumerateDevices();
      if (signal.aborted || !devices.some((d) => d.kind === "audioinput"))
        return;
      const state = await Speech.available({
        langs: [lang],
        processLocally: true,
      });
      if (signal.aborted || state !== "available") return;
      supported = true;
      mic.hidden = false;
    } catch {
      // A browser policy can disallow even the availability check.
    }
  }
  function status(reason) {
    for (const el of notice.querySelectorAll("[data-problem]"))
      el.hidden = el.dataset.problem !== reason;
    notice.querySelector("button").hidden = !reason || reason === "review";
  }
  function clearReview() {
    previous = null;
    if (!undo.hidden) undo.hidden = true;
    if (supported && !active && mic.hidden) mic.hidden = false;
    status();
  }
  function edit(value, start, end = start) {
    input.value = value;
    input.setSelectionRange(start, end);
    input.focus({ preventScroll: true });
  }

  // Keep recognition results out of the editable draft and its storage
  // until the person finishes. Late callbacks cannot edit another chat.
  function close(s, keep, reason, focus = true) {
    if (!s || active !== s) return;
    active = null;
    clearTimeout(s.timer);
    cancelAnimationFrame(s.frame);
    if (!s.review) s.engine.abort();
    finish.setAttribute("aria-label", finishLabel);
    tray.hidden = true;
    tray.removeAttribute("data-live");
    fixed.textContent = partial.textContent = suffix.textContent = "";
    clearReview();
    status(reason);
    if (keep && s.stable && input.value === s.original) {
      // Only confirmed words can cross the draft boundary. The preview
      // may also contain interim results that change on the next callback.
      const prefix = join(s.original.slice(0, s.start), s.stable);
      const text = join(prefix, s.original.slice(s.end));
      previous = {
        original: s.original,
        start: s.start,
        end: s.end,
        text,
      };
      mic.hidden = true;
      undo.hidden = false;
      guardUntil = performance.now() + 420;
      edit(text, prefix.length);
    } else if (focus) input.focus({ preventScroll: true });
  }

  function join(a, b) {
    if (
      lang === "ja-JP" ||
      !a ||
      !b ||
      /\s$/u.test(a) ||
      /^[\s,.!?;:]/u.test(b)
    )
      return a + b;
    return `${a} ${b}`;
  }
  function preview(s, results) {
    if (active !== s || s.review) return;
    let stable = "",
      pending = "";
    for (const result of Array.from(results)) {
      const words = result[0].transcript.trim();
      if (result.isFinal) stable = join(stable, words);
      else pending = join(pending, words);
    }
    s.stable = stable;
    s.pending = pending;
    render(s, stable, pending);
  }

  function render(s, stable, pending) {
    prompt.hidden = !!(stable || pending);
    const prefix = join(s.original.slice(0, s.start), stable);
    const spoken = join(prefix, pending);
    const previewText = prompt.hidden
      ? join(spoken, s.original.slice(s.end))
      : "";
    fixed.textContent = prompt.hidden ? prefix : "";
    partial.textContent = spoken.slice(prefix.length);
    suffix.textContent = previewText.slice(spoken.length);
    cancelAnimationFrame(s.frame);
    s.frame = requestAnimationFrame(() => {
      if (active !== s) return;
      const box = find("[data-preview]");
      box.scrollTop = partial.offsetTop - box.clientHeight / 2;
    });
  }

  // Keep only confirmed speech for this interaction. Abort may itself
  // trigger error and end events, so freeze the preview before stopping.
  function interrupt(s, reason) {
    if (active !== s || s.review) return;
    if (!s.stable) return close(s, false, reason);
    s.review = true;
    clearTimeout(s.timer);
    s.engine.abort();
    tray.removeAttribute("data-live");
    render(s, s.stable, "");
    finish.setAttribute("aria-label", finish.dataset.keepLabel);
    status("review");
  }

  function start() {
    if (!supported || active || input.disabled) return;
    clearReview();
    try {
      const engine = new Speech();
      engine.processLocally = true;
      if (engine.processLocally !== true) return status("interrupted");
      engine.lang = lang;
      engine.interimResults = true;
      engine.continuous = true;
      const s = {
        engine,
        original: input.value,
        start: input.selectionStart,
        end: input.selectionEnd,
      };
      active = s;
      tray.hidden = false;
      mic.hidden = true;
      prompt.hidden = true;
      fixed.textContent = s.original;
      finish.focus({ preventScroll: true });
      engine.onstart = () => {
        if (active !== s || s.review) return;
        tray.setAttribute("data-live", "");
        fixed.textContent = "";
        prompt.hidden = false;
      };
      engine.onresult = (e) => preview(s, e.results);
      engine.onerror = ({ error }) => {
        const reason = ["not-allowed", "service-not-allowed"].includes(error)
          ? "permission"
          : ["audio-capture", "no-speech"].includes(error)
            ? error
            : "interrupted";
        interrupt(s, reason);
      };
      engine.onend = () => {
        if (active !== s || s.review) return;
        // End can arrive without a final result. Never commit the preview's
        // tentative suffix, even after an explicit stop.
        if (s.pending) return interrupt(s, "no-speech");
        close(s, true, s.stable ? undefined : "no-speech");
      };
      engine.start();
    } catch {
      if (active) close(active, false, "interrupted");
      else status("interrupted");
    }
  }
  function cancel() {
    close(active, false);
  }
  function leave() {
    close(active, false, undefined, false);
    clearReview();
    guardUntil = 0;
  }
  mic.addEventListener("click", start, { signal });
  finish.addEventListener(
    "click",
    () => {
      const s = active;
      if (!s) return;
      if (s.review) return close(s, true);
      if (s.timer) return;
      s.timer = setTimeout(() => interrupt(s, "interrupted"), 1500);
      try {
        s.engine.stop();
      } catch {
        interrupt(s, "interrupted");
      }
    },
    { signal },
  );
  find("[data-cancel]").addEventListener("click", cancel, { signal });
  undo.addEventListener(
    "click",
    () => {
      const s = previous;
      if (s && s.text === input.value) edit(s.original, s.start, s.end);
      clearReview();
    },
    { signal },
  );
  notice.querySelector("button").addEventListener(
    "click",
    () => {
      status();
      input.focus({ preventScroll: true });
    },
    { signal },
  );
  input.addEventListener(
    "input",
    () => {
      if (!active && !previous && notice.querySelector("button").hidden) return;
      if (active) close(active, false, undefined, false);
      clearReview();
    },
    { signal },
  );
  root.addEventListener(
    "keydown",
    (event) => {
      if (active && event.key === "Escape") {
        event.preventDefault();
        cancel();
      }
    },
    { signal },
  );
  document.addEventListener(
    "visibilitychange",
    () => {
      if (document.hidden) leave();
    },
    { signal },
  );
  window.addEventListener("pagehide", leave, { signal });
  document.addEventListener(
    "focusin",
    (event) => {
      if (active && !controls.contains(event.target))
        close(active, false, undefined, false);
    },
    { signal },
  );
  probe();
  return {
    blocksSubmit: () => !!active || performance.now() < guardUntil,
    clearReview,
    destroy() {
      life.abort();
      leave();
      mic.hidden = true;
    },
  };
}
