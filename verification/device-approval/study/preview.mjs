// Write a self-contained, synthetic study to stdout. Never import an app
// client, persist an attempt, or make a request from this preview.
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const css = read("study.css").replace(/@([a-z-]+)@/g, (_, name) => {
  const folder = name === "orbit" ? "" : "../../../backend/assets/static/images/";
  return "data:image/svg+xml;base64," + Buffer.from(read(folder + name + ".svg")).toString("base64");
});
const js = read("flow.mjs") + "\n(" + walkthrough.toString() + ")();";
const hash = (value) => "'sha256-" + createHash("sha256").update(value).digest("base64") + "'";
process.stdout.write(`<!doctype html>
<html lang="en">
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<meta name="referrer" content="no-referrer">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; base-uri 'none'; form-action 'none'; img-src data:; style-src ${hash(css)}; script-src ${hash(js)}">
<title>FamiChat · Device linking study</title>
<style>${css}</style>
<body class="homelab">
<div id="app">
<header>
<span class="wordmark">FamiChat <span id="simulation">· Simulation</span></span>
<button id="prefs" aria-label="Scenarios" aria-haspopup="dialog"><span>Scenarios</span><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 7h4m5 0h9M3 17h9m5 0h4"/><circle cx="9.5" cy="7" r="2.5"/><circle cx="14.5" cy="17" r="2.5"/></svg></button>
</header>
<main>
<div class="devices" aria-hidden="true"><div class="lab"></div><div class="laptop"><i></i><b></b></div><div class="phone"><i></i></div></div>
<div id="identity"></div>
<h1 tabindex="-1" aria-describedby="simulation detail"><span></span></h1>
<div class="slip" hidden><div class="paper"><section><h2></h2><div class="code" role="img" dir="ltr"></div></section></div></div>
<p id="detail"></p>
<div id="actions"></div>
</main>
<footer><nav aria-label="Theme">
<button data-theme="meadow">Meadow</button><button data-theme="cutout">Cutout</button><button data-theme="homelab">Homelab</button>
</nav></footer>
</div>
<dialog id="options" aria-labelledby="settings">
<div class="bar"><h2 id="settings" tabindex="-1">Study options</h2><button id="close" aria-label="Close"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6l12 12M6 18L18 6"/></svg></button></div>
<p>Both apps are simulated here. This page can’t link a device, send messages or save your answers.</p>
<label>Appearance<select id="light"><option value="auto">Device setting</option><option value="light">Light</option><option value="dark">Dark</option></select></label>
<label>Scenario<select id="scenario"></select></label>
<button id="start">Start scenario</button>
<div id="interruption"><strong>Interrupt this request</strong>
<button id="expire">Expire request</button>
<button id="changed">Change device identity</button>
</div>
</dialog>
<script type="module">${js}</script></body></html>`);

