#!/usr/bin/env bash

# Shared helpers for the Rust gate controls in backend/test/tooling.
# A control plants one violation, runs the real `./run` gate, checks that it
# fails, removes the violation, and checks that the gate passes again.
#
# Source it after setting `backend_dir`. Planted files are removed on exit,
# also when a control fails half way.

control_log="$(mktemp)"
planted_paths=()

control_cleanup() {
  local path
  for path in "${planted_paths[@]}"; do
    rm -rf "${path}"
  done
  rm -f "${control_log}"
}
trap control_cleanup EXIT

# plant <source> <destination>: copies a file into the tree until exit. A
# directory that plant makes is removed with the file.
plant() {
  local dir
  dir="$(dirname "$2")"
  if [[ ! -d "${dir}" ]]; then
    mkdir -p "${dir}"
    planted_paths+=("${dir}")
  fi
  cp "$1" "$2"
  planted_paths+=("$2")
}

# unplant <destination>: removes a planted file now, and its directory when
# plant made it.
unplant() {
  local path
  rm -f "$1"
  for path in "${planted_paths[@]}"; do
    if [[ "${path}" == "$(dirname "$1")" ]]; then
      rm -rf "${path}"
    fi
  done
}

# expect_pass <description> <command...>
expect_pass() {
  local description="$1"
  shift
  printf 'tooling test: %s\n' "${description}"
  local status=0
  "$@" >"${control_log}" 2>&1 || status=$?
  printf '  exit %s (expected 0)\n' "${status}"
  if [[ "${status}" -ne 0 ]]; then
    printf 'tooling test failed: expected success: %s\n' "${description}" >&2
    cat "${control_log}" >&2
    exit 1
  fi
}

# expect_fail <description> <command...>: the output of the last call is in
# ${control_log}, for expect_output.
expect_fail() {
  local description="$1"
  shift
  printf 'tooling test: %s\n' "${description}"
  local status=0
  "$@" >"${control_log}" 2>&1 || status=$?
  printf '  exit %s (expected non-zero)\n' "${status}"
  if [[ "${status}" -eq 0 ]]; then
    printf 'tooling test failed: expected failure: %s\n' "${description}" >&2
    cat "${control_log}" >&2
    exit 1
  fi
}

# expect_output <text>: the last command printed this text.
expect_output() {
  if ! grep -Fq -- "$1" "${control_log}"; then
    printf 'tooling test failed: output does not name %s\n' "$1" >&2
    cat "${control_log}" >&2
    exit 1
  fi
}
