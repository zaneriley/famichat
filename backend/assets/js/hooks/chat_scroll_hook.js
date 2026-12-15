/**
 * ChatScrollHook - keeps the message list at the newest message.
 *
 * The list opens at the bottom. It stays at the bottom when a message comes
 * in, or when the list gets shorter (a phone keyboard opens). But a person
 * who went up to read old messages is not moved.
 */

// "At the bottom" has a small margin, in CSS pixels.
const NEAR_BOTTOM = 2;

// On iOS the keyboard can move the visual viewport independently of
// the layout viewport. Keep its two measurements together across patches.
// The document root lives outside the DOM that LiveView replaces.
function fitChatToViewport(doc) {
  const win = doc.defaultView;
  const viewport = win?.visualViewport;
  if (!viewport) return;

  const style = doc.documentElement.style;
  let frame;
  const updateViewport = () => {
    frame = undefined;
    const { height, offsetTop, scale } = viewport;
    // Leave pinch zoom and panning to the browser.
    if (scale !== 1 || height <= 0) return;
    style.setProperty("--chat-top", `${Math.max(0, offsetTop)}px`);
    style.setProperty("--chat-height", `${height}px`);
  };
  const schedule = () => {
    frame ??= win.requestAnimationFrame(updateViewport);
  };

  updateViewport();
  viewport.addEventListener("resize", schedule);
  viewport.addEventListener("scroll", schedule);
  win.addEventListener("pageshow", schedule);
  return () => {
    viewport.removeEventListener("resize", schedule);
    viewport.removeEventListener("scroll", schedule);
    win.removeEventListener("pageshow", schedule);
    if (frame !== undefined) win.cancelAnimationFrame(frame);
    style.removeProperty("--chat-top");
    style.removeProperty("--chat-height");
  };
}

