#!/usr/bin/env bash

# Proves that `./run ci:lint` stops with a failure when any gate listed in
# required_gates fails. It runs the real ci:lint body from backend/run with every
# step replaced by a stub, and makes one step fail at a time.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
run_file="${backend_dir}/run"
required_gates=(
  "elixir:compile:check"
  "elixir:lint"
  "elixir:xref:cycles"
  "elixir:deps:unused"
  "elixir:deps:audit"
  "elixir:dialyzer:check"
  "outbox:wasm:check"
  "core:wasm:check"
  "qr:wasm:check"
  "js:fix:check"
  "css:lint:check"
  "lint:lexicon"
  "rust:lint"
  "rust:lint:workspace"
  "rust:clippy:ratchet"
  "rust:decide:purity"
  "rust:deny"
  "rust:deps:unused"
)

ci_lint_body="$(awk '
  /^function ci:lint \{/ { inside = 1; next }
  inside && /^\}/ { exit }
  inside { print }
' "${run_file}")"

if [[ -z "${ci_lint_body}" ]]; then
  printf 'tooling test failed: ci:lint not found in backend/run\n' >&2
  exit 1
fi

mapfile -t steps < <(awk '$1 !~ /^#/ && NF > 0 { print $1 }' <<<"${ci_lint_body}")

# Prints the exit status of ci:lint when the step named in $1 fails.
ci_lint_status_when_failing() {
  local failing_step="$1"
  local script="set -o errexit; set -o pipefail;"
  local step

  for step in "${steps[@]}"; do
    if [[ "${step}" == "${failing_step}" ]]; then
      script+=" function ${step} { return 1; };"
    else
      script+=" function ${step} { return 0; };"
    fi
  done

  script+=" function ci:lint {
${ci_lint_body}
}; ci:lint"

  if bash -c "${script}" >/dev/null 2>&1; then
    printf '0'
  else
    printf '1'
  fi
}

printf 'tooling test: ci:lint passes when every step passes\n'
if [[ "$(ci_lint_status_when_failing 'no-such-step')" != "0" ]]; then
  printf 'tooling test failed: ci:lint fails although every step passes\n' >&2
  exit 1
fi

for gate in "${required_gates[@]}"; do
  printf 'tooling test: ci:lint fails when %s fails\n' "${gate}"

  if [[ ! " ${steps[*]} " == *" ${gate} "* ]]; then
    printf 'tooling test failed: ci:lint does not run %s\n' "${gate}" >&2
    exit 1
  fi

  if [[ "$(ci_lint_status_when_failing "${gate}")" != "1" ]]; then
    printf 'tooling test failed: ci:lint passes although %s fails\n' "${gate}" >&2
    exit 1
  fi
done

printf 'lint gate tooling tests passed\n'
