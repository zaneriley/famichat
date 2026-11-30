/**
 * ChatScrollHook - keeps the message list at the newest message.
 *
 * The list opens at the bottom. It stays at the bottom when a message comes
 * in, or when the list gets shorter (a phone keyboard opens). But a person
 * who went up to read old messages is not moved.
 */

// "At the bottom" has a small margin, in CSS pixels.
const NEAR_BOTTOM = 80;

const ChatScrollHook = {
  mounted() {
    this.follows = true;

    this.onScroll = () => {
      this.follows = this.atBottom();
    };
    this.el.addEventListener("scroll", this.onScroll, { passive: true });

    this.mutationObserver = new MutationObserver(() => this.follow());
    this.mutationObserver.observe(this.el, { childList: true, subtree: true });

    if (typeof ResizeObserver === "function") {
      this.resizeObserver = new ResizeObserver(() => this.follow());
      this.resizeObserver.observe(this.el);
    }

    this.toBottom();
  },

  atBottom() {
    const { scrollHeight, scrollTop, clientHeight } = this.el;
    return scrollHeight - scrollTop - clientHeight <= NEAR_BOTTOM;
  },

  follow() {
    if (this.follows) this.toBottom();
  },

  toBottom() {
    this.el.scrollTop = this.el.scrollHeight;
  },

  destroyed() {
    this.el.removeEventListener("scroll", this.onScroll);
    this.mutationObserver.disconnect();
    if (this.resizeObserver) this.resizeObserver.disconnect();
  },
};

export default ChatScrollHook;
