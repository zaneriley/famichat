import { numberLink } from "./number_link";
import { draw, readPhoto, scanCamera } from "./qr";
import { qrSignIn } from "./qr_sign_in";

// Only the return screen can survive a reload. Rebuild the actual request from
// the enrolled local identity. Never save clipboard contents or grant access
// based on a UI flag.
function returnStep(key, value) {
  try {
    if (value === undefined) {
      const saved = sessionStorage.getItem(key);
      return saved === "clipboard" ? saved : saved === "return" ? "qr" : null;
    }
    if (value)
      sessionStorage.setItem(
        key,
        value === "clipboard" ? "clipboard" : "return",
      );
    else sessionStorage.removeItem(key);
  } catch {
    // A private session can still use the in-memory flow.
  }
}

export function deviceLink(root, approve, refresh, send, me) {
  const dialog = root.querySelector("#device-link");
  if (!dialog) return;
  const find = (selector) => dialog.querySelector(selector);
  const warning = root.querySelector("#device-warning");
  const entry = root.querySelector("#device-entry");
  const needed = root.querySelector("#link-needed");
  const avatar = root.querySelector("#open-profile");
  const menu = root.querySelector("#personal-menu");
  const review = root.querySelector("#review-device");
  const again = find("[data-number-review]");
  let opener;
  const field = find("[data-link-code]");
  const file = find("input");
  const manual = find("[data-manual]");
  const methods = find(".link-actions");
  const notice = find("#link-problem");
  const paste = find("[data-link-paste]");
  const camera = find("[data-camera]");
  const image = find("[data-read-qr]");
  const back = find("[data-link-back]");
  const canvas = find("canvas");
  const progress = `link-step:${root.dataset.deviceId}`;
  let returnMethod = returnStep(progress);
  let pending;
  let step;
  let scan;
  let scanOrigin;
  let cameraIssue;
  let version = 0;
  let request;
  let response;
  let sending = false;
  let gone = false;

  const help = entry.querySelector("#link-waiting details");
  let helpTimer;

  function waiting() {
    if (gone || root.dataset.entry === "waiting") return;
    root.dataset.entry = "waiting";
    helpTimer = setTimeout(() => {
      if (root.dataset.entry === "waiting") help.hidden = false;
    }, 8000);
    refresh();
  }

  function select(data, value) {
    for (const node of dialog.querySelectorAll(`[data-${data}]`)) {
      node.hidden = !node
        .getAttribute(`data-${data}`)
        .split(" ")
        .includes(value);
    }
  }
  const feedback = (value) => select("feedback", value);
  // A failed attempt belongs to its control. Camera availability lasts
  // through other attempts until we close the dialog or retry the camera.
  function problem(value, owner = paste) {
    const invalid = !!value && owner === field;
    if (invalid) {
      field.setAttribute("aria-invalid", "true");
      field.setAttribute("aria-describedby", "link-problem");
    } else if (field.hasAttribute("aria-invalid")) {
      field.removeAttribute("aria-invalid");
      field.setAttribute("aria-describedby", "link-guide");
    }
    const retry = !!value && owner === image && value !== "missing";
    find("[data-image-label]").hidden = retry;
    find("[data-image-retry]").hidden = !retry;
    if (value && owner.nextElementSibling !== notice) owner.after(notice);
    select("problem", value);
    if (invalid) {
      field.focus();
      field.select();
    }
  }

  function showMethods() {
    camera.classList.toggle("link-primary", step === "camera-found");
    const retry = !!cameraIssue && cameraIssue !== "missing";
    camera.hidden =
      cameraIssue === "missing" ||
      !navigator.mediaDevices?.getUserMedia ||
      !globalThis.createImageBitmap;
    find("[data-scan-label]").hidden = retry;
    find("[data-retry-label]").hidden = !retry;
    if (step === "camera-found") find("[data-number-decline]").before(camera);
    else if (retry) image.after(camera);
    else image.before(camera);
    if (step === "camera-found") {
      if (camera.hidden || cameraIssue) problem("no-scan", camera);
    } else if (cameraIssue)
      problem(cameraIssue, camera.hidden ? image : camera);
  }

  function clearInput() {
    version++;
    scan?.abort();
    scan = null;
    field.value = "";
    file.value = "";
    canvas.width = 0;
    manual.hidden = true;
    find("[data-instructions]").hidden = false;
    select("manual-guide");
    methods.hidden = false;
    feedback();
    problem();
  }

  function show(next, qr = false, target) {
    if (gone) return;
    clearInput();
    step = qr && next === "request" ? "qr" : next;
    dialog.dataset.stage = step;
    select("link-step", step);
    find("[data-link-output]").hidden = !qr && step !== "live-qr";
    find("[data-save-qr]").hidden = !qr;
    find(".link-art").hidden = qr || step === "scan" || step === "live-qr";
    dialog.toggleAttribute(
      "data-comparison",
      [
        "starting",
        "occupied",
        "limited",
        "found",
        "camera-found",
        "scan-check",
        "scan-wait",
        "scan-review",
        "answering",
        "compare-new",
        "compare-trusted",
        "confirmed",
        "approved",
        "stopped",
      ].includes(step),
    );
    again.hidden = true;
    if (!pending && step === "stopped") {
      find("[data-show-qr]").hidden = true;
      find("[data-link-copy]").hidden = true;
      find("[data-help]").hidden = true;
    }
    if (["approve", "return", "camera-found"].includes(step)) showMethods();
    find("[data-have-approval]").hidden = step !== "qr";
    if (qr) {
      draw(canvas, output());
      find("[data-show-qr]").hidden = true;
      find("[data-link-copy]").hidden = step !== "response";
    }
    if (step === "review") {
      const canCopy =
        !request.fromQR && Boolean(navigator.clipboard?.writeText);
      find("[data-sign-copy]").hidden = !canCopy;
      find("[data-sign]").hidden = canCopy;
    }
    back.hidden =
      !qr &&
      !["help", "return", "review", "scan", "approve", "live-qr"].includes(
        step,
      ) &&
      !(numbers && step === "request");
    if (step === "return") select("return-guide", returnMethod || "qr");
    if (pending && step !== "scan")
      returnStep(progress, step === "return" && returnMethod);
    if (!dialog.open) dialog.showModal();
    if (target) {
      (target.hidden ? image : target).focus();
      return;
    }
    find(".link-body").scrollTop = 0;
    find(".link-copy").focus({ preventScroll: true });
  }

  function output() {
    return pending ? pending.request : response;
  }

  async function finish(value) {
    const pair = pending;
    busy(true);
    try {
      await pair.finish(value);
      if (pending !== pair || gone) return;
      pending = null;
      returnStep(progress, false);
      waiting();
      dialog.close();
      pair.resolve();
    } finally {
      busy(false);
    }
  }
  const numbers = numberLink({
    root,
    dialog,
    show,
    renderScan(code) {
      if (!code) canvas.width = 0;
      else if (!canvas.width && step === "live-qr") draw(canvas, code);
    },
    // Only the trusted landing screen follows discovery. Never replace a
    // camera, manual entry, signed reply or comparison with a different peer.
    onOffer(offer, previous) {
      if (pending || sending) return;
      if (step === "scan" && scanOrigin === "camera-found") {
        if (!offer) show("guide");
        else if (
          !offer.camera ||
          offer.id !== previous?.id ||
          offer.commitment !== previous?.commitment
        ) {
          show("stopped");
          again.hidden = false;
        }
        return;
      }
      const next = offer?.camera ? "camera-found" : "found";
      if (step === "found" || step === "camera-found") {
        if (!offer) {
          show("guide");
        } else if (previous?.id !== offer.id) {
          show("stopped");
          again.hidden = false;
        } else if (step !== next) show(next);
      } else if (step === "guide" && offer) {
        show(next);
      } else if (["stopped", "approved"].includes(step)) {
        again.hidden = !offer;
      }
    },
    send,
    me,
    approve,
    finish,
    refresh,
  });
  if (numbers) {
    find("[data-number-retry]").onclick = enter;
    find("[data-number-done]").onclick = () => dialog.close();
    again.onclick = enter;
    review.onclick = enter;
  }

  function enter(event) {
    if (sending) return;
    if (!dialog.open) opener = event?.currentTarget;
    menu.close();
    if (pending && returnMethod) show("return");
    else home();
  }
  function home() {
    returnMethod = null;
    if (numbers) pending ? numbers.start(pending.request) : numbers.seek();
    else show(pending ? "request" : "guide");
  }
  const qr = qrSignIn(root, {
    me,
    approve,
    refresh,
    start() {
      numbers?.stop();
      dialog.close();
    },
    back() {
      if (!gone) avatar.focus({ preventScroll: true });
    },
  });
  avatar.onclick = () => menu.showModal();
  find("[data-manual-request]").onclick = () => {
    numbers?.stop();
    show("approve");
  };
  root.querySelector("#link-device").onclick = enter;
  needed.querySelector("button").onclick = enter;
  find("[data-link-close]").onclick = () => dialog.close();
  find("[data-done]").onclick = () => dialog.close();
  find("[data-help]").onclick = () => {
    numbers?.stop();
    show("help");
  };
  find("[data-resume]").onclick = home;
  find("[data-save-qr]").onclick = () => {
    if (step !== "qr" && step !== "response") return;
    const link = document.createElement("a");
    link.download = pending ? "famichat-request.png" : "famichat-approval.png";
    link.href = canvas.toDataURL();
    link.click();
  };
  find("[data-have-approval]").onclick = () => {
    returnMethod = step === "qr" ? "qr" : "clipboard";
    show("return");
  };
  find("[data-use-numbers]").onclick = home;
  find("[data-saved-image]").onclick = () => {
    if (step !== "live-qr") return;
    numbers.stop();
    show("request", true);
  };
  find("[data-show-qr]").onclick = () => {
    if (step === "starting") return numbers.camera();
    if (pending) numbers?.stop();
    show(pending ? "request" : "response", true);
  };
  back.onclick = () => {
    if (step === "scan" && scanOrigin === "camera-found") numbers.seek();
    else if (step === "scan")
      show(pending ? "return" : "approve", false, camera);
    else if (step === "review") {
      request = null;
      show("approve");
    } else if (step === "response") show("response");
    else home();
  };

  find("[data-other-methods]").onclick = () => show(step, false, paste);

  function fallback(readOnly) {
    clearInput();
    manual.hidden = false;
    methods.hidden = !readOnly;
    find("[data-other-methods]").hidden = readOnly;
    find("[data-link-copy]").hidden = true;
    if (readOnly) find(".link-art").hidden = true;
    field.readOnly = readOnly;
    find("#link-hint").hidden = !readOnly;
    field.setAttribute(
      "aria-describedby",
      readOnly ? "link-hint" : "link-guide",
    );
    if (!readOnly) {
      find("[data-instructions]").hidden = true;
      select("manual-guide", step);
    }
    field.value = readOnly ? output() : "";
    find("[data-use-code]").hidden = readOnly;
    find("[data-use-code]").disabled = true;
    field.focus();
    if (readOnly) {
      field.select();
      find("[data-have-approval]").hidden = !pending;
    }
  }

  async function copyOutput() {
    const current = version;
    try {
      await navigator.clipboard.writeText(output());
      if (version !== current) return;
      if (step === "request") {
        returnMethod = "clipboard";
        show("return");
        feedback("request");
      } else feedback("copied");
    } catch {
      if (current === version) fallback(true);
    }
  }
  find("[data-link-copy]").onclick = () => {
    if (step === "live-qr") return;
    if (pending && step !== "request") {
      numbers?.stop();
      show("request");
    }
    return copyOutput();
  };

  // Parsing only routes the UI. The core checks both identities and the
  // signature. A scan or a paste on the trusted browser never signs anything.
  async function receive(text, owner = paste, nativePaste) {
    const fromQR = owner === image || owner === camera;
    const current = ++version;
    scan?.abort();
    const value = text.trim();
    let data;
    try {
      data = JSON.parse(value);
    } catch {
      // A clipboard can contain arbitrary text.
    }
    // A complete return code pasted into the empty fallback field needs
    // no second tap. Leave partial codes and manual edits to the browser.
    if (nativePaste) {
      if (!data?.signer || !data.signature) return;
      nativePaste.preventDefault();
      field.value = value;
    }
    feedback();
    problem();
    if (step === "approve") {
      if (
        !data?.device_id ||
        data.device_id === root.dataset.deviceId ||
        !data.signature_key ||
        data.user_id !== root.dataset.userId
      )
        return problem("request", owner);
      request = { text: value, fromQR };
      show("review");
    } else if (step === "return" && pending && !sending) {
      if (!data?.signer || !data.signature) return problem("return", owner);
      try {
        await finish(value);
      } catch {
        if (pending && current === version && dialog.open)
          problem("invalid", owner);
      }
    }
  }

  function busy(state) {
    sending = state;
    if (methods.hidden) field.readOnly = state;
    for (const control of dialog.querySelectorAll(
      "button:not([data-link-close])",
    )) {
      control.disabled = state;
    }
    if (state) feedback("busy");
    else find('[data-feedback="busy"]').hidden = true;
  }

  paste.onclick = async () => {
    const current = version;
    try {
      const text = await navigator.clipboard.readText();
      if (current === version) {
        if (!text) fallback(false);
        else await receive(text);
      }
    } catch {
      if (current === version) fallback(false);
    }
  };
  field.oninput = () => {
    find("[data-use-code]").disabled = !field.value.trim();
    if (field.hasAttribute("aria-invalid")) problem();
  };
  find("[data-use-code]").onclick = () => receive(field.value, field);
  dialog.onpaste = (event) => {
    if (!["return", "approve"].includes(step) || sending) return;
    const text = event.clipboardData?.getData("text/plain");
    if (!manual.hidden) {
      if (step === "return" && event.target === field && !field.value && text)
        receive(text, field, event);
      return;
    }
    if (text) {
      event.preventDefault();
      receive(text);
    }
  };
  async function read(photo) {
    const origin = step;
    const live = origin === "camera-found";
    if (live ? photo : !["approve", "return"].includes(origin)) return;
    const accept = live ? numbers.scanner() : null;
    scanOrigin = origin;
    if (photo) {
      clearInput();
      feedback("reading");
    } else {
      cameraIssue = null;
      show("scan");
    }
    scan = new AbortController();
    const { signal } = scan;
    const result = photo
      ? await readPhoto(photo, signal)
      : await scanCamera(find("video"), signal);
    if (signal.aborted || !dialog.open) return;
    if (accept && result.kind === "decoded") return accept(result.text);
    const owner = photo ? image : camera;
    if (photo) {
      feedback();
      image.focus();
    } else {
      cameraIssue =
        result.kind === "failed" && result.reason !== "reader"
          ? result.reason
          : null;
      show(origin, false, camera);
      if (cameraIssue) return;
    }
    switch (result.kind) {
      case "decoded":
        return receive(result.text, owner);
      case "unreadable":
        return problem("photo", owner);
      case "failed":
        return problem(live ? "camera" : result.reason, owner);
      case "cancelled":
        return;
    }
  }
  camera.onclick = () => read();
  image.onclick = () => file.click();
  file.onchange = () => {
    const photo = file.files[0];
    if (photo && !sending) return read(photo);
  };

  find("[data-link-submit]").onclick = async () => {
    if (!request || step !== "review" || sending) return;
    const current = version;
    busy(true);
    try {
      const signed = await approve(request.text);
      if (!dialog.open || version !== current) return;
      const copy = !find("[data-sign-copy]").hidden;
      response = signed;
      refresh();
      show("response", request.fromQR);
      if (copy) await copyOutput();
    } catch {
      if (current === version) {
        show("approve");
        problem("invalid");
      }
    } finally {
      busy(false);
    }
  };
  dialog.onclose = () => {
    if (dialog.open) return;
    clearInput();
    numbers?.stop();
    cameraIssue = request = response = null;
    if (gone) return;
    const target = pending
      ? needed.querySelector("button")
      : root.dataset.entry === "ready"
        ? opener?.getClientRects().length
          ? opener
          : avatar
        : entry;
    target?.focus({ preventScroll: true });
  };
  return {
    waitingForOwner: (waiting) => {
      if (gone || root.dataset.entry !== "checking") return;
      const linking = entry.querySelector("[data-other-tab]");
      if (waiting && !linking.hidden) return;
      linking.hidden = true;
      entry.querySelector("[data-local-check]").hidden = waiting;
      entry.querySelector("[data-busy-tab]").hidden = !waiting;
    },
    otherTab: () => {
      if (gone || root.dataset.entry !== "checking") return;
      entry.querySelector("[data-local-check]").hidden = true;
      entry.querySelector("[data-busy-tab]").hidden = true;
      entry.querySelector("[data-other-tab]").hidden = false;
    },
    pair: (identity, finish) =>
      new Promise((resolve) => {
        if (gone) return;
        pending = { request: identity, finish, resolve };
        root.dataset.entry = "link";
        enter();
      }),
    missingKeys: () => {
      if (!gone) root.dataset.entry = "missing";
    },
    waiting,
    changed: numbers?.wake,
    disconnected: numbers?.disconnected,
    enrolled: () => {
      numbers?.enrolled();
      if (!gone && root.dataset.entry === "checking")
        root.dataset.entry = "ready";
    },
    admitted: () => {
      if (gone || pending) return;
      numbers?.enrolled();
      const opening = root.dataset.entry === "waiting";
      root.dataset.entry = "ready";
      warning.hidden = true;
      if (opening) {
        clearTimeout(helpTimer);
        root
          .querySelector(".ac-chat-details-trigger")
          ?.focus({ preventScroll: true });
      }
    },
    warn: () => {
      if (gone || pending || root.dataset.entry === "missing") return;
      if (root.dataset.entry === "ready") warning.hidden = false;
      else root.dataset.entry = "failed";
    },
    destroy: () => {
      gone = true;
      qr?.destroy();
      numbers?.destroy();
      clearTimeout(helpTimer);
      clearInput();
      dialog.close();
    },
  };
}
