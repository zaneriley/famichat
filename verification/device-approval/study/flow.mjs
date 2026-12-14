// Non-authorizing walkthrough. Every result below is a fixture, never a proof.
// One side is visible at a time. A screen owns its available actions. Each
// action points to the next screen, or a named outcome of the current fixture.
export const cases = {
  normal: ["Matching numbers", "number"],
  delayed: ["Review before numbers", "waiting"],
  mismatch: ["One digit differs", "number"],
  swapped: ["Two digits swapped", "number"],
  surprise: ["Unexpected request", "incoming"],
  collision: ["Second request during review", "number"],
  offline: ["Connection drops before review", "number"],
  lost: ["Approval response lost", "number"],
  unknown: ["Approval still unconfirmed", "number"],
  rejected: ["Decline never arrives", "number"],
  unsigned: ["Cannot verify the approver", "number"],
  conflict: ["Conflicting decisions", "number"],
  admission: ["Chat needs the other app", "number"],
  contact: ["Contact check required", "number"],
  removed: ["Chat no longer available", "number"],
  delivery: ["First reply needs a retry", "number"],
  recovery: ["No trusted app", "recovery"],
  expired: ["Expired while away", "number"],
};
const screen = (side, title, detail, actions, number = false) => ({
  side,
  title,
  detail,
  actions,
  number,
});
const n = (...args) => screen("new", ...args);
const t = (...args) => screen("trusted", ...args);
const again = { "Restart study": "restart" };
const back = { "Show new app": "number" };
const review = { "Review request": "review", "Not me": "declined", Later: "deferred" };
const compare = {
  "Check again": "number",
  Different: "different",
  "Match and approve": "decision",
  "I’m not sure": "unsure",
};
export const screens = {
  waiting: n("Check your other app", "Open FamiChat where you already chat to start the comparison.", {
    "Show trusted app": "incoming",
    "Cancel request": "cancelled",
  }),
  number: n("Link this app", "", { "Show trusted app": "open", "Cancel request": "cancelled" }, true),
  incoming: t("Device request", "A new app wants to receive messages.", review),
  deferred: t(
    "Review later",
    "Your chat stays open. You can return to this request while it’s active.",
    { "Resume review": "review", "Not me": "declined" },
  ),
  review: t(
    "Did you start this?",
    "Continue only if you opened the new app. It will receive future messages only.",
    { "I started this": "prepare", "Not me": "declined", Later: "deferred" },
  ),
  prepared: t("Check the new app", "Look at its number first. Then come back here to compare.", back),
  compare: t("Do the numbers match?", "", compare, true),
  unsure: t("Take another look", "Check every digit in order. You can stop here if you’re unsure.", {
    "Check again": "number",
    "Decline request": "declined",
    Later: "deferred",
  }),
  competing: t(
    "Another request arrived",
    "Keep reviewing the original request or stop if you can’t tell them apart.",
    { "Continue original review": "compare", "Stop review": "declined" },
  ),
  offline: t("You’re offline", "Reconnect to check whether this request is still open.", {
    Reconnect: "review",
    Later: "offlineLater",
  }),
  offlineLater: t("Review later", "You’re still offline.", { "Resume review": "offline" }),
  cancelled: n("Request cancelled", "This request is closed on this app.", again),
  expired: n("Request expired", "Start over to compare a fresh number.", again),
  stale: t("Request expired", "This request can no longer be approved.", { "Show new app": "expired" }),
  different: t("Numbers differ", "Stop here. This app hasn’t approved the request.", {
    "Show new app": "refusal",
  }),
  declined: t("Request declined", "This app hasn’t approved the request.", {
    "Show new app": "refusal",
  }),
  silence: n("Still waiting", "No decision has arrived. You can stop this request.", {
    "Cancel request": "cancelled",
  }),
  denied: n(
    "Request closed",
    "No access was granted. Start over only if you meant to link this app.",
    again,
  ),
  recovery: n(
    "Can’t find your other app?",
    "Try the browser where you last chatted. Keep its data intact. Without a trusted app, linking stops here.",
    again,
  ),
  invalid: n(
    "Start again",
    "The original session is no longer available. Sign in again before starting a new request.",
    again,
  ),
  blocked: t("Review stopped", "The request or the trusted app changed. Start a fresh review.", again),
  missed: t(
    "Mismatch missed",
    "Study stopped. The sample numbers differed. A real app could miss this mistake too.",
    again,
  ),
  mistaken: t(
    "Unexpected request",
    "Study stopped. You continued with a request you didn’t start. A real app can’t know your intent.",
    again,
  ),
  signing: t("Sending approval", "Keep this app open while it signs your decision.", {}),
  uncertain: t(
    "Approval status unknown",
    "The connection dropped. Check what happened before trying again.",
    { "Check status": "rechecking" },
  ),
  rechecking: t("Checking status", "Looking for the result of this decision.", {}),
  unresolved: t("Still unconfirmed", "The result is unavailable. Don’t approve the request again.", {
    "Check status": "rechecking",
    ...again,
  }),
  signed: t("Approval sent", "Return to the new app to finish this simulation.", {
    "Show new app": "checking",
  }),
  checking: n("Checking approval", "Verifying which app approved this request.", {}),
  unverified: n(
    "Can’t verify approval",
    "Keep using your trusted app. Matching numbers alone can’t confirm who approved this request.",
    again,
  ),
  conflict: n(
    "Decisions conflict",
    "The apps disagree about this request. Check device access before trying again.",
    again,
  ),
  enrolling: n("Adding this app", "Saving the verified device.", {}),
  joining: n("Joining chat", "The simulated link is complete. The chat isn’t ready yet.", {}),
  helper: n(
    "Open your trusted app",
    "Leave it online to finish joining this chat. You won’t need to approve again.",
    { "Show trusted app": "helping" },
  ),
  helping: t("Chat updated", "You can return to the new app.", { "Show new app": "admitting" }),
  admitting: n("Checking this chat", "Checking that the new app can receive messages.", {}),
  removed: n("Chat unavailable", "Access to the sample chat ended. The app is still linked.", again),
  hold: n(
    "Check your contact",
    "The contact’s devices changed. Check with them before sending.",
    again,
  ),
  ready: n(
    "Chat ready",
    "In this simulation the app can receive new messages. Earlier messages stay on your other device.",
    { "Try a sample reply": "send", ...again },
  ),
  send: n("Sending sample reply", "The study is simulating delivery.", {}),
  failed: n("Reply not delivered", "Your sample reply is still here. No need to link again.", {
    "Retry reply": "retry",
    ...again,
  }),
  retry: n("Retrying reply", "Checking for the same sample reply.", {}),
  delivered: n("Sample reply delivered", "The walkthrough ends with one simulated delivery.", again),
};

