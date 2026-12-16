import { answerComparison, startComparison } from "./link_comparison";

// PubSub is a wake-up only. Read the same attempt on foreground or missed
// delivery. Keep keys, comparisons and local decisions in this page alone.
export function numberLink({
  root,
  dialog,
  show,
  onOffer,
  renderScan,
  send,
  me,
  approve,
  finish,
  refresh,
}) {
  const review = root.querySelector("#review-device");
  if (!review || !send || !crypto.subtle) return;
  const find = (selector) => dialog.querySelector(selector);
  const digits = find("[data-digits]");
  const confirm = find("[data-number-match]");
  const showQR = find("[data-show-qr]");
  let receipt;
  let trusted = false;
  let active;
  let offer;
  let seeking = false;
  let timer;
  let interval;
  let destroyed = false;
  let fetching = false;
  let dirty = false;

  async function call(op, id, body = "-") {
    let timeout;
    try {
      return await Promise.race([
        send(id ? { op, id, body } : { op }),
        new Promise((_, reject) => {
          timeout = setTimeout(() => reject(new Error("Disconnected")), 8000);
        }),
      ]);
    } finally {
      clearTimeout(timeout);
    }
  }
  function current(link) {
    return (
      active === link && dialog.open && !destroyed && Date.now() < link.until
    );
  }
  async function exchange(link, op, body) {
    if (!current(link)) throw new Error("Closed");
    const reply = await call(op, link.id, body);
    if (!current(link) || reply?.status !== "ok") throw new Error("Closed");
    return reply;
  }
  function display(value = "") {
    digits.textContent = value ? `${value.slice(0, 3)} ${value.slice(3)}` : "";
    if (value) digits.setAttribute("aria-label", value.split("").join(" "));
    else digits.removeAttribute("aria-label");
  }
  function stop(cancel = true) {
    const prior = active;
    clearTimeout(timer);
    clearInterval(interval);
    active = null;
    showQR.disabled = false;
    if (prior?.code) renderScan();
    receipt = null;
    seeking = false;
    display();
    if (prior?.id && (prior.joining || prior.initial) && cancel && !prior.sent)
      call("cancel", prior.id).catch(() => {});
  }
  function fail(link, stage = "stopped") {
    if (active !== link || destroyed || !dialog.open) return;
    stop();
    show(stage);
    if (!link.joining) wake();
  }
  function create(joining, camera = false) {
    stop();
    active = { joining, camera, until: Date.now() + 180000 };
    interval = setInterval(wake, 2500);
    review.hidden = true;
    offer = null;
    confirm.disabled = false;
    show(joining ? "starting" : camera ? "scan-check" : "answering");
    const link = active;
    timer = setTimeout(() => fail(link), 180000);
    return link;
  }
  async function start(request) {
    const link = create(true);
    showQR.disabled = true;
    try {
      const initial = await startComparison(JSON.parse(request));
      link.id = initial.id;
      if (!current(link)) return;
      const reply = await call("start", link.id, initial.commitment);
      if (!current(link)) return;
      if (reply.status === "occupied") return fail(link, "occupied");
      if (reply.status === "limited") {
        fail(link, "limited");
        const retry = find("[data-number-retry]");
        retry.hidden = true;
        timer = setTimeout(
          () => {
            retry.hidden = false;
          },
          Math.min(180000, reply.retry_ms),
        );
        return;
      }
      if (reply.status !== "ok") return fail(link);
      link.initial = initial;
      showQR.disabled = false;
      wake();
    } catch {
      fail(link);
    }
  }
  async function camera() {
    const link = active;
    if (
      !link?.joining ||
      !link.initial ||
      link.session ||
      link.switching ||
      link.camera
    )
      return;
    link.switching = true;
    showQR.disabled = true;
    try {
      await exchange(link, "camera");
      link.code = link.initial.forCamera();
      link.camera = true;
      link.switching = false;
      show("live-qr");
      if (!document.hidden) renderScan(link.code);
      wake();
    } catch {
      fail(link);
    }
  }
  async function answer(selected, scan) {
    if (!selected || active || !trusted || !seeking || !dialog.open) return;
    const link = create(false, selected.camera);
    try {
      if (document.hidden) throw new Error("Paused");
      const initial = await answerComparison(await me(), selected, scan);
      link.id = selected.id;
      if (!current(link)) return;
      const result = await call(
        link.camera ? "scanned" : "answer",
        link.id,
        initial.answer,
      );
      // A losing tab on the same device must never cancel the winner.
      if (result.status !== "ok") return fail(link);
      if (!current(link)) {
        call("cancel", link.id).catch(() => {});
        return;
      }
      link.initial = initial;
      wake();
    } catch {
      fail(link);
    }
  }
  async function discover() {
    const result = await call("peek");
    if (active || destroyed || !trusted) return;
    const previous = offer;
    offer = result?.status === "pending" ? result : null;
    review.hidden = !offer;
    if (dialog.open) onOffer(offer, previous);
  }
  async function sync(link) {
    if (!link.initial || link.switching || link.completing || link.sent) return;
    const reply = await exchange(link, "read");
    if (link.switching) return;
    if (link.code && !document.hidden && !reply.answer) renderScan(link.code);
    const payload = link.joining ? reply.answer : reply.reveal;
    if (!link.session && payload) {
      const session = link.joining
        ? await link.initial.answer(payload)
        : await link.initial.reveal(payload);
      if (link.joining) await exchange(link, "reveal", session.reveal);
      if (!current(link)) return;
      link.session = session;
      link.payload = payload;
      if (link.camera) {
        link.code = null;
        show(link.joining ? "scan-wait" : "scan-review");
        if (!link.joining) {
          // Do not let a double tap on the scanner approve the new device.
          confirm.disabled = true;
          setTimeout(() => {
            if (current(link) && !link.confirmed) confirm.disabled = false;
          }, 450);
        }
      } else show(link.joining ? "compare-new" : "compare-trusted");
    }
    if (!link.session) return;
    if (link.payload !== payload) throw new Error("Changed peer");
    if (!link.camera && !document.hidden && !digits.textContent)
      display(link.session.digits);
    if (
      link.joining &&
      (link.camera || link.confirmed) &&
      reply.grant &&
      !document.hidden
    ) {
      const signed = await link.session.open(reply.grant);
      if (!current(link) || document.hidden) return;
      link.completing = true;
      clearTimeout(timer);
      await finish(signed);
      call("complete", link.id).catch(() => {});
      if (active === link) stop(false);
    }
  }
  async function wake() {
    if (destroyed || document.hidden) return;
    if (fetching) {
      dirty = true;
      return;
    }
    const link = active;
    fetching = true;
    try {
      if (link) await sync(link);
      else if (trusted || seeking) await discover();
    } catch {
      if (link) fail(link);
      else if (seeking && dialog.open) {
        stop();
        show("stopped");
      }
    } finally {
      fetching = false;
      if (dirty) {
        dirty = false;
        wake();
      }
    }
  }
  confirm.onclick = async () => {
    const link = active;
    if (
      !link?.session ||
      link.confirmed ||
      !current(link) ||
      document.hidden ||
      confirm.disabled ||
      (link.camera ? link.joining : !digits.textContent)
    )
      return;
    link.confirmed = true;
    confirm.disabled = true;
    if (link.joining) {
      show("confirmed");
      wake();
      return;
    }
    try {
      const latest = await exchange(link, "read");
      if (latest.reveal !== link.payload || !current(link) || document.hidden)
        throw new Error("Paused");
      const grant = await link.session.seal(approve);
      if (document.hidden) throw new Error("Paused");
      await exchange(link, "grant", grant);
      link.sent = true;
      const code = link.session.digits;
      stop(false);
      show("approved");
      if (!code) {
        digits.hidden = true;
        return refresh();
      }
      receipt = { code, until: link.until };
      if (!document.hidden) display(code);
      timer = setTimeout(
        () => {
          receipt = null;
          display();
        },
        Math.max(0, link.until - Date.now()),
      );
      refresh();
    } catch {
      fail(link);
    }
  };
  find("[data-number-no]").onclick = () => {
    if (active) fail(active);
  };
  find("[data-number-found]").onclick = () => answer(offer);
  find("[data-number-decline]").onclick = () => {
    if (!offer || !seeking) return;
    const id = offer.id;
    offer = null;
    review.hidden = true;
    stop();
    dialog.close();
    call("decline", id)
      .finally(wake)
      .catch(() => {});
  };

  function visibility() {
    display();
    if (active?.code) renderScan();
    if (!document.hidden) {
      if (receipt && Date.now() < receipt.until) display(receipt.code);
      if (active && !current(active)) fail(active);
      else wake();
    }
  }
  document.addEventListener("visibilitychange", visibility);
  window.addEventListener("pageshow", visibility);
  return {
    start,
    camera,
    scanner() {
      const selected = offer;
      return (text) => {
        if (
          !selected?.camera ||
          selected.id !== offer?.id ||
          !offer.camera ||
          selected.commitment !== offer.commitment
        ) {
          stop();
          show("stopped");
          return;
        }
        return answer(selected, text);
      };
    },
    stop,
    wake,
    disconnected() {
      offer = null;
      review.hidden = true;
      if (dialog.open) onOffer(null, null);
    },
    enrolled() {
      if (!trusted) {
        trusted = true;
        wake();
      }
    },
    seek() {
      stop();
      trusted = true;
      seeking = true;
      interval = setInterval(wake, 2500);
      show(offer?.camera ? "camera-found" : offer ? "found" : "guide");
      wake();
    },
    destroy() {
      destroyed = true;
      stop();
      document.removeEventListener("visibilitychange", visibility);
      window.removeEventListener("pageshow", visibility);
    },
  };
}
