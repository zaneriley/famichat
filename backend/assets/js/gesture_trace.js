// Temporary (FAM-118): an on-screen log of photo stack gestures, to read
// what a physical iPhone does. Turn on with ?trace=gesture. Remove before
// merge. It records event types, coordinates and stack decisions only.
const types = [
  "pointerdown",
  "pointermove",
  "pointerup",
  "pointercancel",
  "gotpointercapture",
  "lostpointercapture",
  "touchstart",
  "touchmove",
  "touchend",
  "touchcancel",
  "click",
];

export function wantsGestureTrace(win = window) {
  try {
    if (new URLSearchParams(win.location.search).get("trace") === "gesture")
      win.sessionStorage.setItem("trace", "gesture");
    return win.sessionStorage.getItem("trace") === "gesture";
  } catch {
    return false;
  }
}

export function startGestureTrace(win = window) {
  const doc = win.document;
  const lines = [];
  let t0 = 0;
  let last;
  const moves = { total: 0, prevented: 0 };
  const panel = doc.createElement("pre");
  const bar = doc.createElement("div");
  const copy = doc.createElement("button");
  const clear = doc.createElement("button");
  copy.textContent = "Copy log";
  clear.textContent = "Clear";
  copy.type = clear.type = "button";
  Object.assign(bar.style, {
    position: "fixed",
    insetBlockStart: "0",
    insetInlineEnd: "0",
    zIndex: "2147483647",
    display: "flex",
    gap: "8px",
    padding: "6px",
  });
  Object.assign(panel.style, {
    position: "fixed",
    insetBlockStart: "0",
    insetInlineStart: "0",
    zIndex: "2147483646",
    margin: "0",
    maxBlockSize: "45vh",
    inlineSize: "100vw",
    overflow: "hidden",
    pointerEvents: "none",
    font: "10px/1.25 ui-monospace, monospace",
    color: "#fff",
    background: "#000c",
    whiteSpace: "pre-wrap",
  });
  bar.append(copy, clear);
  doc.body.append(panel, bar);

  const render = () => {
    panel.textContent = lines.slice(-60).join("\n");
  };
  const add = (text, kind) => {
    if (last && kind && last.kind === kind) {
      last.count += 1;
      lines[lines.length - 1] = `${text} (x${last.count})`;
    } else {
      lines.push(text);
      last = kind ? { kind, count: 1 } : undefined;
    }
    render();
  };
  const at = (e) => {
    if (!t0) t0 = e.timeStamp;
    return `${String(Math.round(e.timeStamp - t0)).padStart(5)}`;
  };
  const name = (el) =>
    el?.classList?.[0] ?? el?.id ?? el?.nodeName?.toLowerCase() ?? "?";
  const inStack = (e) =>
    e.target === doc || e.target === win || !!e.target?.closest?.(".ac-stack");

  for (const type of types)
    win.addEventListener(
      type,
      (e) => {
        if (!inStack(e)) return;
        if (type === "pointerdown") {
          if (e.isPrimary) {
            t0 = e.timeStamp;
            last = undefined;
            const slide = doc.querySelector(".ac-slide");
            add(
              `--- ${navigator.userAgent.match(/OS [\d_]+|Version\/[\d.]+/g)?.join(" ") ?? ""} zoom ${win.visualViewport?.scale?.toFixed(2)} touch-action ${slide && getComputedStyle(slide).touchAction}`,
            );
          }
        }
        const p = e.touches?.[0] ?? e.changedTouches?.[0] ?? e;
        const xy =
          p.clientX === undefined
            ? ""
            : ` ${Math.round(p.clientX)},${Math.round(p.clientY)}`;
        if (type === "touchmove") {
          moves.total += 1;
          if (e.defaultPrevented) moves.prevented += 1;
        }
        if (type === "pointerdown" && e.isPrimary)
          Object.assign(moves, { total: 0, prevented: 0 });
        const moving = type === "pointermove" || type === "touchmove";
        const flags = [
          e.pointerType && e.pointerType !== "touch" ? e.pointerType : "",
          e.touches ? `n${e.touches.length}` : "",
          e.cancelable ? "" : "nc",
          e.defaultPrevented ? "PREVENTED" : "",
          moving
            ? `touchmoves prevented ${moves.prevented}/${moves.total}`
            : "",
        ]
          .filter(Boolean)
          .join(" ");
        add(
          `${at(e)} ${type} ${name(e.target)}${xy} ${flags}`,
          moving ? "move" : undefined,
        );
      },
      { passive: true },
    );
  win.addEventListener(
    "scroll",
    (e) => {
      if (!t0) return;
      const top = e.target.scrollTop ?? win.scrollY;
      add(`${at(e)} scroll ${name(e.target)} ${Math.round(top)}`, "scroll");
    },
    { capture: true, passive: true },
  );
  copy.onclick = () => win.navigator.clipboard?.writeText(lines.join("\n"));
  clear.onclick = () => {
    lines.length = 0;
    last = undefined;
    render();
  };
  // The stack reports its own decisions here.
  win.famichatTrace = (text) => {
    last = undefined;
    add(`${at({ timeStamp: performance.now() })} ** ${text}`);
  };
}
