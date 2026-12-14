// Only the original submit and a live application push can start motion.
// A time stamp follows the outgoing bubble from the outbox to the stream.
// Neither a replacement node nor an acknowledgment restarts the gesture.
const gestures = {
  meadow: {
    duration: 290,
    easing: "cubic-bezier(.28,.76,.3,1.23)",
    scale: 0.86,
    travel: 1.85,
  },
  cutout: {
    duration: 210,
    easing: "cubic-bezier(.21,.72,.22,1)",
    scale: 0.94,
    travel: 2.2,
  },
  homelab: {
    duration: 255,
    easing: "cubic-bezier(.19,.78,.25,1)",
    scale: 0.9,
    travel: 1.75,
  },
};

export class MessageMotion {
  constructor(chat) {
    this.chat = chat;
    this.pane = chat.querySelector("#messages-scroll-container");
    this.allowed = window.matchMedia?.(
      "(prefers-reduced-motion: no-preference) and (forced-colors: none)",
    );
    this.live = new Map();
    this.outgoing = new Map();
    this.running = new Set();
    this.onShift = (event) => this.moveEarlier(event.detail);
    this.pane?.addEventListener("chat:shift", this.onShift);
    this.reset = () => {
      this.previous = null;
      this.live.clear();
      this.outgoing.clear();
      for (const animation of this.running) animation.cancel();
      this.running.clear();
    };
    // Patches can briefly restore the shared theme before a local override.
    let theme = chat.dataset.appearance;
    this.appearance = new MutationObserver(() => {
      if (theme !== chat.dataset.appearance) this.reset();
      theme = chat.dataset.appearance;
    });
    this.appearance.observe(chat, { attributeFilter: ["data-appearance"] });
    this.allowed?.addEventListener?.("change", this.reset);
    document.addEventListener("visibilitychange", this.reset);
  }

  destroy() {
    this.reset();
    this.pane?.removeEventListener("chat:shift", this.onShift);
    this.appearance.disconnect();
    this.allowed?.removeEventListener?.("change", this.reset);
    document.removeEventListener("visibilitychange", this.reset);
  }

  enabled() {
    return (
      this.allowed?.matches &&
      !document.hidden &&
      !this.pane?.hasAttribute("data-reading-history") &&
      Object.hasOwn(gestures, this.chat.dataset.appearance)
    );
  }

  remember(map, key) {
    // A hidden follow event or a failed send might never get a text node.
    if (map.size >= 32) map.delete(map.keys().next().value);
    // An incoming push still matters to readers with motion disabled.
    map.set(key, this.enabled() ? performance.now() : null);
  }

  submitting(cid) {
    this.remember(this.outgoing, cid);
  }

  receiving(seq) {
    this.remember(this.live, seq);
  }

  filled(slot) {
    const row = slot.closest("[data-side]");
    if (!row) return;
    const seq = Number(slot.dataset.encryptedSeq);
    const arrived = this.live.get(seq);
    this.live.delete(seq);
    if (row.dataset.side === "outgoing") {
      this.pending(row);
      this.outgoing.delete(row.dataset.clientId);
    } else if (row.dataset.side === "incoming" && arrived !== undefined) {
      this.pane?.dispatchEvent(new Event("chat:incoming"));
      if (arrived !== null && performance.now() - arrived < 2000)
        this.enter(row);
    }
  }

  pending(row) {
    const start = this.outgoing.get(row.dataset.clientId);
    if (start != null && row.dataset.sendState !== "failed") {
      this.enter(row, performance.now() - start);
    }
  }

  enter(row, elapsed = 0) {
    if (!this.enabled()) return;
    const body = row.querySelector("[data-message-body]");
    if (!body?.animate) return;
    const theme = this.chat.dataset.appearance;
    const { duration, easing, scale, travel } = gestures[theme];
    if (elapsed >= duration) return;
    const incoming = row.dataset.side === "incoming";
    // Only the first entrance in a batch moves the rows already on screen.
    // A stream replacement continues the bubble without shifting them again.
    if (incoming || row.closest("#outbox")) {
      const previous = incoming
        ? row.closest(".ac-chat-item")?.previousElementSibling
        : this.pane?.querySelector("#messages-list")?.lastElementChild;
      if (
        previous &&
        (!this.previous || performance.now() - this.previous.start >= duration)
      )
        this.previous = { row: previous, start: performance.now() };
    }
    const direction =
      row.closest("[dir=ltr], [dir=rtl]")?.dir === "rtl" ? -1 : 1;
    const x =
      direction * (incoming ? -travel : theme === "cutout" ? travel : 0);
    const y = incoming ? 0.35 : travel;
    // The timestamp and delivery label share the bubble's landing area.
    // Reveal them only once the text has cleared that space.
    const meta = row.querySelector(".ac-chat-meta");
    if (meta?.animate) {
      this.play(
        meta,
        [{ opacity: 0 }, { opacity: 0, offset: 0.4 }, { opacity: 1 }],
        { duration, delay: -elapsed },
      );
    }
    this.play(
      body,
      [
        {
          transform: `translate(${x}rem,${y}rem) scale(${scale})`,
          opacity: 0.22,
        },
        { transform: "none", opacity: 1 },
      ],
      { duration, easing, delay: -elapsed },
    );
  }

  moveEarlier(distance) {
    const previous = this.previous;
    this.previous = null;
    if (!previous || !this.enabled()) return;
    const { duration } = gestures[this.chat.dataset.appearance];
    const elapsed = performance.now() - previous.start;
    if (elapsed >= duration || distance > this.pane.clientHeight / 2) return;

    // Batch geometry reads. Stop at the visible edge and bound the walk
    // even in a stream containing many hidden photo fragments.
    const top = this.pane.getBoundingClientRect().top;
    const targets = [];
    let row = previous.row;
    for (let i = 0; row && i < 32; i++, row = row.previousElementSibling) {
      const rect = row.getBoundingClientRect();
      if (!rect.height) continue;
      if (rect.bottom + distance < top) break;
      const message = row.querySelector("[data-side]");
      if (message?.animate) targets.push(message);
    }
    for (const message of targets) {
      this.play(
        message,
        [
          { transform: `translateY(${distance}px)` },
          { transform: "translateY(0)" },
        ],
        {
          duration,
          easing: "cubic-bezier(0.2,0,0,1)",
          composite: "add",
          delay: -elapsed,
        },
      );
    }
  }

  play(target, frames, timing) {
    // Sending must still proceed if an engine rejects a keyframe.
    let animation;
    try {
      animation = target.animate(frames, timing);
    } catch {
      return;
    }
    this.running.add(animation);
    animation.onfinish = animation.oncancel = () =>
      this.running.delete(animation);
  }
}
