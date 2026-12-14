import { test } from "node:test";
import assert from "node:assert/strict";
import { advance, begin, cases, screens, pending, timed } from "./flow.mjs";

const events = [
  ...new Set(Object.values(screens).flatMap((s) => Object.keys(s.actions))),
  "complete",
  "changed",
  "interrupt",
  "expire",
];
const step = (s, e) => advance(s, s, e);
const run = (scenario, ...sequence) => sequence.reduce(step, begin(scenario));
const open = ["Show trusted app", "Review request", "I started this"];
const approve = "Match and approve";
const finish = [approve, "complete", "Show new app", "complete", "complete", "complete"];

// Explore every reachable screen in every fixture, including repeat visits,
// invalid events and delivery callbacks for the preceding visit.
test("all study transitions preserve consent and the separation of roles", () => {
  const reached = new Set();
  for (const scenario of Object.keys(cases)) {
    const seen = new Set(),
      queue = [begin(scenario)];
    while (queue.length) {
      const s = queue.shift(),
        key = JSON.stringify(s);
      if (seen.has(key)) continue;
      seen.add(key);
      reached.add(s.phase);
      const view = screens[s.phase];
      assert.ok(view, s.phase);
      assert.equal(view.number, ["number", "compare"].includes(s.phase));
      assert.equal(Object.hasOwn(view.actions, approve), s.phase === "compare");
      assert.equal(timed(s.phase), !Object.keys(view.actions).length);
      if (s.phase === "compare") {
        assert.equal(view.side, "trusted");
        assert(s.reviewed);
      }
      if (pending.has(s.phase)) {
        for (const e of ["expire", "changed"]) {
          const closed = step(s, e);
          assert(!screens[closed.phase].number);
          assert.equal(step(closed, approve), closed);
        }
      }
      for (const e of events) {
        const next = step(s, e);
        if (next === s) continue;
        assert.equal(next.scenario, scenario);
        if (!["expire", "changed", "interrupt", "complete"].includes(e))
          assert(Object.hasOwn(view.actions, e));
        if (next.phase === "signing") {
          assert.equal(s.phase, "compare");
          assert.equal(e, approve);
        }
        if (next.phase === "ready") {
          assert(["joining", "admitting"].includes(s.phase));
          assert(
            [
              "normal",
              "delayed",
              "collision",
              "offline",
              "lost",
              "admission",
              "rejected",
              "delivery",
            ].includes(scenario),
          );
        }
        if (!pending.has(s.phase) && pending.has(next.phase) && e !== "Restart study") {
          assert.equal(next.phase, "silence");
          assert(["different", "declined"].includes(s.phase));
        }
        for (const delayed of events) assert.equal(advance(next, s, delayed), next);
        queue.push(next);
      }
    }
  }
  assert.deepEqual([...reached].sort(), Object.keys(screens).sort());
});
test("two switches normally, four when review is required first", () => {
  assert.equal(run("normal", ...open, ...finish).phase, "ready");
  assert.equal(run("delayed", ...open).phase, "prepared");
  assert.equal(run("delayed", ...open, "Show new app", "Show trusted app", ...finish).phase, "ready");
});
test("deferral, changed trust and competing requests cannot approve", () => {
  assert.equal(
    run("offline", "Show trusted app", "Later", "Resume review", "I started this", approve).phase,
    "offline",
  );
  assert.equal(run("collision", ...open, approve).phase, "competing");
  assert.equal(run("normal", ...open, "changed", approve).phase, "blocked");
  assert.equal(run("normal", ...open, "I’m not sure", approve).phase, "unsure");
  assert.equal(run("normal", ...open, "Check again", approve).phase, "number");
  assert.equal(run("normal", ...open, "expire", approve).phase, "stale");
  assert.equal(run("normal", ...open, "Check again", "Cancel request", approve).phase, "cancelled");
});
test("a mistake is a study failure and a lost refusal is silence", () => {
  for (const scenario of ["mismatch", "swapped"])
    assert.equal(run(scenario, ...open, approve).phase, "missed");
  assert.equal(run("surprise", "Review request", "I started this").phase, "mistaken");
  for (const path of [
    [...open, "Different"],
    ["Show trusted app", "Not me"],
  ])
    assert.equal(run("rejected", ...path, "Show new app").phase, "silence");
});
test("approval, enrollment and chat readiness are separate", () => {
  for (const [scenario, outcome] of Object.entries({
    unsigned: "unverified",
    contact: "hold",
    conflict: "conflict",
    removed: "removed",
    admission: "helper",
  }))
    assert.equal(run(scenario, ...open, ...finish).phase, outcome);
  assert.equal(
    run("admission", ...open, ...finish, "Show trusted app", "Show new app", "complete").phase,
    "ready",
  );
  assert.equal(run("normal", ...open, approve, "interrupt", "Cancel request").phase, "uncertain");
  assert.equal(
    run("unknown", ...open, approve, "complete", "Check status", "complete").phase,
    "unresolved",
  );
  assert.equal(
    run(
      "lost",
      ...open,
      approve,
      "complete",
      "Check status",
      "complete",
      "Show new app",
      "complete",
      "complete",
      "complete",
    ).phase,
    "ready",
  );
});

test("retry a sample reply without repeating approval", () => {
  assert.equal(run("delivery", ...open, ...finish, "Try a sample reply", "complete").phase, "failed");
  assert.equal(
    run("delivery", ...open, ...finish, "Try a sample reply", "complete", "Retry reply", "complete")
      .phase,
    "delivered",
  );
});
