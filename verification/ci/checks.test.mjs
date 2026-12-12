import assert from "node:assert/strict";
import test from "node:test";
import { evaluate, requiredJobs } from "./checks.mjs";

const head = "a".repeat(40);
const checks = requiredJobs([]).map(name => ({
  name, head_sha: head, app: { slug: "github-actions" },
  status: "completed", conclusion: "success",
}));
const run = (jobs, paths = []) => evaluate(head, jobs, paths);

test("only the intentional nightly skip is accepted", () => {
  const skip = { ...checks[0], name: "QA Deep (Nightly)", conclusion: "skipped" };
  assert.ok(run([...checks, skip]).ok);
  for (const conclusion of ["failure", "skipped", "cancelled", "timed_out", "neutral"])
    assert.equal(run([{ ...checks[0], conclusion }, ...checks.slice(1)]).ok, false);
  assert.equal(run([...checks, { ...skip, conclusion: "failure" }]).ok, false);
});

test("missing, pending, stale and wrong-provider results cannot pass", () => {
  assert.equal(run([]).ok, false);
  for (const job of checks) {
    assert.deepEqual(run(checks.filter(item => item !== job)).missing, [job.name]);
  }
  assert.equal(run([{ ...checks[0], app: null }, ...checks.slice(1)]).ok, false);
  assert.equal(run([{ ...checks[0], status: "queued" }, ...checks.slice(1)]).ok, false);
  assert.throws(() => run([{ ...checks[0], head_sha: "b".repeat(40) }]), /Stale/);
});

test("require Rust proofs and fuzzing on matching paths", () => {
  const rust = ["Client core tests and exhaustive search", "Kani proofs of the step rules"];
  const fuzz = "Fuzz decode and metadata removal";
  assert.deepEqual(run(checks, ["backend/infra/Cargo.lock"]).missing, rust);
  assert.deepEqual(run(checks, ["backend/infra/famichat_mls_core/src/content.rs"]).missing, [...rust, fuzz]);
  assert.deepEqual(run(checks, ["verification/media/fuzz.sh"]).missing, [fuzz]);
  assert.ok(run(checks, ["docs/NOW.md"]).ok);
});
