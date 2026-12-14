// Mirror the PR path filters in rust-verify.yml and fuzz.yml. Keep the
// downstream model join here even before GitHub has created its check run.
export function requiredJobs(paths) {
  const jobs = [
    "Build prod Docker image",
    "ExUnit + Rust tests",
    "Lint and boundary checks",
    "QA Fast (PR/Main)",
    "secret-scan",
    "Delivery, membership and media checks",
    "Attachment lifetime model",
    "Design model and outbox model check",
    "Browser history check (real app, faults)",
  ];
  if (paths.some(path => /^(backend\/infra\/|backend\/rust-toolchain\.toml$|\.github\/workflows\/rust-verify\.yml$)/.test(path))) {
    jobs.push("Client core tests and exhaustive search", "Kani proofs of the step rules");
  }
  if (paths.some(path => /^(backend\/infra\/famichat_mls_core\/(src\/(content\.rs$|content\/|metadata\.rs$)|fuzz\/)|verification\/media\/fuzz\.sh$|\.github\/workflows\/fuzz\.yml$)/.test(path))) {
    jobs.push("Fuzz decode and metadata removal");
  }
  return jobs;
}

export function verifyMerge(pr, head, onMain) {
  if (pr.state !== "MERGED" || pr.baseRefName !== "main" || pr.headRefOid !== head ||
      !/^[a-f0-9]{40}$/.test(pr.mergeCommit?.oid))
    throw new Error("Expected the checked revision to be merged into main");
  if (!onMain(pr.mergeCommit.oid)) throw new Error("Merge commit missing from origin/main");
}

export function evaluate(head, checks, paths) {
  if (!/^[a-f0-9]{40}$/.test(head)) throw new Error("Missing commit");
  const missing = new Set(requiredJobs(paths));
  const failed = [], pending = [], passed = [];
  for (const check of checks) {
    if (check.head_sha !== head) throw new Error("Stale check result");
    if (check.name === "QA Deep (Nightly)" && check.conclusion === "skipped") continue;
    if (check.app?.slug === "github-actions") missing.delete(check.name);
    if (check.status !== "completed") pending.push(check.name);
    else if (check.conclusion === "success") passed.push(check.name);
    else failed.push(check.name);
  }
  return { passed, failed, pending, missing: [...missing],
    ok: !failed.length && !pending.length && !missing.size };
}
