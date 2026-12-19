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

// The first explicitly set ancestor is also the name of the reset action.
// Keep two identical looking themes distinct when one follows its parent.
export function sourceOf(choices, scope) {
  const chain = ["local", "group", "family", "community"];
  return (
    chain.slice(chain.indexOf(scope) + 1).find((key) => choices[key]) || "app"
  );
}

const Appearance = {
  mounted() {
    const chat = this.el.closest("[data-conversation-id]");
    const dialog = this.el.querySelector("dialog");
    const form = dialog.querySelector("form");
    const group = form.querySelector("fieldset");
    const radios = Array.from(group.querySelectorAll("input"));
    const styles = radios.map((input) => input.value);
    const names = JSON.parse(this.el.dataset.styleNames);
    const reset = group.querySelector('input[value=""]').closest("label");
    const sources = JSON.parse(this.el.dataset.sources);
    const error = form.querySelector('[role="alert"]');
    const save = form.querySelector('[type="submit"]');
    const close = form.querySelector("[data-cancel]");
    const profile = chat.querySelector("#profile-plain");
    const plain = profile.querySelector("input");
    const profileError = profile.querySelector('[role="alert"]');
    const key = `famichat:appearance:${chat.dataset.userId}`;
    const localKey = `${key}:${chat.dataset.conversationId}`;
    let choices = JSON.parse(this.el.dataset.choices);
    let inherited = JSON.parse(this.el.dataset.inheritedStyles);
    let shared = this.el.dataset.shared;
    const local = read(localKey);
    let personal = styles.includes(local) ? local : "";
    let simple = read(key) === "plain";
    let scope = "local";
    let pending = false;
    let opening = 0;
    const header = chat.querySelector(".ac-chat-header");
    const motion = window.matchMedia(
      "(prefers-reduced-motion: no-preference) and (forced-colors: none)",
    );
    const events = new AbortController();
    this.events = events;
    const on = (el, name, fn) =>
      el.addEventListener(name, fn, { signal: events.signal });
    on(header, "animationend", finishReveal);
    on(header, "animationcancel", finishReveal);
    on(motion, "change", () => {
      delete header.dataset.reveal;
    });
    const apply = (animate = true) => {
      plain.checked = simple;
      const next = resolveAppearance(shared, personal, simple, styles);
      if (next === chat.dataset.appearance) return;
      chat.dataset.appearance = next;
      delete header.dataset.reveal;
      if (
        animate &&
        document.documentElement.hasAttribute("data-pointer-input") &&
        motion.matches
      )
        reveal(header, next);
    };
    const selectSaved = () => {
      const here = scope === "local";
      const value = here ? personal : choices[scope] || "";
      const locked = here && simple;
      group.hidden = locked;
      group.disabled = pending && !here;
      form.querySelector("[data-plain-only]").hidden = !locked;
      form.elements.plain.checked = simple;
      reset.querySelector(".pref-label").textContent =
        sources[sourceOf(choices, scope)];
      reset.querySelector(".pref-detail").textContent =
        names[here ? shared : inherited[scope]];
      for (const radio of radios) radio.checked = radio.value === value;
      form.querySelector("[data-shared-hint]").hidden = here;
      save.parentElement.hidden = here;
      save.disabled = true;
    };

    // A local preference commits immediately. Storage failure restores both
    // the native control and the rendered chat to their last saved state.
    const writeLocal = (input, alert) => {
      alert.hidden = true;
      const isPlain = input.name === "plain";
      try {
        if (isPlain) {
          localStorage.setItem(key, input.checked ? "plain" : "");
          simple = input.checked;
        } else {
          localStorage.setItem(localKey, input.value);
          personal = input.value;
        }
      } catch {
        alert.hidden = false;
      }
      apply(!isPlain);
      selectSaved();
      if (isPlain && !simple && dialog.open)
        group.querySelector(":checked").focus();
      if (!alert.hidden) alert.scrollIntoView?.({ block: "nearest" });
    };

    const open = (trigger, event) => {
      // The header can move across the window as themes change. Anchor to
      // its opening side once so the panel stays under the pointer.
      const left = trigger.getBoundingClientRect().left < window.innerWidth / 2;
      dialog.toggleAttribute(
        "data-start",
        left !== trigger.matches(":dir(rtl)"),
      );
      opening++;
      scope = trigger.dataset.editAppearance || "local";
      dialog.querySelector("h2").textContent =
        scope === "local" ? this.el.dataset.title : trigger.textContent.trim();
      dialog.toggleAttribute("data-pointer", event.detail > 0);
      error.hidden = true;
      selectSaved();
      dialog.showModal();
      (group.hidden
        ? form.elements.plain
        : group.querySelector(":checked")
      ).focus({ preventScroll: true });
    };
    apply(false);
    on(plain, "change", () => writeLocal(plain, profileError));
    const button = this.el.querySelector("button");
    on(button, "click", (event) => open(button, event));
    on(chat, "click", (event) => {
      const edit = event.target.closest("[data-edit-appearance]");
      if (edit) open(edit, event);
    });
    on(close, "click", () => dialog.close());

    on(dialog, "keydown", () => {
      delete dialog.dataset.pointer;
    });
    on(form, "change", ({ target }) => {
      if (scope === "local") return writeLocal(target, error);
      error.hidden = true;
      save.disabled = target.value === (choices[scope] || "");
    });
    on(form, "submit", async (event) => {
      event.preventDefault();
      if (scope === "local" || pending || save.disabled) return;
      const submitted = opening;
      pending = true;
      group.disabled = save.disabled = true;
      error.hidden = true;
      try {
        const reply = await this.pushEvent("save-appearance", {
          scope,
          style: group.querySelector(":checked").value,
        });
        if (reply.error) throw new Error("appearance");
        choices = reply.choices;
        inherited = reply.inherited;
        shared = reply.shared;
        apply(submitted === opening && dialog.open);
        if (submitted === opening) dialog.close();
        else selectSaved();
      } catch {
        if (submitted !== opening) return;
        save.disabled = false;
        error.hidden = false;
        error.scrollIntoView?.({ block: "nearest" });
      } finally {
        pending = false;
        group.disabled = false;
      }
    });
  },
  destroyed() {
    this.events.abort();
  },
};
export default Appearance;
