import { encode } from "uqr";
import { scanCamera } from "./qr_camera";

export function draw(canvas, value) {
  const { size, data } = encode(value);
  canvas.width = canvas.height = (size + 8) * 6;
  const ctx = canvas.getContext("2d");
  ctx.fillStyle = "white";
  ctx.fillRect(0, 0, canvas.width, canvas.height);
  ctx.fillStyle = "black";
  data.forEach((row, y) => {
    row.forEach((bit, x) => {
      if (bit) ctx.fillRect((x + 4) * 6, (y + 4) * 6, 6, 6);
    });
  });
}

// Only the return screen can survive a reload. Rebuild the actual request from
// the enrolled local identity. Never save clipboard contents or grant access
// based on a UI flag.
function returnStep(key, value) {
  try {
    if (value === undefined) return sessionStorage.getItem(key) === "return";
    if (value) sessionStorage.setItem(key, "return");
    else sessionStorage.removeItem(key);
  } catch {
    // A private session can still use the in-memory flow.
  }
}

export function deviceLink(root, approve) {
  const dialog = root.querySelector("#device-link");
  if (!dialog) return;
  const find = (selector) => dialog.querySelector(selector);
  const warning = root.querySelector("#device-warning");
  const waiting = root.querySelector("#link-waiting");
  const needed = root.querySelector("#link-needed");
  const launch = root.querySelector("#link-device");
  const field = find("[data-link-code]");
  const file = find("input");
  const manual = find("[data-manual]");
  const back = find("[data-link-back]");
  const canvas = find("canvas");
  const progress = `link-step:${root.dataset.deviceId}`;
  let pending;
  let step;
  let worker;
  let stopCamera;
  let version = 0;
  let request;
  let response;
  let scanned = false;
  let sending = false;
  let gone = false;

  function select(data, value) {
    for (const node of dialog.querySelectorAll(`[data-${data}]`)) {
      node.hidden = !node
        .getAttribute(`data-${data}`)
        .split(" ")
        .includes(value);
    }
  }
  const feedback = (value) => select("feedback", value);
  const problem = (value) => select("problem", value);

  function clearInput() {
    version++;
    stopCamera?.();
    stopCamera = null;
    worker?.terminate();
    worker = null;
    field.value = "";
    file.value = "";
    canvas.width = 0;
    manual.hidden = true;
    feedback();
    problem();
  }

  function show(next, qr = false) {
    if (gone) return;
    clearInput();
    step = qr && next === "request" ? "qr" : next;
    dialog.dataset.stage = step;
    select("link-step", step);
    find("[data-link-output]").hidden = !qr;
    find("[data-save-qr]").hidden = !qr;
    find(".link-art").hidden = qr || step === "scan";
    if (!navigator.mediaDevices?.getUserMedia || !globalThis.createImageBitmap)
      find("[data-camera]").hidden = true;
    find("[data-have-approval]").hidden = step !== "qr";
    if (qr) {
      draw(canvas, output());
      find("[data-show-qr]").hidden = true;
      find("[data-link-copy]").hidden = true;
    }
    if (step === "review") {
      const canCopy = !scanned && Boolean(navigator.clipboard?.writeText);
      find("[data-sign-copy]").hidden = !canCopy;
      find("[data-sign]").hidden = canCopy;
    }
    back.hidden = !qr && !["help", "return", "review", "scan"].includes(step);
    if (pending && step !== "scan") returnStep(progress, step === "return");
    if (!dialog.open) dialog.showModal();
    find(".link-body").scrollTop = 0;
    find(".link-copy").focus({ preventScroll: true });
  }

  function output() {
    return pending ? pending.request : response;
  }

  function enter() {
    if (sending) return;
    root.querySelector("#chat-details").close();
    show(pending ? (returnStep(progress) ? "return" : "request") : "approve");
  }
  launch.onclick = enter;
  needed.querySelector("button").onclick = enter;
  find("[data-link-close]").onclick = () => dialog.close();
  find("[data-done]").onclick = () => dialog.close();
  find("[data-help]").onclick = () => show("help");
  find("[data-resume]").onclick = () => show("request");
  find("[data-save-qr]").onclick = () => {
    const link = document.createElement("a");
    link.download = pending ? "famichat-request.png" : "famichat-approval.png";
    link.href = canvas.toDataURL();
    link.click();
  };
  find("[data-have-approval]").onclick = () => show("return");
  find("[data-show-qr]").onclick = () => show(step, true);
  back.onclick = () => {
    if (step === "scan") show(pending ? "return" : "approve");
    else if (!find("[data-link-output]").hidden)
      show(pending ? "request" : "response");
    else show(step === "review" ? "approve" : "request");
  };

  function fallback(readOnly) {
    problem();
    manual.hidden = false;
    find(".link-art").hidden = true;
    field.readOnly = readOnly;
    field.value = readOnly ? output() : "";
    find("[data-use-code]").hidden = readOnly;
    find("[data-use-code]").disabled = true;
    feedback("manual");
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
        show("return");
        feedback("request");
      } else feedback("copied");
    } catch {
      if (current === version) fallback(true);
    }
  }
  find("[data-link-copy]").onclick = copyOutput;

  // Parsing only routes the UI. The core checks both identities and the
  // signature. A scan or a paste on the trusted browser never signs anything.
  async function receive(text, fromPhoto = false) {
    const value = text.trim();
    let data;
    try {
      data = JSON.parse(value);
    } catch {
      // A clipboard can contain arbitrary text.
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
        return problem("request");
      request = value;
      scanned = fromPhoto;
      show("review");
    } else if (step === "return" && pending && !sending) {
      if (!data?.signer || !data.signature) return problem("return");
      const pair = pending;
      busy(true);
      try {
        await pair.finish(value);
        pair.resolve();
        if (pending !== pair || gone) return;
        pending = null;
        returnStep(progress, false);
        waiting.hidden = false;
        needed.hidden = true;
        dialog.close();
      } catch {
        if (pending === pair && dialog.open) problem("invalid");
      } finally {
        busy(false);
      }
    }
  }

  function busy(state) {
    sending = state;
    for (const control of dialog.querySelectorAll(
      "button:not([data-link-close])",
    )) {
      control.disabled = state;
    }
    if (state) feedback("busy");
    else find('[data-feedback="busy"]').hidden = true;
  }

  find("[data-link-paste]").onclick = async () => {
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
    problem();
  };
  find("[data-use-code]").onclick = () => receive(field.value);
  dialog.onpaste = (event) => {
    if (!["return", "approve"].includes(step) || sending) return;
    const text = event.clipboardData?.getData("text/plain");
    if (text) {
      event.preventDefault();
      receive(text);
    }
  };
  find("[data-camera]").onclick = () => {
    const origin = step;
    show("scan");
    const current = version;
    stopCamera = scanCamera(find("video"), (value) => {
      if (current !== version || !dialog.open) return;
      show(origin);
      if (value) receive(value, true);
      else if (value === null) problem("camera");
    });
  };
  find("[data-read-qr]").onclick = () => file.click();
  file.onchange = () => {
    const photo = file.files[0];
    if (!photo || sending) return;
    clearInput();
    const current = version;
    feedback("reading");
    function finish(data) {
      if (current !== version || !dialog.open) return;
      worker?.terminate();
      worker = null;
      feedback();
      if (data) receive(data, true);
      else problem(data === "" ? "photo" : "image");
    }
    try {
      worker = new Worker("/js/qr_worker.js");
      worker.onmessage = ({ data }) => finish(data);
      worker.onerror = () => finish(null);
      worker.postMessage(photo);
    } catch {
      finish(null);
    }
  };

  find("[data-link-submit]").onclick = async () => {
    if (!request || step !== "review" || sending) return;
    const current = version;
    busy(true);
    try {
      const signed = await approve(request);
      if (!dialog.open || version !== current) return;
      const copy = !find("[data-sign-copy]").hidden;
      response = signed;
      show("response", scanned);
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
    request = response = null;
    if (gone) return;
    if (needed.hidden)
      root
        .querySelector(".ac-chat-details-trigger")
        ?.focus({ preventScroll: true });
    else needed.querySelector("button").focus({ preventScroll: true });
  };
  return {
    pair: (identity, finish) =>
      new Promise((resolve) => {
        if (gone) return;
        pending = { request: identity, finish, resolve };
        needed.hidden = false;
        enter();
      }),
    admitted: () => {
      waiting.hidden = true;
      warning.hidden = true;
    },
    warn: () => {
      warning.hidden = false;
    },
    destroy: () => {
      gone = true;
      clearInput();
      dialog.close();
    },
  };
}
