#!/usr/bin/env bash
# Mutation run on the Rust metadata cleaners (JPEG, PNG, HEIF, GIF, MP3,
# WebP): cargo-mutants makes each small change it knows (a `<` to `<=`, a
# deleted match arm, a function that returns a fixed value) and runs the
# unit tests of `metadata`. A change that no test sees is "missed": that
# line of the cleaner is not checked by anything.
#
# mutants.json holds the number of missed changes for each file, as last
# measured. This script fails when a file has more (new code without a
# test that sees it), and also when it has fewer: then write the smaller
# number in mutants.json, so that the number only goes down.
#
# Needs: cargo-mutants (CI pins 27.1.0), python3. About 20 minutes on 4
# cores with 2 jobs (MUTANTS_JOBS). Usage: verification/media/mutants.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
cd "$here/../../backend/infra"
# cargo-mutants builds a copy of the workspace for each job. Without debug
# data a copy is much smaller: the first CI run (3 jobs, with debug data)
# lost its runner after 37 minutes.
export CARGO_PROFILE_DEV_DEBUG=0 CARGO_PROFILE_TEST_DEBUG=0
# Some changes make a cleaner ask for memory without end. With a limit of
# 6 GB for each process that test stops (the change is caught), and the
# machine is not the thing that stops.
ulimit -v 6000000
# Exit 2 (some missed) and 3 (some timed out) are judged below.
cargo mutants -p famichat_mls_core \
  --file 'famichat_mls_core/src/metadata.rs' --file 'famichat_mls_core/src/metadata/*.rs' \
  -j "${MUTANTS_JOBS:-2}" -o "$out" --timeout 60 --cargo-arg=--lib -- metadata \
  | grep -vE '^(caught|ok|unviable) ' || [ "${PIPESTATUS[0]}" -le 3 ]
python3 - "$out/mutants.out" "$here/mutants.json" <<'PY'
import json, sys
from collections import Counter
from pathlib import Path
out, limits = Path(sys.argv[1]), json.loads(Path(sys.argv[2]).read_text())
missed = Counter(line.split(":")[0] for line in (out / "missed.txt").read_text().splitlines())
caught = len((out / "caught.txt").read_text().splitlines())
bad = 0
for name in sorted(set(limits) | set(missed)):
    now, limit = missed.get(name, 0), limits.get(name, 0)
    word = "pass" if now == limit else "FAIL: more missed" if now > limit else "FAIL: fewer missed, write the new number in mutants.json"
    bad += now != limit
    print(f"{word}: {name}: {now} missed, mutants.json says {limit}")
print(f"{caught} caught, {sum(missed.values())} missed")
if caught < 100:
    bad += 1
    print("FAIL: under 100 caught: the run itself did not work")
sys.exit(1 if bad else 0)
PY
