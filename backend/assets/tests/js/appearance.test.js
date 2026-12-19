import { afterEach, expect, it, vi } from "vitest";
import Appearance, {
  resolveAppearance,
  sourceOf,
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

afterEach(() => {
  vi.restoreAllMocks();
  document.body.replaceChildren();
  localStorage.clear();
  vi.unstubAllGlobals();
});

it("identifies the actual ancestor even when several choices look the same", () => {
  const all = { group: "cutout", family: "cutout", community: "cutout" };
  expect(
    ["local", "group", "family", "community"].map((scope) =>
      sourceOf(all, scope),
    ),
  ).toEqual(["group", "family", "community", "app"]);
  expect(sourceOf({ ...all, family: null }, "group")).toBe("community");
  expect(sourceOf({}, "local")).toBe("app");
});

function mount(motion = true) {
  const media = Object.assign(new EventTarget(), { matches: motion });
  vi.stubGlobal("matchMedia", () => media);
  document.body.innerHTML = `
  <div data-appearance="meadow" data-conversation-id="chat" data-user-id="test">
    <header class="ac-chat-header">
      <div data-shared="meadow" data-choices='{"family":"meadow","community":"cutout"}'
        data-inherited-styles='{"family":"cutout"}'
        data-style-names='{"meadow":"Meadow","cutout":"Cutout","homelab":"Homelab","plain":"Plain"}'
        data-sources='{"family":"Family","community":"Community"}' data-title="Chat theme">
        <button></button>
        <dialog><form>
          <h2></h2><button type="button" data-cancel></button>
          <div data-plain-only><input name="plain" type="checkbox"></div>
          <fieldset>
            <label><input type="radio" name="style" value=""><span class="pref-label"></span><span class="pref-detail"></span></label>
            ${["cutout", "meadow", "homelab", "plain"].map((id) => `<label><input type="radio" name="style" value="${id}"></label>`).join("")}
          </fieldset>
          <div data-shared-hint></div><div role="alert" hidden></div>
          <div><button type="submit"></button></div>
        </form></dialog>
      </div>
    </header>
    <div id="profile-plain"><input type="checkbox" name="plain"><div role="alert" hidden></div></div>
    <button data-edit-appearance="family">Family theme</button>
  </div>`;
  const el = document.querySelector("[data-choices]");
  const chat = el.closest("[data-appearance]");
  const dialog = el.querySelector("dialog");
  dialog.showModal = () => {
    dialog.open = true;
  };
  dialog.close = () => {
    dialog.open = false;
  };
  const hook = { ...Appearance, el, pushEvent: vi.fn() };
  hook.mounted();
  const open = () => el.querySelector("button").click();
  const family = () => chat.querySelector("[data-edit-appearance]").click();
  const pick = (id) => dialog.querySelector(`input[value="${id}"]`).click();
  const apply = dialog.querySelector('[type="submit"]');
  const plain = chat.querySelector("#profile-plain input");
  const selected = () => dialog.querySelector("fieldset :checked").value;
  return {
    hook,
    chat,
    open,
    family,
    pick,
    apply,
    plain,
    selected,
    dialog,
    media,
  };
}

it("changes only this chat immediately, restores its saved value and follows a reset", () => {
  const { hook, chat, open, pick, apply, selected, dialog } = mount();
  open();
  expect(apply.parentElement.hidden).toBe(true);
  expect(dialog.querySelector(".pref-label").textContent).toBe("Family");
  pick("cutout");
  expect(chat.dataset.appearance).toBe("cutout");
  expect(dialog.open).toBe(true);
  dialog.close();
  open();
  expect(selected()).toBe("cutout");
  pick("");
  expect(chat.dataset.appearance).toBe("meadow");
  expect(hook.pushEvent).not.toHaveBeenCalled();
});

it("a browser override replaces the available choices and preserves the chat preference", () => {
  const { hook, chat, open, pick, plain, selected, dialog } = mount();
  open();
  pick("homelab");
  dialog.close();
  plain.click();
  open();
  expect(chat.dataset.appearance).toBe("plain");
  expect(dialog.querySelector("fieldset").hidden).toBe(true);
  dialog.querySelector("[name=plain]").click();
  expect(plain.checked).toBe(false);
  expect(selected()).toBe("homelab");
  expect(chat.dataset.appearance).toBe("homelab");
  expect(hook.pushEvent).not.toHaveBeenCalled();
});

it("restores the saved radio and switch when a local write fails", () => {
  const { chat, open, pick, dialog, plain, selected } = mount();
  open();
  pick("homelab");
  vi.spyOn(Storage.prototype, "setItem").mockImplementation(() => {
    throw new Error("blocked");
  });
  pick("cutout");
  expect(selected()).toBe("homelab");
  expect(dialog.querySelector("[role=alert]").hidden).toBe(false);
  dialog.close();
  plain.click();
  expect(plain.checked).toBe(false);
  expect(chat.dataset.appearance).toBe("homelab");
  expect(chat.querySelector("#profile-plain [role=alert]").hidden).toBe(false);
});

it("requires explicit confirmation for shared settings, cancels cleanly and retries a failure", async () => {
  const { hook, chat, family, pick, apply, dialog, selected } = mount();
  family();
  expect(dialog.querySelector(".pref-detail").textContent).toBe("Cutout");
  expect(dialog.querySelector(".pref-label").textContent).toBe("Community");
  expect(apply.disabled).toBe(true);
  pick("homelab");
  expect(chat.dataset.appearance).toBe("meadow");
  dialog.querySelector("[data-cancel]").click();
  expect(hook.pushEvent).not.toHaveBeenCalled();
  family();
  expect(selected()).toBe("meadow");
  pick("homelab");
  hook.pushEvent.mockResolvedValueOnce({ error: true });
  apply.click();
  await Promise.resolve();
  expect(dialog.open).toBe(true);
  expect(apply.disabled).toBe(false);
  expect(dialog.querySelector("[role=alert]").hidden).toBe(false);
  hook.pushEvent.mockResolvedValueOnce({
    choices: { family: "homelab" },
    inherited: { family: "cutout" },
    shared: "homelab",
  });
  apply.click();
  apply.click();
  await Promise.resolve();
  expect(hook.pushEvent).toHaveBeenCalledTimes(2);
  expect(hook.pushEvent).toHaveBeenCalledWith("save-appearance", {
    scope: "family",
    style: "homelab",
  });
  expect(chat.dataset.appearance).toBe("homelab");
  expect(dialog.open).toBe(false);
  expect(localStorage.length).toBe(0);
});

it("a late shared save neither closes a reopened picker nor overwrites a personal choice", async () => {
  const { hook, chat, family, open, pick, apply, dialog, selected } = mount();
  const { promise, resolve } = Promise.withResolvers();
  hook.pushEvent.mockReturnValueOnce(promise);
  family();
  pick("cutout");
  apply.click();
  dialog.close();
  open();
  pick("homelab");
  resolve({
    choices: { family: "cutout" },
    shared: "cutout",
    inherited: { family: "meadow" },
  });
  await promise;
  expect(dialog.open).toBe(true);
  expect(selected()).toBe("homelab");
  expect(chat.dataset.appearance).toBe("homelab");
  expect(dialog.querySelector(".pref-detail").textContent).toBe("Cutout");
});

it.each([
  [true, true, "cutout"],
  [false, true, undefined],
  [true, false, undefined],
])(
  "motion %s, pointer %s respects immediate keyboard and reduced-motion choices",
  (motion, pointer, expected) => {
    const { hook, open, pick, media, chat, plain } = mount(motion);
    const header = chat.querySelector("header");
    document.documentElement.toggleAttribute("data-pointer-input", pointer);
    open();
    pick("cutout");
    expect(header.dataset.reveal).toBe(expected);
    pick("homelab");
    header.dispatchEvent(
      Object.assign(new Event("animationcancel"), {
        animationName: "scene-cutout",
      }),
    );
    expect(header.dataset.reveal).toBe(expected ? "homelab" : undefined);
    media.dispatchEvent(new Event("change"));
    expect(header.dataset.reveal).toBeUndefined();
    plain.click();
    expect(chat.dataset.appearance).toBe("plain");
    plain.click();
    expect(chat.dataset.appearance).toBe("homelab");
    expect(header.dataset.reveal).toBeUndefined();
    pick("plain");
    expect(header.dataset.reveal).toBeUndefined();
    hook.destroyed();
    document.documentElement.removeAttribute("data-pointer-input");
  },
);
