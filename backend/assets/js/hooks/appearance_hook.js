// The server resolves shared choices. Local choices never enter a LiveView
// payload. They may only select IDs offered in the bundled picker.
export function resolveAppearance(shared, local, plain, styles) {
  if (plain) return "plain";
  if (local && styles.includes(local)) return local;
  return shared;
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
    let shared = chat.dataset.appearance;
    let personal = styles.includes(local) ? local : "";
    let simple = read(key) === "plain";

    const apply = () => {
      chat.dataset.appearance = resolveAppearance(
        shared,
        personal,
        simple,
        styles,
      );
    };
    apply();

    const select = () => {
      const value =
        scope.value === "local" ? personal : choices[scope.value] || "";
      for (const item of style) item.checked = item.value === value;
      error.hidden = true;
    };
    this.el.querySelector("button").onclick = () => {
      scope.value = "local";
      plain.checked = simple;
      select();
      dialog.showModal();
    };
    scope.onchange = select;
    form.querySelector("[data-cancel]").onclick = () => dialog.close();
    form.onsubmit = async (event) => {
      event.preventDefault();
      if (save.disabled) return;
      save.disabled = true;
      error.hidden = true;
      const target = scope.value;
      const selected = style.value;
      const reader = plain.checked;
      try {
        if (target !== "local") {
          const reply = await this.pushEvent("save-appearance", {
            scope: target,
            style: selected,
          });
          if (reply.error) throw new Error("appearance");
          choices = reply.choices;
          shared = reply.shared;
        } else if (personal !== selected) {
          localStorage.setItem(localKey, selected);
          personal = selected;
        }
        if (simple !== reader) {
          localStorage.setItem(key, reader ? "plain" : "");
          simple = reader;
        }
        dialog.close();
      } catch {
        error.hidden = false;
      } finally {
        apply();
        save.disabled = false;
      }
    };
  },
};
export default Appearance;
