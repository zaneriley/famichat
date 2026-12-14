import { afterEach, expect, it, vi } from "vitest";
import Appearance, {
  inheritedStyle,
  resolveAppearance,
} from "../../js/hooks/appearance_hook";

it("keeps a reader's Plain choice above chat and shared settings", () => {
  const styles = ["meadow", "cutout", "homelab", "plain"];
  for (const shared of styles) {
    for (const local of [...styles, "", null, "unknown"]) {
      for (const plain of [true, false]) {
        let expected = shared;
        if (styles.includes(local)) expected = local;
        if (plain) expected = "plain";
        expect(resolveAppearance(shared, local, plain, styles)).toBe(expected);
      }
    }
  }
});

it("names the inherited choice before a reader resets a scope", () => {
  const current = { community: "cutout", family: "plain", group: "homelab" };
  expect(inheritedStyle("local", current, "homelab")).toBe("homelab");
  expect(inheritedStyle("group", current)).toBe("plain");
  expect(inheritedStyle("group", { ...current, family: null })).toBe("cutout");
  expect(inheritedStyle("family", current)).toBe("cutout");
  expect(inheritedStyle("community", current)).toBe("meadow");
});

afterEach(() => {
  document.body.replaceChildren();
  localStorage.clear();
  vi.unstubAllGlobals();
});

function mount(motion = true) {
  vi.stubGlobal("matchMedia", () => ({ matches: motion }));
  document.body.innerHTML = `
    <div data-appearance="meadow" data-conversation-id="chat" data-user-id="test">
      <header class="ac-chat-header">
        <div data-choices='{"family":"meadow"}'>
          <button></button>
          <dialog><form>
            <bdi data-scope-name></bdi><select name="scope"><option value="local">Here</option><option value="family">Family</option></select>
            <label data-style="meadow"><input type="radio" name="style" value="meadow">Meadow</label>
            <label data-style="cutout"><input type="radio" name="style" value="cutout">Cutout</label>
            <label data-style="homelab"><input type="radio" name="style" value="homelab">Homelab</label>
            <label data-style=""><input type="radio" name="style" value=""><bdi data-inherited></bdi></label>
            <input name="plain" type="checkbox">
            <div role="alert" hidden></div>
            <button data-cancel type="button"></button>
            <button type="submit"></button>
          </form></dialog>
        </div>
      </header>
    </div>`;
  const el = document.querySelector("[data-choices]");
  const chat = el.closest("[data-appearance]");
  const dialog = el.querySelector("dialog");
  const form = el.querySelector("form");
  dialog.showModal = () => {
    dialog.open = true;
  };
  dialog.close = () => {
    dialog.open = false;
  };
  const hook = { ...Appearance, el, pushEvent: vi.fn() };
  hook.mounted();
  const open = (detail = 1) =>
    el
      .querySelector("button")
      .dispatchEvent(new MouseEvent("click", { detail }));
  const save = (style) => {
    form.elements.style.value = style;
    return form.onsubmit(new Event("submit"));
  };
  return { chat, dialog, form, hook, open, save };
}

it.each([
  [true, 1, "cutout"],
  [true, 0, undefined],
  [false, 1, undefined],
])(
  "commits immediately even without motion (motion %s, click detail %s)",
  async (motion, detail, effect) => {
    const { chat, dialog, hook, open, save } = mount(motion);
    expect(hook.header.dataset.reveal).toBeUndefined();
    open(detail);
    await save("cutout");
    expect(dialog.open).toBe(false);
    expect(chat.dataset.appearance).toBe("cutout");
    expect(hook.header.dataset.reveal).toBe(effect);
    expect(hook.pushEvent).not.toHaveBeenCalled();
    hook.destroyed();
  },
);

it("a previous cancellation cannot clear a new reveal or animate Plain", async () => {
  const { chat, form, hook, open, save } = mount();
  open();
  await save("cutout");
  open();
  await save("homelab");
  hook.header.dispatchEvent(
    Object.assign(new Event("animationcancel"), {
      animationName: "scene-cutout",
    }),
  );
  expect(hook.header.dataset.reveal).toBe("homelab");
  hook.header.dispatchEvent(
    Object.assign(new Event("animationend"), {
      animationName: "scene-homelab",
    }),
  );
  expect(hook.header.dataset.reveal).toBeUndefined();
  open();
  form.elements.plain.checked = true;
  await save("cutout");
  expect(chat.dataset.appearance).toBe("plain");
  expect(hook.header.dataset.reveal).toBeUndefined();
  hook.destroyed();
});

it("a delayed shared save leaves a reopened picker in place", async () => {
  const { dialog, form, hook, open, save } = mount();
  const { promise, resolve } = Promise.withResolvers();
  hook.pushEvent.mockReturnValueOnce(promise);
  open();
  form.elements.scope.value = "family";
  form.elements.scope.dispatchEvent(new Event("change"));
  expect(form.querySelector("[data-scope-name]").textContent).toBe("Family");
  const pending = save("cutout");
  dialog.close();
  open();
  resolve({ choices: { family: "cutout" }, shared: "cutout" });
  await pending;
  expect(dialog.open).toBe(true);
  expect(hook.header.dataset.reveal).toBeUndefined();
  hook.destroyed();
});

it("drops a reveal if the motion preference changes mid-gesture", async () => {
  const { hook, open, save } = mount();
  open();
  await save("homelab");
  expect(hook.header.dataset.reveal).toBe("homelab");
  hook.motion.onchange();
  expect(hook.header.dataset.reveal).toBeUndefined();
  hook.destroyed();
  expect(hook.motion.onchange).toBeNull();
});
