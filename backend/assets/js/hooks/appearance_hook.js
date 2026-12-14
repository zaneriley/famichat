// The server resolves shared choices. Local choices never enter a LiveView
// payload. They may only select IDs offered in the bundled picker.
export function resolveAppearance(shared, local, plain, styles) {
  if (plain) return "plain";
  if (local && styles.includes(local)) return local;
  return shared;
}

// A different attribute value restarts a different CSS animation without
// measuring layout. The static DOM is already in the final state.
function reveal(element, name) {
  if (!name || name === "plain") return;
  element.dataset.reveal = name;
}

function finishReveal({ target, animationName }) {
  if (animationName === `scene-${target.dataset.reveal}`) {
    delete target.dataset.reveal;
  }
}

function read(key) {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

const Appearance = {
  mounted() {
    const chat = this.el.closest("[data-conversation-id]");
    const dialog = this.el.querySelector("dialog");
    const form = dialog.querySelector("form");
    const { scope, style, plain } = form.elements;
    const error = form.querySelector('[role="alert"]');
    const save = form.querySelector('[type="submit"]');
    const styles = Array.from(style, (item) => item.value);
    const key = `famichat:appearance:${chat.dataset.userId}`;
    const localKey = `${key}:${chat.dataset.conversationId}`;
    const local = read(localKey);
    let choices = JSON.parse(this.el.dataset.choices);
    let inherited = JSON.parse(this.el.dataset.inheritedStyles);
    let shared = chat.dataset.appearance;
    let personal = styles.includes(local) ? local : "";
    let simple = read(key) === "plain";

    const header = chat.querySelector(".ac-chat-header");
    header.addEventListener("animationend", finishReveal);
    header.addEventListener("animationcancel", finishReveal);
    this.header = header;
    const motion = window.matchMedia(
      "(prefers-reduced-motion: no-preference) and (forced-colors: none)",
    );
    // A pseudo-element removed mid-transition may never dispatch cancel.
    // Do not replay a stale gesture when motion is enabled again.
    this.motion = motion;
    const clearPreviews = () => {
      for (const item of dialog.querySelectorAll("[data-reveal]")) {
        delete item.dataset.reveal;
      }
    };
    motion.onchange = () => {
      delete header.dataset.reveal;
      clearPreviews();
    };
    const apply = (pointer = false) => {
      const next = resolveAppearance(shared, personal, simple, styles);
      if (next === chat.dataset.appearance) return;
      chat.dataset.appearance = next;
      delete header.dataset.reveal;
      if (pointer && motion.matches) reveal(header, next);
    };
    apply();

    const showParent = () => {
      const parent = scope.value === "local" ? shared : inherited[scope.value];
      const label = form.querySelector(`[data-style="${parent}"]`);
      form.querySelector("[data-inherited]").textContent =
        ` · ${label.textContent.trim()}`;
    };
    const select = () => {
      const value =
        scope.value === "local" ? personal : choices[scope.value] || "";
      for (const item of style) item.checked = item.value === value;
      // The native select clips long translations. Its visible label wraps.
      form.querySelector("[data-scope-name]").textContent =
        scope.selectedOptions[0].textContent.trim();
      form.querySelector("[data-shared-hint]").hidden = scope.value === "local";
      showParent();
      error.hidden = true;
    };
    // Keyboard activation, Escape and assistive clicks are immediate.
    dialog.onkeydown = dialog.oncancel = () => {
      delete dialog.dataset.pointer;
    };
    dialog.onpointerdown = () => {
      dialog.dataset.pointer = "";
    };
    // A late shared save can finish after the reader reopens the picker.
    let opening = 0;
    this.el.querySelector("button").onclick = (event) => {
      opening++;
      // Closing mid-preview can leave a swatch marked for replay.
      clearPreviews();
      dialog.toggleAttribute("data-pointer", event.detail > 0);
      scope.value = "local";
      plain.checked = simple;
      select();
      dialog.showModal();
    };
    scope.onchange = select;
    form.onchange = ({ target }) => {
      if (
        target.name === "style" &&
        dialog.hasAttribute("data-pointer") &&
        motion.matches &&
        chat.dataset.appearance !== "plain" &&
        !plain.checked
      ) {
        reveal(target.closest("label"), target.value);
      }
    };
    form.querySelector("[data-cancel]").onclick = () => dialog.close();
    form.onsubmit = async (event) => {
      event.preventDefault();
      if (save.disabled) return;
      save.disabled = true;
      error.hidden = true;
      const submitted = opening;
      const pointer = dialog.hasAttribute("data-pointer");
      const target = scope.value;
      const selected = style.value;
      const reader = plain.checked;
      let saved = false;
      try {
        // A retry after a blocked device write must not repeat a shared edit.
        if (target !== "local" && selected !== (choices[target] || "")) {
          const reply = await this.pushEvent("save-appearance", {
            scope: target,
            style: selected,
          });
          if (reply.error) throw new Error("appearance");
          choices = reply.choices;
          shared = reply.shared;
          inherited = reply.inherited;
          saved = true;
          showParent();
        } else if (target === "local" && personal !== selected) {
          localStorage.setItem(localKey, selected);
          personal = selected;
          saved = true;
        }
        if (simple !== reader) {
          localStorage.setItem(key, reader ? "plain" : "");
          simple = reader;
        }
        apply(pointer && dialog.open && submitted === opening);
        if (submitted === opening) dialog.close();
      } catch {
        apply();
        if (submitted === opening && dialog.open) {
          error.querySelector("[data-feedback]").textContent = saved
            ? error.dataset.partial
            : error.dataset.failed;
          error.hidden = false;
          error.scrollIntoView?.({ block: "nearest" });
        }
      } finally {
        save.disabled = false;
      }
    };
  },
  destroyed() {
    this.motion.onchange = null;
    this.header.removeEventListener("animationend", finishReveal);
    this.header.removeEventListener("animationcancel", finishReveal);
  },
};
export default Appearance;
