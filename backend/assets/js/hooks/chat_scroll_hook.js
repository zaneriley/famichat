/**
 * ChatScrollHook - keeps the message list at the newest message.
 *
 * The list opens at the bottom. It stays at the bottom when a message comes
 * in, or when the list gets shorter (a phone keyboard opens). But a person
 * who went up to read old messages is not moved.
 */

// "At the bottom" has a small margin, in CSS pixels.
const NEAR_BOTTOM = 80;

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
    this.el.removeAttribute("data-reading-history");

    this.onScroll = () => {
      // WebKit can clamp scrollTop between a resize and the observer.
      // A layout change must not be mistaken for a reader scrolling up.
      if (
        this.resizeObserver &&
        (this.width !== this.el.clientWidth ||
          this.height !== this.el.clientHeight)
      )
        return;
      const follows = this.atBottom();
      this.anchor = follows ? null : this.visibleRow();
      if (this.follows === follows) return;
      this.follows = follows;
      this.el.toggleAttribute("data-reading-history", !follows);
    };
    this.el.addEventListener("scroll", this.onScroll, { passive: true });

    this.mutationObserver = new MutationObserver(() => this.follow());
    this.mutationObserver.observe(this.el, { childList: true, subtree: true });

    if (typeof ResizeObserver === "function") {
      // A keyboard resizes the pane. Rewrapped text and late media can
      // change only the list. Both must preserve the same reading position.
      this.resizeObserver = new ResizeObserver(() => this.reflow());
      if (this.list) this.resizeObserver.observe(this.list);
      this.resizeObserver.observe(this.el);
    }

    this.toBottom();
  },

  updated() {
    // A LiveView patch can remove client-only attributes.
    this.el.toggleAttribute("data-reading-history", !this.follows);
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
    if (this.follows) return this.toBottom();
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
    if (Math.abs(delta) >= 1) this.el.scrollTop += delta;
  },

  follow() {
    if (this.follows) this.toBottom();
  },

  toBottom() {
    this.el.scrollTop = this.el.scrollHeight;
  },

  destroyed() {
    this.releaseViewport?.();
    this.el.removeEventListener("scroll", this.onScroll);
    this.mutationObserver.disconnect();
    if (this.resizeObserver) this.resizeObserver.disconnect();
  },
};

export default ChatScrollHook;
