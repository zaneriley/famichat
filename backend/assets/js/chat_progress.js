// ADR 016. The server supplies two ordered windows of application rows.
// Own entries are excluded only from the reading window. The client can
// distinguish encrypted continuations from messages that require presentation.
export function report({ incoming, pending }, facts, seen) {
  const read = [];
  const delivered = [];
  // Silent continuations can bridge a gap, but must never move the
  // person's position merely because they arrived in a background tab.
  let presentedThrough = 0;
  for (const seq of seen) presentedThrough = Math.max(seq, presentedThrough);
  for (const seq of incoming) {
    if (seq > presentedThrough || (!seen.has(seq) && !facts.get(seq)?.hidden))
      break;
    read.push(seq);
  }
  for (const seq of pending) {
    if (!facts.get(seq)?.recoverable) break;
    delivered.push(seq);
  }
  return { read, delivered };
}

// The observer runs outside the scroll path. Ignore a quick pass through
// history and any time behind a dialog, in a background tab or out of focus.
export function chatProgress(root, evidence) {
  const doc = root.ownerDocument;
  const win = doc.defaultView;
  const pane = root.querySelector("#messages-scroll-container");
  const mark = root.querySelector("#chat-mark-read");
  const seen = new Set();
  const visible = new Map();
  let channel;
  let state;
  let timer;
  let dwell;
  let retry;
  let busy = false;
  let dirty = false;
  let explicit = 0;
  const active = () =>
    doc.visibilityState === "visible" &&
    doc.hasFocus() &&
    !doc.querySelector("dialog[open]");
  const observe =
    win.IntersectionObserver &&
    new win.IntersectionObserver(
      (entries) => {
        for (const {
          target,
          isIntersecting,
          intersectionRatio,
          intersectionRect,
          rootBounds,
        } of entries) {
          if (
            isIntersecting &&
            (intersectionRatio >= 0.5 ||
              (rootBounds && intersectionRect.height >= rootBounds.height / 2))
          ) {
            visible.set(
              target,
              Number(
                target.querySelector("[data-encrypted-seq]")?.dataset
                  .encryptedSeq,
              ),
            );
          } else visible.delete(target);
        }
        present();
      },
      { threshold: [0, 0.5, 1] },
    );

  function present() {
    clearTimeout(dwell);
    if (!active() || !visible.size) return;
    dwell = setTimeout(() => {
      if (!active()) return;
      let changed = false;
      for (const [node, seq] of visible) {
        if (root.contains(node) && seq > (state?.read ?? 0) && !seen.has(seq)) {
          seen.add(seq);
          changed = true;
        }
      }
      if (changed) schedule();
    }, 250);
  }

  // At most one request in flight. Re-read the authoritative window on
  // reconnect, erasure, another device catching up, or a new local save.
  function schedule(refresh = false) {
    if (refresh) state = null;
    dirty = true;
    if (!channel || busy || timer) return;
    timer = setTimeout(flush, 40);
  }

  async function flush() {
    timer = null;
    if (!channel) return;
    const current = channel;
    dirty = false;
    busy = true;
    const snapshot = state;
    try {
      let payload = {};
      if (explicit) payload.mark = explicit;
      else if (snapshot) {
        const facts = await evidence([
          ...new Set([...snapshot.pending, ...snapshot.incoming]),
        ]);
        if (current !== channel || snapshot !== state) return;
        if (
          snapshot.incoming.length &&
          snapshot.incoming.length < 64 &&
          snapshot.incoming.every((seq) => facts.get(seq)?.hidden)
        ) {
          if (mark) mark.hidden = true;
          pane?.dispatchEvent(new CustomEvent("chat:caught-up"));
        }
        payload = report(snapshot, facts, seen);
        if (!payload.read.length && !payload.delivered.length) return;
      }
      const next = await new Promise((resolve, reject) =>
        current
          .push("progress", payload)
          .receive("ok", resolve)
          .receive("error", reject)
          .receive("timeout", reject),
      );
      if (current !== channel) return;
      clearTimeout(retry);
      if (payload.mark === explicit) explicit = 0;
      for (const seq of seen) if (seq <= next.read) seen.delete(seq);
      // During the initial request both snapshots can be null. A save
      // in that interval still invalidates a response with no pending rows.
      if (snapshot !== state || (!snapshot && dirty)) return;
      state = next;
      if (mark) mark.hidden = !next.incoming.length;
      if (!next.incoming.length)
        pane?.dispatchEvent(new CustomEvent("chat:caught-up"));
      if (next.incoming.length || next.pending.length) dirty = true;
    } catch {
      // An uncertain reply may already have committed. Reconcile before
      // trying again. Never guess a position after a storage error.
      if (current === channel) {
        clearTimeout(retry);
        retry = setTimeout(() => schedule(true), 5000);
      }
    } finally {
      busy = false;
      if (dirty) schedule();
    }
  }

  function markRead() {
    if (!channel) return;
    const last = pane?.querySelectorAll("[data-encrypted-seq]");
    const seq = Number(last?.[last.length - 1]?.dataset.encryptedSeq);
    if (!Number.isSafeInteger(seq) || seq <= 0) return;
    explicit = seq;
    mark.closest("dialog")?.close();
    schedule();
  }

  const events = [
    [doc, "visibilitychange"],
    [win, "focus"],
    [win, "blur"],
    [doc, "close"],
    [doc, "toggle"],
  ];
  for (const [el, type] of events) el.addEventListener(type, present, true);
  mark?.addEventListener("click", markRead);
  return {
    connect(next) {
      channel = next;
      if (!channel && mark) mark.hidden = true;
      clearTimeout(retry);
      schedule(true);
    },
    refresh: () => schedule(true),
    watch(slot) {
      const row = slot.closest('[data-side="incoming"]');
      if (row) observe?.observe(row);
    },
    forget(slot) {
      const row = slot.closest('[data-side="incoming"]');
      if (row) {
        visible.delete(row);
        observe?.unobserve(row);
      }
    },
    destroy() {
      channel = null;
      clearTimeout(timer);
      clearTimeout(dwell);
      clearTimeout(retry);
      observe?.disconnect();
      mark?.removeEventListener("click", markRead);
      for (const [el, type] of events)
        el.removeEventListener(type, present, true);
    },
  };
}