const ChatScrollHook = {
  mounted() {
    this.releaseViewport = fitChatToViewport(this.el.ownerDocument);
    this.follows = true;
    this.list = this.el.querySelector("#messages-list");
    this.outbox = this.el.querySelector("#outbox");
    this.el.removeAttribute("data-reading-history");
    const chat = this.el.closest(".ac-chat");
    this.latest = chat?.querySelector("#chat-latest");
    this.input = chat?.querySelector("#message-input");
    this.latestLabel = this.latest?.getAttribute("aria-label");
    this.clearIndicator = () => {
      if (!this.latest?.hasAttribute("data-new")) return;
      this.latest.removeAttribute("data-new");
      this.latest.setAttribute("aria-label", this.latestLabel);
    };
    this.onIncoming = () => {
      if (this.follows || !this.latest) return;
      this.latest.setAttribute("data-new", "");
      this.latest.setAttribute("aria-label", this.latest.dataset.newLabel);
    };
    this.settled = () => {
      clearTimeout(this.scrollTimer);
      this.el.removeAttribute("data-scrolling");
    };
    this.jump = () => {
      if (this.follows) return;
      this.toBottom();
      this.followLatest();
    };
    this.onJump = (event) => {
      // Hand off keyboard and assistive focus before the button disappears.
      if (
        event.detail === 0 &&
        this.el.ownerDocument.activeElement !== this.input
      )
        this.el.focus({ preventScroll: true });

      // Let native scrolling handle interruption. Stay in reading mode
      // until we actually reach the end, even if the gesture is cancelled.
      if (
        chat.dataset.appearance !== "plain" &&
        window.matchMedia?.("(prefers-reduced-motion: no-preference)").matches
      ) {
        this.el.scrollTo({ top: this.el.scrollHeight, behavior: "smooth" });
      } else {
        this.jump();
      }
    };
    this.latest?.addEventListener("click", this.onJump);
    this.el.addEventListener("chat:latest", this.jump);
    this.el.addEventListener("chat:caught-up", this.clearIndicator);
    this.el.addEventListener("chat:incoming", this.onIncoming);
    this.el.addEventListener("scrollend", this.settled);

    this.onScroll = () => {
      // WebKit can clamp scrollTop between a resize and the observer.
      // A layout change must not be mistaken for a reader scrolling up.
      if (
        this.resizeObserver &&
        (this.width !== this.el.clientWidth ||
          this.height !== this.el.clientHeight ||
          this.contentHeight !== this.el.scrollHeight ||
          this.listHeight !== this.list?.offsetHeight)
      )
        return;
      // A scroll from our own correction can land a fraction of a pixel
      // away. Treating it as a new reading position accumulates that error.
      const restored = this.restoredTop;
      this.restoredTop = null;
      if (this.atBottom()) {
        if (!this.follows) this.followLatest();
        return;
      }
      if (restored != null && Math.abs(this.el.scrollTop - restored) < 1)
        return;
      this.anchor = this.visibleRow();
      this.follows = false;
      this.el.toggleAttribute("data-reading-history", true);
      this.el.toggleAttribute("data-scrolling", true);
      // A quick reversal can deliver scrollend before the final scroll.
      // Keep an idle fallback even when native scrollend is supported.
      clearTimeout(this.scrollTimer);
      this.scrollTimer = setTimeout(this.settled, 140);
    };
    this.el.addEventListener("scroll", this.onScroll, { passive: true });

    // ResizeObserver runs after layout and batches the pane, stream and
    // outbox. A DOM patch alone says nothing about the painted height.
    if (typeof ResizeObserver === "function") {
      this.resizeObserver = new ResizeObserver((entries) => {
        const input = this.input;
        if (
          input &&
          entries.some((entry) => entry.target === input) &&
          input === input.ownerDocument.activeElement &&
          input.selectionStart === input.value.length
        )
          input.scrollTop = input.scrollHeight;
        this.reflow();
      });
      for (const box of [
        this.el,
        this.list,
        this.input,
        this.outbox,
        this.el.querySelector("#outbox-storage-off"),
      ]) {
        if (box) this.resizeObserver.observe(box);
      }
    } else {
      this.mutationObserver = new MutationObserver(() => this.reflow());
      this.mutationObserver.observe(this.el, {
        childList: true,
        subtree: true,
      });
    }
    this.reflow();
  },

  updated() {
    // A LiveView patch can remove client-only attributes.
    this.el.toggleAttribute("data-reading-history", !this.follows);
  },

  followLatest() {
    this.follows = true;
    this.anchor = null;
    this.settled();
    this.el.removeAttribute("data-reading-history");
    this.clearIndicator();
  },

  atBottom() {
    const { scrollHeight, scrollTop, clientHeight } = this.el;
    return scrollHeight - scrollTop - clientHeight <= NEAR_BOTTOM;
  },

  // Sample one visible row, independent of the length of the stream.
  // The list fills the space between bubbles, including their side gutters.
  visibleRow() {
    if (!this.list) return null;
    const pane = this.el.getBoundingClientRect();
    const x = pane.left + pane.width / 2;
    const row = this.el.ownerDocument
      .elementFromPoint(x, pane.top + Math.min(20, pane.height / 2))
      ?.closest(".ac-chat-item");
    if (!row?.id || !this.list.contains(row)) return null;
    return { id: row.id, offset: row.getBoundingClientRect().top - pane.top };
  },

  reflow() {
    this.width = this.el.clientWidth;
    this.height = this.el.clientHeight;
    this.contentHeight = this.el.scrollHeight;
    // Swapping the pending and delivered rows can leave total height
    // unchanged even when WebKit briefly clamped the scroll position.
    this.listHeight = this.list?.offsetHeight;
    // Short threads also move when a new message uses the empty space
    // above them. Measure both lists before any scroll or animation writes.
    const extent =
      (this.listHeight ?? 0) + (this.outbox?.offsetHeight ?? 0) - this.height;
    const shift = extent - this.extent;
    this.extent = extent;
    if (this.follows) {
      this.toBottom();
      if (shift > 0)
        this.el.dispatchEvent(new CustomEvent("chat:shift", { detail: shift }));
      return;
    }
    if (!this.anchor) return;
    const row = this.el.ownerDocument.getElementById(this.anchor.id);
    if (!row || !this.list.contains(row)) {
      this.anchor = this.visibleRow();
      return;
    }
    const delta =
      row.getBoundingClientRect().top -
      this.el.getBoundingClientRect().top -
      this.anchor.offset;
    // Browser scroll anchoring may have done some or all of the work.
    if (Math.abs(delta) >= 1) {
      this.restoredTop = this.el.scrollTop + delta;
      this.el.scrollTop = this.restoredTop;
    }
  },

  toBottom() {
    const { scrollHeight, scrollTop, clientHeight } = this.el;
    if (Math.abs(scrollHeight - clientHeight - scrollTop) >= 1)
      this.el.scrollTop = scrollHeight;
  },

  destroyed() {
    this.releaseViewport?.();
    this.el.removeEventListener("scroll", this.onScroll);
    this.el.removeEventListener("chat:latest", this.jump);
    this.el.removeEventListener("chat:caught-up", this.clearIndicator);
    this.el.removeEventListener("chat:incoming", this.onIncoming);
    this.el.removeEventListener("scrollend", this.settled);
    this.settled();
    this.latest?.removeEventListener("click", this.onJump);
    this.mutationObserver?.disconnect();
    if (this.resizeObserver) this.resizeObserver.disconnect();
  },
};

export default ChatScrollHook;
