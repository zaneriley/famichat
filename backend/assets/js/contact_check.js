import { draw, readPhoto } from "./qr";

// The decision stays here. Neither a LiveView event nor a message from a
// different tab can confirm the comparison.
export function contactDialog(root, chat) {
  const dialog = root.querySelector("#contact-check");
  if (!dialog) return;
  const details = root.querySelector("#chat-details");
  const notice = root.querySelector("#contact-warning");
  const find = (selector) => dialog.querySelector(selector);
  const file = find("input");
  const canvas = find("canvas");
  const call = find("[data-call]");
  const match = find("[data-match]");
  const different = find("[data-differ]");
  const content = find("[data-compare]");
  let session;
  const current = (s) => s && s === session && dialog.open;
  function result(name) {
    for (const el of dialog.querySelectorAll("[data-result]"))
      el.hidden = el.dataset.result !== name;
    content.hidden = ["loading", "different", "failed", "unsaved"].includes(
      name,
    );
  }
  call.ontoggle = () => {
    match.hidden = !call.open && !session?.matched;
  };
  function busy(value) {
    match.disabled = different.disabled = file.disabled = value;
  }
  function clear() {
    session?.scan.abort();
    session = null;
    canvas.width = 0;
    call.open = false;
    match.hidden = true;
    file.value = "";
    find("[data-fingerprint]").textContent = "";
    find("[data-person]").textContent = "";
  }
  async function launch(event) {
    const button = event.target.closest("[data-check-person]");
    if (!button || !details.contains(button)) return;
    const s = { button, scan: new AbortController() };
    session = s;
    find("[data-person]").textContent = button.dataset.name;
    result("loading");
    details.close();
    dialog.showModal();
    dialog.scrollTop = 0;
    try {
      s.chat = await chat();
      if (!current(s)) return;
      s.check = await s.chat.compare(button.dataset.checkPerson);
      if (!current(s)) return;
      draw(canvas, s.check.qr);
      find("[data-fingerprint]").textContent = s.check.code
        .match(/.{16}/g)
        .map((line) => line.match(/.{4}/g).join(" "))
        .join("\n");
      const resume = s.check.held;
      if (resume) notice.hidden = false;
      find("[data-resume]").hidden = !resume;
      find("[data-normal]").hidden = resume;
      result(s.check.status);
      busy(false);
    } catch {
      if (current(s)) result("failed");
    }
  }
  async function decide(s, accepted) {
    if (!current(s) || !s.check || s.saving) return;
    s.saving = true;
    busy(true);
    try {
      if (accepted) await s.check.confirm();
      else await s.check.pause();
      s.chat.tick();
      if (!current(s)) return;
      if (!accepted) notice.hidden = false;
      result(accepted ? "checked" : "different");
      content.hidden = true;
    } catch {
      if (current(s)) result(accepted ? "failed" : "unsaved");
    } finally {
      if (current(s)) {
        dialog.scrollTop = 0;
        find("[data-dismiss]").focus();
      }
    }
  }
  file.onchange = async () => {
    const s = session;
    const photo = file.files[0];
    if (!photo || !current(s)) return;
    file.value = "";
    s.matched = false;
    match.hidden = !call.open;
    busy(true);
    let text;
    try {
      text = await readPhoto(photo, s.scan.signal);
    } catch (error) {
      if (error.name === "AbortError") {
        if (current(s)) busy(false);
        return;
      }
    }
    if (!current(s)) return;
    const verdict = s.check.scan(text);
    if (verdict === "different") return decide(s, false);
    s.matched = verdict === "matched";
    result(s.matched ? "matched" : "unreadable");
    busy(false);
    if (s.matched) {
      match.hidden = false;
      match.focus();
    }
  };
  details.addEventListener("click", launch);
  notice.querySelector("button").onclick = () => details.showModal();
  match.onclick = () => decide(session, true);
  different.onclick = () => decide(session, false);
  find("[data-dismiss]").onclick = () => dialog.close();
  dialog.onclose = () => {
    const button = session?.button;
    clear();
    if (button?.isConnected) {
      details.showModal();
      button.focus();
    }
  };
  function reset() {
    clear();
    dialog.close();
    notice.hidden = true;
  }
  return {
    paused: () => !notice.hidden,
    update: (paused) => {
      notice.hidden = !paused;
    },
    reset,
    destroy() {
      details.removeEventListener("click", launch);
      reset();
    },
  };
}
