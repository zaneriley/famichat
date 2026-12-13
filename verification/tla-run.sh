#!/usr/bin/env bash
# Runs TLC on a table of models. Each check.sh next to a model calls this
# with its table on stdin, one line per run:
#
#   module|config|expected result|extra TLC arguments
#
# The expected result is PASS, or the text of the TLC error that a "bug_"
# config MUST give: a bug config turns one design rule off, and if it passes,
# the model is too weak and this script fails.
#
# Run it from the directory of the model. Needs Java 11 or later. Downloads
# tla2tools.jar v1.8.0 once (pinned by SHA-256) to $TLA_JAR or
# verification/.cache/tla2tools-<sha256>.jar.
# v1.8.0 is a rolling prerelease: upstream replaces the jar from time to time.
# When the SHA check fails, download the new jar, run every check.sh with it,
# and update jar_sha only if every line still comes out "ok". v1.7.4 is not a
# substitute: it does not name the violated temporal properties.
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
table="$(cat)"

jar_url="https://github.com/tlaplus/tlaplus/releases/download/v1.8.0/tla2tools.jar"
jar_sha="a44d1d017b5f3c3c3e55434793e4ab35e740d08f3da2327b4733a184f90ed8b6"

jar="${TLA_JAR:-$root/.cache/tla2tools-$jar_sha.jar}"

verify_jar() {
  local sum
  if command -v sha256sum >/dev/null; then
    sum="$(sha256sum "$1" | cut -d' ' -f1)"
  else
    sum="$(shasum -a 256 "$1" | cut -d' ' -f1)"
  fi
  [ "$sum" = "$jar_sha" ] || { echo "tla2tools.jar has the wrong SHA-256: $sum"; exit 2; }
}

if [ -f "$jar" ]; then
  verify_jar "$jar"
else
  mkdir -p "$(dirname "$jar")"
  download="$(mktemp "$jar.XXXXXX")"
  trap 'rm -f "$download"' EXIT
  curl -fsSL -o "$download" "$jar_url"
  verify_jar "$download"
  mv "$download" "$jar"
  trap - EXIT
fi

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
