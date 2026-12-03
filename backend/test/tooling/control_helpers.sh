#!/usr/bin/env bash

# Helpers for the gate controls in this folder. A control plants a violation
# in the real tree, runs the real `./run <gate>`, checks that it fails with
# the expected finding, removes the violation, and checks that the gate
# passes again. Source this file; it sets `backend_dir` and an EXIT trap that
# removes every planted file and restores every changed file.

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
control_backup_dir="$(mktemp -d)"
control_planted=()
control_changed=()

control_cleanup() {
  unplant_all
  rm -rf "${control_backup_dir}"
}
trap control_cleanup EXIT

# plant <path relative to backend/> ; content on stdin
plant() {
  local path="$1"
  if [[ -e "${backend_dir}/${path}" ]]; then
    printf 'control: %s already exists, not planting over it\n' "${path}" >&2
    exit 1
  fi
  mkdir -p "$(dirname "${backend_dir}/${path}")"
  cat >"${backend_dir}/${path}"
  control_planted+=("${path}")
}

# change <path> <sed expression> ; the file is restored on unplant_all
change() {
  local path="$1" expr="$2"
  cp "${backend_dir}/${path}" "${control_backup_dir}/$(basename "${path}")"
  control_changed+=("${path}")
  sed -i -e "${expr}" "${backend_dir}/${path}"
  if cmp -s "${backend_dir}/${path}" "${control_backup_dir}/$(basename "${path}")"; then
    printf 'control: the change to %s did not apply\n' "${path}" >&2
    exit 1
  fi
}

# Removes every planted file and restores every changed file.
unplant_all() {
  local path
  for path in "${control_planted[@]+"${control_planted[@]}"}"; do
    rm -f "${backend_dir}/${path}"
  done
  for path in "${control_changed[@]+"${control_changed[@]}"}"; do
    cp "${control_backup_dir}/$(basename "${path}")" "${backend_dir}/${path}"
  done
  control_planted=()
  control_changed=()
}

gate_output=""
gate_status=0

# run_gate "<run task and its args>" ; the words are split on spaces.
run_gate() {
  local -a words
  read -r -a words <<<"$1"
  set +e
  gate_output="$(cd "${backend_dir}" && ./run "${words[@]}" 2>&1)"
  gate_status=$?
  set -e
}

# expect_fail "<gate>" <fixed string>... : the gate fails and its output
# holds every string.
expect_fail() {
  local gate="$1"
  shift
  run_gate "${gate}"
  if [[ "${gate_status}" -eq 0 ]]; then
    printf 'control failed: %s passed with the violation planted\n' "${gate}" >&2
    printf '%s\n' "${gate_output}" >&2
    exit 1
  fi
  local needle
  for needle in "$@"; do
    if ! grep -qF -- "${needle}" <<<"${gate_output}"; then
      printf 'control failed: %s failed, but its output lacks: %s\n' \
        "${gate}" "${needle}" >&2
      printf '%s\n' "${gate_output}" >&2
      exit 1
    fi
    printf '  %s fails (exit %s) and reports: %s\n' "${gate}" "${gate_status}" \
      "${needle}"
  done
}

expect_pass() {
  local gate="$1"
  run_gate "${gate}"
  if [[ "${gate_status}" -ne 0 ]]; then
    printf 'control failed: %s fails on the clean tree (exit %s)\n' \
      "${gate}" "${gate_status}" >&2
    printf '%s\n' "${gate_output}" >&2
    exit 1
  fi
  printf '  %s passes (exit 0) without the violation\n' "${gate}"
}
