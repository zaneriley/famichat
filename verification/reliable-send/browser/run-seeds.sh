#!/usr/bin/env bash
# Runs the browser history check for a list of seeds.
#
#   RESET="<command that gives the app an empty database and restarts it>" \
#   PSQL="<psql command for that database>" \
#   ./run-seeds.sh <base-url> <out-dir> <seed>...
#
# Optional: FAULTS=all|none|<list> (default all), STEPS (default 25),
# SCENARIO=<name> to run fixed steps instead of a random walk (driver.js).
#
# Each seed needs an empty database, because the driver does first-run setup.
# Exit code 0 only when every seed gives a history with no violation.
set -uo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
base="$1"; out="$2"; shift 2
mkdir -p "$out"; bad=0
for seed in "$@"; do
  bash -c "$RESET" >/dev/null 2>&1
  # shellcheck disable=SC2086
  node "$here/driver.js" --base "$base" --seed "$seed" --steps "${STEPS:-25}" \
      --faults "${FAULTS:-all}" ${SCENARIO:+--scenario "$SCENARIO"} --two-tabs \
      --out "$out/seed-$seed.jsonl" >"$out/seed-$seed.driver.log" 2>&1
  status=$?
  # 3 = the run finished, and a check of a fixed scenario failed.
  if [ "$status" -ne 0 ] && [ "$status" -ne 3 ]; then
    echo "seed $seed: DRIVER ERROR (see $out/seed-$seed.driver.log)"; bad=1; continue
  fi
  grep -E '^check: ' "$out/seed-$seed.driver.log" | sed "s/^/seed $seed: /"
  [ "$status" -eq 3 ] && bad=1
  result="$(node "$here/checker.js" "$out/seed-$seed.jsonl")"
  echo "seed $seed: $(echo "$result" | grep -E '^stats' | sed 's/stats: //') $(echo "$result" | grep -E '^RESULT')"
  echo "$result" | grep -E '^RESULT: valid' >/dev/null || { echo "$result" | tail -n +4 | head -8; bad=1; }
done
exit $bad
