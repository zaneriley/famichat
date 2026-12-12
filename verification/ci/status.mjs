// Run from a checkout with gh authenticated. Local acceptance check for
// tracking work in Linear. This never posts, merges or modifies an issue.
import { execFileSync } from "node:child_process";
import { evaluate } from "./checks.mjs";

const run = (cmd, ...args) => execFileSync(cmd, args, { encoding: "utf8" }).trimEnd();
const git = (...args) => run("git", ...args);
const readPR = () => JSON.parse(run("gh", "pr", "view", "--json",
  "url,state,headRefOid,baseRefOid,baseRefName,changedFiles"));

function verify() {
  const head = git("rev-parse", "HEAD");
  const pr = readPR();
  if (pr.headRefOid !== head || pr.state !== "OPEN" || pr.baseRefName !== "main")
    throw new Error("Expected an open PR to main at local HEAD. Check the branch and push verified changes.");
  // gh pr view --json files truncates large changes. Compare the actual
  // commits locally and stop if the base or any changed file is unavailable.
  const paths = git("diff", "--name-only", "-z", pr.baseRefOid + "..." + head).split("\0").filter(Boolean);
  if (paths.length !== pr.changedFiles) throw new Error("Incomplete PR diff. Fetch the base and recheck.");
  const result = JSON.parse(run("gh", "api", "repos/{owner}/{repo}/commits/" + head + "/check-runs?per_page=100"));
  if (result.total_count !== result.check_runs.length) throw new Error("Incomplete GitHub checks");
  const report = evaluate(head, result.check_runs, paths);
  console.log(pr.url + "/checks", head);
  for (const key of ["failed", "missing", "pending", "passed"])
    if (report[key].length) console.log(key, report[key].join(", "));
  if (!report.ok) return false;
  const latest = readPR();
  if (latest.headRefOid !== head || latest.baseRefOid !== pr.baseRefOid ||
      latest.url !== pr.url || latest.state !== "OPEN" || head !== git("rev-parse", "HEAD"))
    throw new Error("PR or checkout changed during verification");
  return true;
}
try {
  if (!verify()) process.exitCode = 1;
} catch (error) {
  console.error(error.message);
  process.exitCode = 1;
}