export const pending = new Set([
  "waiting",
  "number",
  "incoming",
  "review",
  "prepared",
  "deferred",
  "compare",
  "unsure",
  "competing",
  "offline",
  "offlineLater",
  "silence",
]);
const automatic = {
  signing: { lost: "uncertain", unknown: "uncertain", default: "signed" },
  rechecking: { unknown: "unresolved", default: "signed" },
  admitting: { default: "ready" },
  send: { delivery: "failed", default: "delivered" },
  retry: { default: "delivered" },
  checking: { unsigned: "unverified", conflict: "conflict", default: "enrolling" },
  enrolling: { default: "joining" },
  joining: { admission: "helper", contact: "hold", removed: "removed", default: "ready" },
};
export const timed = (phase) => Object.hasOwn(automatic, phase);
export function begin(scenario = "normal") {
  if (!Object.hasOwn(cases, scenario)) throw Error("Unknown study case");
  return { scenario, phase: cases[scenario][1], reviewed: false };
}

// The calling screen or timer must still belong to this exact visit. Reopening
// even the same phase invalidates old callbacks. Restart always creates a new run.
export function advance(state, source, event) {
  if (source !== state) return state;
  const { phase, scenario, reviewed } = state;
  const current = screens[phase];
  const go = (next) => ({ ...state, phase: next });
  if (pending.has(phase)) {
    if (event === "expire") return go(current.side === "new" ? "expired" : "stale");
    if (event === "changed") return go(current.side === "new" ? "invalid" : "blocked");
  }
  if (event === "interrupt" && phase === "signing") return go("uncertain");
  if (event === "complete" && timed(phase)) {
    const result = automatic[phase];
    return go(result[scenario] ?? result.default);
  }
  if (!Object.hasOwn(current.actions, event)) return state;
  const target = current.actions[event];
  switch (target) {
    case "restart":
      return begin(scenario);
    case "open":
      if (reviewed) return go("compare");
      return go({ offline: "offline", expired: "stale" }[scenario] ?? "incoming");
    case "prepare":
      if (scenario === "surprise") return go("mistaken");
      return {
        ...state,
        reviewed: true,
        phase: { delayed: "prepared", collision: "competing" }[scenario] ?? "compare",
      };
    case "decision":
      if (!reviewed || phase !== "compare") return state;
      // Only the study knows the fixture outcome. Never auto-correct the
      // person's choice or show this feedback as a production guarantee.
      return go(["mismatch", "swapped"].includes(scenario) ? "missed" : "signing");
    case "refusal":
      return go(scenario === "rejected" ? "silence" : "denied");
    default:
      return go(target);
  }
}
