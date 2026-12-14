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
  // The saved comparison remains authoritative until a fresh decision.
  // Only the current interaction can supply a new match.
  function canCompare(phase) {
    return ["ready", "matched", "unreadable", "reader"].includes(phase);
  }
  function canConfirm(phase) {
    return phase === "matched" || (call.open && canCompare(phase));
  }
  function render(s, phase) {
    s.phase = phase;
    const ready = phase === "ready";
    const reading = phase === "reading";
    const status = ready || reading ? s.check.status : phase;
    for (const el of dialog.querySelectorAll("[data-result]"))
      el.hidden = el.dataset.result !== status;
    content.hidden = !reading && !canCompare(phase);
    content.setAttribute("aria-busy", String(reading));
    file.disabled = different.disabled = !canCompare(phase);
    match.hidden = match.disabled = !canConfirm(phase);
  }
  call.ontoggle = () => {
    if (current(session)) render(session, session.phase);
  };
  function clear() {
    session?.photoRead?.abort();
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
    const s = { button };
    session = s;
    find("[data-person]").textContent = button.dataset.name;
    render(s, "loading");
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
      render(s, "ready");
    } catch {
      if (current(s)) render(s, "failed");
    }
  }
  function decide(s, accepted) {
    if (!current(s) || !s.check) return;
    if (accepted ? !canConfirm(s.phase) : !canCompare(s.phase)) return;
    return save(s, accepted);
  }
  async function save(s, accepted) {
    render(s, "saving");
    try {
      if (accepted) await s.check.confirm();
      else await s.check.pause();
      s.chat.tick();
      if (!current(s)) return;
      if (!accepted) notice.hidden = false;
      render(s, accepted ? "checked" : "different");
    } catch {
      if (current(s)) render(s, accepted ? "failed" : "unsaved");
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
    if (!photo || !current(s) || !canCompare(s.phase)) return;
    file.value = "";
    call.open = false;
    const photoRead = new AbortController();
    s.photoRead = photoRead;
    render(s, "reading");
    const result = await readPhoto(photo, photoRead.signal);
    if (!current(s) || s.photoRead !== photoRead) return;
    s.photoRead = null;
    if (result.kind === "cancelled") return render(s, "ready");
    if (result.kind === "failed") return render(s, "reader");
    if (result.kind === "unreadable") return render(s, "unreadable");
    const verdict = s.check.scan(result.text);
    if (verdict === "different") return save(s, false);
    render(s, verdict);
    if (verdict === "matched") match.focus();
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
