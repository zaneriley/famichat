#!/usr/bin/env bash
# Checks the design model of reliable sending with TLC.
#
#   ./check.sh          the PR set (about 1 minute)
#   ./check.sh --big    also the large safety run (about 6 minutes)
#
# Each line of the table is one run: module, config, and the result that MUST
# come out. A "bug_" config turns one design rule off; it must FAIL with the
# named property. If a bug config passes, the model is too weak and this
# script fails.
#
# Needs Java 11 or later. Downloads tla2tools.jar v1.8.0 once (pinned by
# SHA-256) to $TLA_JAR or ./.cache/tla2tools.jar.
# v1.8.0 is a rolling prerelease: upstream replaces the jar from time to time.
# When the SHA check fails, download the new jar, run this script with it, and
# update jar_sha only if every line still comes out "ok". v1.7.4 is not a
# substitute: it does not name the violated temporal properties.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
cd "$here"

jar="${TLA_JAR:-$here/.cache/tla2tools.jar}"
jar_url="https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar"
jar_sha="05d7411488abe0abaa2a9f6c8cbb2a1cfa5003e25775b3b8e4c80999bb32f63e"

if [ ! -f "$jar" ]; then
  mkdir -p "$(dirname "$jar")"
  curl -fsSL -o "$jar" "$jar_url"
fi
if command -v sha256sum >/dev/null; then sum="$(sha256sum "$jar" | cut -d' ' -f1)"; else sum="$(shasum -a 256 "$jar" | cut -d' ' -f1)"; fi
[ "$sum" = "$jar_sha" ] || { echo "tla2tools.jar has the wrong SHA-256: $sum"; exit 2; }

# module | config | expected result | extra TLC arguments
table='
ReliableSend|fixed_safety|PASS|
ReliableSend|fixed_liveness|PASS|
ReliableSend|bug_no_idem_key|Invariant NoDupLog is violated|
ReliableSend|bug_ack_first|Invariant NoLoss is violated|
ReliableSend|bug_pipelined|Invariant SenderOrder is violated|
ReliableSend|bug_arrival_view|Invariant ViewPrefix is violated|
ReliableSend|bug_no_retry|Temporal properties EventuallyLogged and OutboxDrains were violated|-deadlock
TodaySubmit|submit_fixed|PASS|
TodaySubmit|submit_today|Invariant SentWhatWasMeant is violated|
'
[ "${1:-}" = "--big" ] && table="$table
ReliableSend|fixed_safety_big|PASS|
"

failed=0
while IFS='|' read -r module config expected extra; do
  [ -n "$module" ] || continue
  meta="$(mktemp -d)"
  # A config with temporal PROPERTIES runs on one worker. With several, TLC
  # may stop at a counterexample that breaks only some of the properties and
  # name only those, so the expected text does not match. CI saw this once
  # (bug_no_retry named only OutboxDrains); -workers 8 shows it about 1 run in 8.
  workers=auto
  grep -q '^PROPERTIES' "$config.cfg" && workers=1
  # shellcheck disable=SC2086
  out="$(java -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers "$workers" -metadir "$meta" \
    -config "$config.cfg" $extra "$module.tla" 2>&1 || true)"
  rm -rf "$meta" ./*_TTrace_* 2>/dev/null || true
  states="$(printf '%s\n' "$out" | grep -E 'distinct states found' | tail -1 | sed -E 's/.* ([0-9,]+) distinct states found.*/\1/')"
  if [ "$expected" = "PASS" ]; then
    if printf '%s\n' "$out" | grep -q "Model checking completed. No error has been found."; then
      echo "ok    $config: no error, $states distinct states"
    else
      echo "FAIL  $config: expected no error"; printf '%s\n' "$out" | grep -E '^Error' | head -3 | sed 's/^/      TLC: /'; failed=1
    fi
  else
    if printf '%s\n' "$out" | grep -q "Error: $expected"; then
      echo "ok    $config: planted bug found ($expected), $states distinct states"
    else
      echo "FAIL  $config: the planted bug was NOT found (expected: $expected)"
      printf '%s\n' "$out" | grep -E '^Error|distinct states found' | head -3 | sed 's/^/      TLC: /'; failed=1
    fi
  fi
done <<EOF2
$table
EOF2

exit "$failed"
