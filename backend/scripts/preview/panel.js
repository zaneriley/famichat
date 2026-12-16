// The publisher encloses this in a function with the build record baked
// into app.js. Never replace the local ID with a network response.
const byId = (name) => document.getElementById("preview-" + name);
const bar = byId("bar");
const panel = byId("details");
const valid = (id) => typeof id === "string" && /^[A-Z2-7]{8}$/.test(id);
const set = (name, text) => {
  byId(name).textContent = text;
};
const readRequest = () => {
  const id = new URLSearchParams(location.hash.slice(1)).get("build");
  return valid(id) ? id : null;
};
let offered;
let pending;
let requested = readRequest();
const copyLabel = byId("copy").textContent;
set("running", build.id);
set("client", build.id);
set("label", build.label);
set("js", build.js);
set("server", bar.dataset.phoenix);
set("core", build.core);

function busy() {
  return Boolean(
    document.getElementById("message-input")?.value ||
      document.querySelector(
        '[data-listening]:not([hidden]), [data-file-list] [data-file-remove], [data-send-state="pending"], #device-link[open]',
      ) ||
      Array.from(
        document.querySelectorAll('input:not([type]), input[type="text"]'),
      ).some((field) => field.value && !field.readOnly),
  );
}

function comparison(cssId) {
  if (
    bar.dataset.page !== build.id ||
    cssId !== build.id ||
    bar.dataset.phoenix !== build.server
  )
    return "mixed";
  if (!offered) return "unknown";
  if (offered.phoenix !== offered.server) return "mixed";
  const same = offered.id === build.id;
  if (
    same &&
    ["server", "js", "css", "core"].some((key) => offered[key] !== build[key])
  )
    return "mixed";
  if (requested && requested !== offered.id)
    return requested === build.id ? "replaced" : "other";
  return same ? "current" : "update";
}

function render() {
  const cssId = getComputedStyle(document.documentElement)
    .getPropertyValue("--preview-id")
    .trim();
  const state = comparison(cssId);
  const status = bar.dataset[state];
  set("css", cssId === build.id ? build.css : bar.dataset.mixed);
  set("status", status);
  set("requested", requested || "");
  byId("requested").hidden = byId("requested").previousElementSibling.hidden =
    !requested;
  set("available", offered?.id || "—");
  set("warning", state === "current" ? "" : status);
  bar.dataset.state = state;
  byId("reload").hidden =
    !offered ||
    offered.id === build.id ||
    (requested && requested !== offered.id) ||
    state === "mixed" ||
    busy();
}

function check() {
  if (pending) return pending;
  const controller = new AbortController();
  const timeout = setTimeout(() => controller.abort(), 5000);
  pending = fetch("/__preview/current", {
    cache: "no-store",
    redirect: "error",
    signal: controller.signal,
  })
    .then(async (response) => {
      const data = response.ok && (await response.json());
      offered =
        valid(data.id) &&
        [data.server, data.phoenix].every((id) => /^[a-f0-9]{12}$/.test(id))
          ? data
          : null;
    })
    .catch(() => {
      offered = null;
    })
    .finally(() => {
      clearTimeout(timeout);
      pending = null;
      render();
    });
  return pending;
}

byId("close").onclick = () => panel.close();
byId("open").onclick = () => {
  set("copy", copyLabel);
  render();
  panel.showModal();
  check();
};
byId("copy").onclick = async (event) => {
  const button = event.currentTarget;
  const lines = Array.from(
    panel.querySelectorAll("dd:not([hidden])"),
    (row) => row.previousElementSibling.textContent + " " + row.textContent,
  );
  try {
    await navigator.clipboard.writeText(
      [build.label, byId("status").textContent, ...lines].join("\n"),
    );
    set("copy", button.dataset.done);
  } catch {
    set("copy", button.dataset.failed);
  }
};
byId("check").onclick = check;
byId("reload").onclick = async () => {
  const expected = offered?.id;
  await check();
  if (expected === offered?.id && !byId("reload").hidden) location.reload();
};
window.addEventListener("hashchange", () => {
  requested = readRequest();
  render();
  check();
});
window.addEventListener("pageshow", (event) => {
  if (event.persisted) check();
});
document.addEventListener("visibilitychange", () => {
  if (!document.hidden) check();
});

// The linking dialog is modal. Move the same button into its top layer.
const link = document.getElementById("device-link");
if (link) {
  const home = bar.parentElement;
  const place = () => {
    if (link.open) link.prepend(bar);
    else home.insertBefore(bar, panel);
  };
  new MutationObserver(place).observe(link, { attributeFilter: ["open"] });
  if (link.open) place();
}
check();