// This function runs in the generated module alongside the state model.
function walkthrough() {
  const $ = (id) => document.getElementById(id);
  const find = (s) => document.querySelector(s);
  const themeButtons = [...document.querySelectorAll("[data-theme]")];
  const media = matchMedia("(prefers-color-scheme: dark)");
  const dialog = $("options"),
    code = find(".code"),
    heading = find("h1");
  let state,
    theme = "homelab",
    pair,
    deadline,
    covered = false,
    timer;
  for (const [id, [name]] of Object.entries(cases)) $("scenario").add(new Option(name, id));
  function appearance() {
    const dark = $("light").value === "dark" || ($("light").value === "auto" && media.matches);
    document.body.className = theme + (dark ? " dark" : "");
    for (const b of themeButtons) b.setAttribute("aria-pressed", String(b.dataset.theme === theme));
  }
  // Fixtures only. The page is the experimenter and can see both values.
  function start(scenario) {
    const random = (n) => Math.floor(Math.random() * n);
    const a = Array.from({ length: 6 }, () => random(10)),
      b = a.slice();
    const i = random(6),
      j = (i + 1 + random(5)) % 6;
    if (scenario === "mismatch") b[i] = (a[i] + 1 + random(9)) % 10;
    if (scenario === "swapped") {
      if (a[i] === a[j]) a[j] = b[j] = (a[i] + 1) % 10;
      [b[i], b[j]] = [b[j], b[i]];
    }
    pair = { new: a.join(""), trusted: b.join("") };
    state = begin(scenario);
    deadline = Date.now() + 120000;
    covered = false;
    render();
  }
  function clearNumber() {
    find(".slip").hidden = true;
    code.replaceChildren();
    code.removeAttribute("aria-label");
  }
  function displayNumber(side) {
    const value = pair[side];
    find(".slip").hidden = false;
    code.setAttribute("aria-label", value.split("").join(" "));
    for (const group of [value.slice(0, 3), value.slice(3)]) {
      const span = document.createElement("span");
      span.setAttribute("aria-hidden", "true");
      for (const digit of group) {
        const cell = document.createElement("i");
        cell.textContent = digit;
        span.append(cell);
      }
      code.append(span);
    }
  }
  function dispatch(source, event) {
    if (source !== state || covered) return;
    if (pending.has(state.phase) && Date.now() >= deadline) event = "expire";
    if (event === "Restart study") return start(state.scenario);
    const next = advance(state, source, event);
    if (next === state) return;
    state = next;
    render();
  }
  let lastTap;
  function button(label, kind, act, fit) {
    const b = document.createElement("button");
    b.className = kind;
    const text = document.createElement("span");
    text.textContent = label;
    b.append(text);
    if (fit) {
      // Reserve the larger label's space across role changes without exposing a second action.
      const measure = document.createElement("span");
      measure.setAttribute("aria-hidden", "true");
      measure.className = "measure";
      measure.textContent = fit;
      b.append(measure);
    }
    b.onclick = (event) => {
      // A second tap must not authorize a different action after a relayout or scroll.
      // Keyboard and assistive clicks without a pointer have detail zero.
      if (event.detail) {
        const previous = lastTap;
        lastTap = { time: event.timeStamp, x: event.clientX, y: event.clientY };
        if (
          kind.includes("consent") &&
          previous &&
          lastTap.time - previous.time < 600 &&
          Math.hypot(lastTap.x - previous.x, lastTap.y - previous.y) < 32
        )
          return;
      }
      act();
    };
    $("actions").append(b);
  }
  function render() {
    clearTimeout(timer);
    clearNumber();
    $("actions").replaceChildren();
    if (!pending.has(state.phase)) pair = null;
    const source = state;
    const { phase } = state,
      view = screens[phase];
    const showNumber = !covered && view.number;
    find("main").classList.toggle("comparing", showNumber);
    const role = view.side === "new" ? "New app" : "Trusted app";
    $("identity").hidden = showNumber;
    $("identity").textContent = role;
    find("h1 span").textContent = covered ? "Study paused" : view.title;
    $("detail").hidden = showNumber;
    $("detail").textContent = covered ? "Continue when you’re ready." : view.detail;
    $("interruption").hidden = covered || !pending.has(phase);
    if (covered) {
      button("Resume", "primary", () => {
        if (source !== state || document.hidden) return;
        covered = false;
        if (pending.has(phase) && Date.now() >= deadline) dispatch(source, "expire");
        else render();
      });
    } else {
      if (showNumber) {
        find("section h2").textContent = role;
        displayNumber(view.side);
      }
      if (showNumber) {
        // A fixed switch row, decision row and exit row. The new app reserves
        // space for the decision row, but never mounts any decision buttons.
        const [show, cancel] = Object.keys(screens.number.actions);
        const [check, different, approve, unsure] = Object.keys(screens.compare.actions);
        const here = phase === "number";
        const first = here ? show : check,
          last = here ? cancel : unsure;
        button(
          first,
          here ? "primary" : "secondary",
          () => dispatch(source, first),
          here ? check : show,
        );
        for (const label of [different, approve]) {
          if (here) {
            const blank = document.createElement("span");
            blank.className = "measure half";
            blank.setAttribute("aria-hidden", "true");
            blank.textContent = label;
            $("actions").append(blank);
          } else {
            button(label, label === approve ? "primary half consent" : "primary half", () =>
              dispatch(source, label),
            );
          }
        }
        button(last, "quiet", () => dispatch(source, last), here ? unsure : cancel);
      } else {
        Object.keys(view.actions).forEach((label, index) => {
          button(label, index === 0 ? "primary" : "quiet", () => dispatch(source, label));
        });
      }
      if (timed(phase)) timer = setTimeout(() => dispatch(source, "complete"), 1150);
      if (pending.has(phase))
        timer = setTimeout(() => dispatch(source, "expire"), Math.max(0, deadline - Date.now()));
    }
    if (!dialog.open && !document.hidden) {
      heading.focus({ preventScroll: true });
      if (window.scrollY > 0) heading.scrollIntoView({ block: "nearest" });
    }
  }
  function suspend() {
    if (covered) return;
    // Discard the previous visit even if the phase did not change.
    state = { ...advance(state, state, "interrupt") };
    covered = true;
    render();
  }
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) suspend();
  });
  window.addEventListener("pagehide", suspend);
  for (const b of themeButtons)
    b.onclick = () => {
      theme = b.dataset.theme;
      appearance();
    };
  $("light").onchange = appearance;
  media.addEventListener("change", appearance);
  $("prefs").onclick = () => {
    $("scenario").value = state.scenario;
    dialog.showModal();
    $("settings").focus({ preventScroll: true });
  };
  $("close").onclick = () => dialog.close();
  $("start").onclick = () => {
    dialog.close();
    start($("scenario").value);
  };
  for (const event of ["expire", "changed"])
    $(event).onclick = () => {
      dialog.close();
      dispatch(state, event);
    };
  appearance();
  start("normal");
}
