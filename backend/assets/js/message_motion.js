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
    this.reset = () => {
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
    if (!this.enabled()) return;
    // A hidden follow event or a failed send might never get a text node.
    if (map.size >= 32) map.delete(map.keys().next().value);
    map.set(key, performance.now());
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
    } else if (
      row.dataset.side === "incoming" &&
      performance.now() - arrived < 2000
    ) {
      this.enter(row);
    }
  }

  pending(row) {
    const start = this.outgoing.get(row.dataset.clientId);
    if (start !== undefined && row.dataset.sendState !== "failed") {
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
    const direction =
      row.closest("[dir=ltr], [dir=rtl]")?.dir === "rtl" ? -1 : 1;
    const x =
      direction * (incoming ? -travel : theme === "cutout" ? travel : 0);
    const y = incoming ? 0.35 : travel;
    // Sending must still proceed if an engine rejects a keyframe.
    let animation;
    try {
      animation = body.animate(
        [
          {
            transform: `translate(${x}rem,${y}rem) scale(${scale})`,
            opacity: 0.22,
          },
          { transform: "none", opacity: 1 },
        ],
        { duration, easing, delay: -elapsed },
      );
    } catch {
      return;
    }
    this.running.add(animation);
    animation.onfinish = animation.oncancel = () =>
      this.running.delete(animation);
  }
}
