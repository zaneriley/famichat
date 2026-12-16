#!/usr/bin/env python3
"""Runs the claim ledger (ledger.toml in this directory).

A claim is a sentence about the app with a check (a command) that proves
it. A check that cannot fail proves nothing, so each claim also has one or
more controls. A control is a planted fault: a change to the app's code
that makes the claim false. For each claim this script:

  1. runs the check on the code as it is: the check must pass;
  2. for each control, plants the fault, runs the check again, and puts
     the code back: the check must fail, and its output must have the
     words in `expect` (so a fault that only breaks the build, or fails
     another test, does not count).

A control that the check does not see ("NOT SEEN") fails the run. So does
a control that no longer applies to the code (its `find` text must be in
the file exactly once): a control cannot go stale without a red run.

Usage: run.py [--needs js,rust] [--id ID] [--list] [--summary FILE] [--ledger FILE]
  --needs    only the claims whose `needs` is in this list (each CI job
             has the tools for some of them)
  --id       only this claim
  --list     print the ids and stop
  --summary  also write the table (Markdown) to FILE
  --ledger   another ledger file (default: ledger.toml here)
Exit 1 when a check or a control fails, 2 when the ledger is not valid.
"""
import argparse
import subprocess
import sys
import time
import tomllib
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent.parent
NEEDS = {"js", "rust", "elixir", "browser", "media"}
CLAIM_KEYS = {"id", "says", "why", "needs", "check", "timeout", "control"}
CONTROL_KEYS = {"name", "file", "find", "replace", "expect"}


def load(path):
    """The claims of the ledger; exits with 2 when one is not valid."""
    claims = tomllib.loads(path.read_text())["claim"]
    problems = []
    seen = set()
    for claim in claims:
        name = claim.get("id", "(no id)")
        if name in seen:
            problems.append(f"{name}: id used twice")
        seen.add(name)
        for key in ("id", "says", "why", "needs", "check"):
            if not claim.get(key):
                problems.append(f"{name}: no `{key}`")
        if claim.get("needs") not in NEEDS:
            problems.append(f"{name}: `needs` is not one of {sorted(NEEDS)}")
        problems += [f"{name}: unknown key `{k}`" for k in set(claim) - CLAIM_KEYS]
        controls = claim.get("control", [])
        if not controls:
            problems.append(f"{name}: no control (a check that cannot fail proves nothing)")
        for control in controls:
            label = f"{name} / {control.get('name', '(no name)')}"
            for key in ("name", "file", "find", "replace", "expect"):
                if key not in control or (key != "replace" and not control[key]):
                    problems.append(f"{label}: no `{key}`")
            problems += [f"{label}: unknown key `{k}`" for k in set(control) - CONTROL_KEYS]
    if problems:
        print("\n".join(problems), file=sys.stderr)
        sys.exit(2)
    return claims


def run(command, timeout):
    """(passed, output, seconds) of a check command, run from the repo root."""
    start = time.monotonic()
    try:
        done = subprocess.run(
            ["bash", "-c", f"set -o pipefail; {command}"],
            cwd=ROOT, capture_output=True, text=True, errors="replace", timeout=timeout,
        )
        passed, output = done.returncode == 0, done.stdout + done.stderr
    except subprocess.TimeoutExpired as error:
        out = error.stdout or b""
        passed, output = False, (out.decode(errors="replace") if isinstance(out, bytes) else out) + "\nTIMEOUT"
    return passed, output, time.monotonic() - start


def with_fault(control, check, timeout):
    """Plants the fault, runs the check, puts the file back. Gives (result, seconds)."""
    path = ROOT / control["file"]
    before = path.read_bytes()
    text = before.decode()
    if text.count(control["find"]) != 1:
        return f"STALE: `find` is in {control['file']} {text.count(control['find'])} times, not once", 0.0
    try:
        path.write_text(text.replace(control["find"], control["replace"]))
        passed, output, seconds = run(check, timeout)
    finally:
        path.write_bytes(before)
    if passed:
        return "NOT SEEN: the check passed with the fault", seconds
    if "TIMEOUT" in output.splitlines()[-1:]:
        return "TIMEOUT with the fault", seconds
    if control["expect"] not in output:
        return f"WRONG FAILURE: the output does not have `{control['expect']}`", seconds
    return "seen", seconds


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--needs", default="")
    parser.add_argument("--id")
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--summary")
    parser.add_argument("--ledger", default=str(HERE / "ledger.toml"))
    args = parser.parse_args()
    claims = load(Path(args.ledger))
    needs = set(filter(None, args.needs.split(",")))
    if needs - NEEDS:
        sys.exit(f"unknown --needs: {sorted(needs - NEEDS)}")
    chosen = [c for c in claims if (not needs or c["needs"] in needs) and (not args.id or c["id"] == args.id)]
    if args.list:
        print("\n".join(f"{c['id']}\t{c['needs']}\t{len(c['control'])} controls" for c in chosen))
        return
    if not chosen:
        sys.exit("no claim chosen")
    rows = ["| Claim | Check on the code as it is | Planted fault | Result with the fault |", "|---|---|---|---|"]
    failed = 0
    for claim in chosen:
        timeout = claim.get("timeout", 600)
        passed, output, seconds = run(claim["check"], timeout)
        clean = f"{'pass' if passed else 'FAIL'} ({seconds:.0f} s)"
        print(f"{claim['id']}: {clean}", flush=True)
        if not passed:
            failed += 1
            print("\n".join(output.splitlines()[-40:]))
            rows.append(f"| {claim['id']}: {claim['says']} | {clean} | not run | not run |")
            continue
        for control in claim["control"]:
            result, seconds = with_fault(control, claim["check"], timeout)
            failed += result != "seen"
            print(f"  control `{control['name']}`: {result} ({seconds:.0f} s)", flush=True)
            rows.append(f"| {claim['id']}: {claim['says']} | {clean} | {control['name']} | {result} ({seconds:.0f} s) |")
    table = "\n".join(rows)
    print("\n" + table)
    if args.summary:
        with open(args.summary, "a") as out:
            out.write(table + "\n")
    print(f"\n{len(chosen)} claims, {failed} problems")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
