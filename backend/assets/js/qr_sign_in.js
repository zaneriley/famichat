import { deviceTrust } from "./device_trust";
import { loadCore, openStore } from "./encrypted_chat";
import { getCsrfToken } from "./hooks/webauthn_helpers";
import { ephemeral, establish } from "./link_comparison";
import { draw, scanCamera } from "./qr";

const prefix = "famichat-signin-v1";
const random = () => crypto.getRandomValues(new Uint8Array(32));
const encode = (bytes) => btoa(String.fromCharCode(...bytes));
const pause = () => new Promise((done) => setTimeout(done, 750));

export const QrSignInHook = {
  mounted() {
    this.qr = qrSignIn(this.el);
  },
  destroyed() {
    this.qr?.destroy();
  },
};

export function qrSignIn(root, trusted) {
  const dialog = root.querySelector("#qr-sign-in");
  if (!dialog) return;
  const role = trusted ? "trusted" : "new";
  const find = (selector) => dialog.querySelector(selector);
  const lens = find(".qr-lens");
  const video = find("video");
  const canvas = find("canvas");
  const name = find("[data-qr-name]");
  const title = name.textContent;
  const digits = find("[data-qr-digits]");
  const close = find("[data-qr-close]");
  let active;
  let returnToScan = false;

  function view(step) {
    dialog.dataset.stage = step;
    if (step !== "wait" && step !== "review") {
      digits.textContent = "";
      digits.removeAttribute("aria-label");
    }
    for (const item of dialog.querySelectorAll("[data-when]"))
      item.hidden = !item.dataset.when.split(" ").includes(step);
    canvas.hidden = step !== "show";
    if (!canvas.hidden) canvas.setAttribute("aria-busy", "true");
    if (canvas.hidden) canvas.width = 0;
    lens.hidden = step !== "scan" && !(returnToScan && step === "show");
    if (step !== "show") returnToScan = false;
    find("[data-qr-show]").hidden = ![
      "scan",
      "camera",
      "closed",
      "expired",
      "failed",
      "invalid",
    ].includes(step);
    close.disabled = step === "finish";
    if (step !== "confirm") name.textContent = title;
    if (
      dialog.open &&
      (!dialog.contains(document.activeElement) ||
        document.activeElement.hidden)
    )
      close.focus({ preventScroll: true });
  }

  function stop() {
    active?.abort();
    active = null;
  }
  function exit() {
    if (!dialog.open) return;
    stop();
    view("closed");
    dialog.close();
    trusted?.back();
  }
  function dismiss() {
    if (close.disabled) return;
    if (returnToScan) start(false);
    else exit();
  }
  dialog.oncancel = (event) => {
    event.preventDefault();
    dismiss();
  };
  close.onclick = dismiss;
  find("[data-qr-deny]").onclick = exit;
  find("[data-qr-done]").onclick = exit;
  for (const button of root.querySelectorAll("[data-qr-scan],[data-qr-show]"))
    button.onclick = () => start(button.hasAttribute("data-qr-show"));

  function start(showing) {
    returnToScan = showing && dialog.open && dialog.dataset.stage === "scan";
    stop();
    const controller = new AbortController();
    active = controller;
    if (!dialog.open) trusted?.start();
    view(showing ? "show" : "scan");
    if (!dialog.open) dialog.showModal();
    const fail = (reason) => {
      if (controller.signal.aborted) return;
      stop();
      view(reason);
    };
    const timer = setTimeout(() => fail("expired"), 120000);
    controller.signal.addEventListener("abort", () => clearTimeout(timer), {
      once: true,
    });
    run(controller.signal, showing, fail)
      .catch(() => fail("failed"))
      .finally(() => clearTimeout(timer));
  }
  window.addEventListener("pagehide", exit);
  return {
    destroy() {
      window.removeEventListener("pagehide", exit);
      exit();
    },
  };

  async function run(signal, showing, fail) {
    // The capability never leaves this tab except in CSRF-protected POSTs.
    // A photographed code alone can neither grant nor redeem a login.
    const cap = encode(random());
    let id, secret;
    let released = false;
    async function post(op, fields = {}) {
      const cancel = op === "cancel";
      if (!cancel) signal.throwIfAborted();
      const res = await fetch("/session/qr", {
        method: "POST",
        redirect: "error",
        cache: "no-store",
        headers: {
          "content-type": "application/json",
          "x-csrf-token": getCsrfToken(),
        },
        body: JSON.stringify({ body: { op, role, cap, id, ...fields } }),
        signal: cancel ? undefined : signal,
        keepalive: cancel,
      });
      if (!res.ok) throw new Error();
      const reply = await res.json();
      if (!cancel) signal.throwIfAborted();
      if (reply.status === "closed" && !cancel) {
        fail("closed");
        throw new Error();
      }
      return reply;
    }
    signal.addEventListener(
      "abort",
      () => {
        if (id && !released) post("cancel").catch(() => {});
      },
      { once: true },
    );

    if (showing) secret = random();
    else {
      const input = await scanCamera(video, signal);
      signal.throwIfAborted();
      if (input.kind !== "decoded") return fail("camera");
      const fields = input.text.split(":");
      if (
        fields.length !== 4 ||
        fields[0] !== prefix ||
        !["trusted", "new"].includes(fields[1]) ||
        !/^[a-f0-9]{32}$/.test(fields[2]) ||
        !/^[a-zA-Z0-9+/]{43}=$/.test(fields[3])
      )
        return fail("invalid");
      if (role === fields[1]) return fail("same");
      id = fields[2];
      secret = Uint8Array.from(atob(fields[3]), (c) => c.charCodeAt(0));
      view("pair");
    }

    const local = trusted && (await ephemeral(await trusted.me()));
    const proof = encode(
      new Uint8Array(await crypto.subtle.digest("SHA-256", secret)),
    );
    const reply = await post(showing ? "show" : "scan", {
      proof,
      key: local?.data[1],
    });
    if (showing) {
      id = reply.id;
      draw(canvas, [prefix, role, id, encode(secret)].join(":"));
      canvas.removeAttribute("aria-busy");
    }
    const direction = showing ? role : trusted ? "new" : "trusted";
    const context = ["signin-v1", direction, id].join("/");
    const showDigits = (code) => {
      digits.setAttribute("aria-label", code.split("").join(" "));
      digits.textContent = `${code.slice(0, 3)} ${code.slice(3)}`;
    };
    function gesture(selector) {
      return new Promise((resolve, reject) => {
        const cancel = () => reject(new Error());
        signal.addEventListener("abort", cancel, { once: true });
        find(selector).addEventListener(
          "click",
          () => {
            signal.removeEventListener("abort", cancel);
            resolve();
          },
          { once: true, signal },
        );
      });
    }
    async function waitFor(field) {
      for (;;) {
        const state = await post("read");
        if (state[field]) return state;
        if (state.status === "paired" && !canvas.hidden) view("pair");
        await pause();
      }
    }
    async function review() {
      const approve = gesture("[data-qr-approve]").then(() => true);
      // Stop showing the decision if the other screen cancels.
      while (!(await Promise.race([approve, pause()]))) {
        await post("read");
      }
    }
    if (trusted) {
      const { reveal, target } = await waitFor("reveal");
      const [peer, mac] = JSON.parse(reveal);
      if (peer[0].device_id !== target) throw new Error();
      const channel = await establish(context, local, peer, false, secret);
      if (!(await channel.verify(mac))) throw new Error();
      signal.throwIfAborted();
      showDigits(channel.digits);
      view("review");
      await review();
      view("pair");
      const value = await channel.seal(trusted.approve);
      await post("grant", { value });
      released = true;
      view("approved");
      trusted.refresh();
      return;
    }

    const { target, answer } = await waitFor("answer");
    const core = await loadCore();
    signal.throwIfAborted();
    const device = new core.Core(target, answer.peer[0].user_id);
    try {
      const me = JSON.parse(device.identity());
      const channel = await establish(
        context,
        await ephemeral(me),
        answer.peer,
        true,
        secret,
      );
      await post("reveal", { value: channel.reveal });
      showDigits(channel.digits);
      view("wait");
      const { grant, username } = await waitFor("grant");
      const signed = await channel.open(grant);
      signal.throwIfAborted();
      name.textContent = title.replace(
        "{name}",
        () => `\u2068${username}\u2069`,
      );
      view("confirm");
      await gesture("[data-qr-confirm]");
      view("finish");
      const store = await openStore();
      try {
        const trust = await deviceTrust(store, me);
        await trust.accept(device, signed, async (approval) => {
          const time = Math.floor(Date.now() / 1000);
          const ordinary = device.keyPackage(time, false);
          const last = device.keyPackage(time, true);
          await store.put(`famichat:core:${target}`, device.save());
          const result = await post("finish", {
            approval,
            package: ordinary,
            last,
          });
          if (result.status !== "signed_in") throw new Error();
          released = true;
          window.location.replace(dialog.dataset.home);
        });
      } finally {
        store.close();
      }
    } finally {
      device.free();
    }
  }
}
