#!/usr/bin/env bash

set -euo pipefail

backend_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
repo_root="$(cd "${backend_dir}/.." && pwd)"

fail() {
  printf 'ci contract check failed: %s\n' "$1" >&2
  exit 1
}

require_match() {
  local file_path="$1"
  local pattern="$2"
  local description="$3"

  if ! grep -Fq -- "$pattern" "$file_path"; then
    fail "$description"
  fi
}

require_absent() {
  local file_path="$1"
  local pattern="$2"
  local description="$3"

  if grep -Fq -- "$pattern" "$file_path"; then
    fail "$description"
  fi
}

function_body() {
  local file_path="$1"
  local function_name="$2"

  awk -v target="function ${function_name} {" '
    $0 == target {
      in_function = 1
      next
    }

    in_function && /^function [^ ]+ \{/ {
      exit
    }

    in_function {
      print
    }
  ' "${file_path}"
}

require_function_body_match() {
  local file_path="$1"
  local function_name="$2"
  local pattern="$3"
  local description="$4"
  local body

  body="$(function_body "${file_path}" "${function_name}")"

  if [[ -z "${body}" ]]; then
    fail "${description} (function ${function_name} not found)"
  fi

  if ! grep -Fq -- "${pattern}" <<<"${body}"; then
    fail "${description}"
  fi
}

require_function_body_absent() {
  local file_path="$1"
  local function_name="$2"
  local pattern="$3"
  local description="$4"
  local body

  body="$(function_body "${file_path}" "${function_name}")"

  if [[ -z "${body}" ]]; then
    fail "${description} (function ${function_name} not found)"
  fi

  if grep -Fq -- "${pattern}" <<<"${body}"; then
    fail "${description}"
  fi
}

run_file="${backend_dir}/run"
toolchain_file="${backend_dir}/rust-toolchain.toml"
workspace_cargo="${backend_dir}/infra/Cargo.toml"
wasm_cargo="${backend_dir}/infra/famichat_mls_core/Cargo.toml"
dockerfile="${backend_dir}/Dockerfile"
lint_workflow="${repo_root}/.github/workflows/lint.yml"
test_workflow="${repo_root}/.github/workflows/ci-test.yml"
messaging_workflow="${repo_root}/.github/workflows/messaging-qa.yml"

require_match "${run_file}" 'if [[ -f "infra/Cargo.toml" ]]; then' 'backend/run does not resolve the workspace root manifest'
require_match "${run_file}" 'echo "Rust workspace not found. Expected infra/Cargo.toml."' 'backend/run still points at the legacy Rust manifest path'
require_match "${run_file}" 'function rust:deny {' 'backend/run is missing rust:deny'
require_match "${run_file}" 'function rust:verify {' 'backend/run is missing rust:verify'
require_match "${run_file}" 'function ci:check-contract {' 'backend/run is missing ci:check-contract'
require_match "${run_file}" 'function ci:tooling-test {' 'backend/run is missing ci:tooling-test'
require_match "${run_file}" "deny_config_path=\"\${RUST_DENY_CONFIG_PATH:-infra/deny.toml}\"" 'backend/run does not support overriding the cargo-deny config path'
require_function_body_match "${run_file}" 'rust:verify' 'rust:fmt' 'backend/run rust:verify no longer runs rust:fmt'
require_function_body_match "${run_file}" 'rust:verify' 'rust:clippy' 'backend/run rust:verify no longer runs rust:clippy'
require_function_body_match "${run_file}" 'rust:verify' 'wasm:check' 'backend/run rust:verify no longer runs wasm:check'
require_function_body_match "${run_file}" 'rust:verify' 'rust:test' 'backend/run rust:verify no longer runs rust:test'
require_function_body_match "${run_file}" 'rust:verify' 'rust:deny' 'backend/run rust:verify no longer runs rust:deny'
require_function_body_match "${run_file}" 'ci:lint' 'ci:tooling-test' 'backend/run ci:lint does not include the tooling test suite'
require_function_body_match "${run_file}" 'ci:lint' 'rust:lint' 'backend/run ci:lint does not include rust:lint'
require_function_body_absent "${run_file}" 'ci:lint' 'rust:lint || echo "rust:lint: pre-existing clippy issues (advisory)"' 'backend/run still treats Rust lint as advisory'

# A renamed module is renamed at its callers, not kept as a forwarding shim.
# Ten "deprecated" shims with no callers were deleted in one review.
if git -C "${repo_root}" grep -nE '@deprecated|Deprecated (shim|alias|type alias)' -- backend/lib; then
  fail 'backend/lib holds a deprecated shim; rename the callers and delete it'
fi
require_function_body_match "${run_file}" 'ci:tooling-test' 'lint_gates_blocking_test.sh' 'backend/run ci:tooling-test does not run the lint gate test'
require_function_body_match "${run_file}" 'ci:tooling-test' 'rust_workspace_lints_test.sh' 'backend/run ci:tooling-test does not run rust_workspace_lints_test.sh'
require_function_body_match "${run_file}" 'ci:tooling-test' 'rust_clippy_ratchet_test.sh' 'backend/run ci:tooling-test does not run rust_clippy_ratchet_test.sh'
require_function_body_match "${run_file}" 'ci:tooling-test' 'rust_decide_purity_test.sh' 'backend/run ci:tooling-test does not run rust_decide_purity_test.sh'
require_function_body_match "${run_file}" 'ci:tooling-test' 'rust_deny_rules_test.sh' 'backend/run ci:tooling-test does not run rust_deny_rules_test.sh'
require_function_body_match "${run_file}" 'ci:tooling-test' 'rust_unused_deps_test.sh' 'backend/run ci:tooling-test does not run rust_unused_deps_test.sh'
require_function_body_match "${run_file}" 'ci:lint' 'elixir:lint' 'backend/run ci:lint does not include Credo (elixir:lint)'
require_function_body_match "${run_file}" 'ci:lint' 'js:fix:check' 'backend/run ci:lint does not include Biome (js:fix:check)'
require_function_body_match "${run_file}" 'ci:lint' 'css:lint:check' 'backend/run ci:lint does not include stylelint (css:lint:check)'
require_function_body_absent "${run_file}" 'ci:lint' '(advisory)' 'backend/run ci:lint still treats a lint check as advisory'
require_function_body_match "${run_file}" 'ci:test' 'wasm:check' 'backend/run ci:test no longer runs wasm:check'
require_function_body_match "${run_file}" 'ci:test' 'rust:test' 'backend/run ci:test no longer runs rust:test'

require_match "${toolchain_file}" 'channel = "1.100.1"' 'root rust-toolchain.toml is not pinned to 1.100.1'
require_match "${toolchain_file}" 'targets = ["wasm32-unknown-unknown", "wasm32-wasip1"]' 'root rust-toolchain.toml does not provision the wasm targets (core and packing)'

require_match "${workspace_cargo}" '[profile.release.package.famichat_mls_core]' 'workspace Cargo.toml is missing the famichat_mls_core release override'
require_match "${workspace_cargo}" 'opt-level = "z"' 'workspace Cargo.toml is missing the famichat_mls_core opt-level override'
require_absent "${wasm_cargo}" '[profile.release]' 'famichat_mls_core Cargo.toml still carries a package-local release profile'

require_match "${dockerfile}" 'default-toolchain 1.100.1' 'Dockerfile does not install the pinned Rust toolchain'
require_match "${dockerfile}" 'rustup target add wasm32-unknown-unknown' 'Dockerfile does not install the wasm target'
require_match "${dockerfile}" 'cargo-deny' 'Dockerfile does not install cargo-deny'
require_match "${dockerfile}" 'cargo-machete' 'Dockerfile does not install cargo-machete'

require_match "${lint_workflow}" 'toolchain: 1.100.1' 'lint workflow does not pin Rust to 1.100.1'
require_match "${lint_workflow}" 'targets: wasm32-unknown-unknown' 'lint workflow does not install the wasm target'
require_match "${lint_workflow}" 'cargo-deny' 'lint workflow does not install cargo-deny'
require_match "${lint_workflow}" 'cargo-machete' 'lint workflow does not install cargo-machete'
require_match "${lint_workflow}" 'run: ./run ci:lint' 'lint workflow does not run the canonical ci:lint command'

require_match "${test_workflow}" 'toolchain: 1.100.1' 'test workflow does not pin Rust to 1.100.1'
require_match "${test_workflow}" 'targets: wasm32-unknown-unknown' 'test workflow does not install the wasm target'
require_match "${test_workflow}" 'run: ./run ci:test' 'test workflow does not run the canonical ci:test command'

require_match "${messaging_workflow}" 'run: ./run ci:setup-db' 'messaging QA workflow does not prepare the database before probes'
require_match "${messaging_workflow}" 'run: ./run qa:messaging:fast' 'messaging QA workflow does not run the canonical fast QA command'
require_match "${messaging_workflow}" 'run: ./run qa:messaging:deep' 'messaging QA workflow does not run the canonical deep QA command'
# qa_timing_test.sh exercises PASS, WARN and rejected reports through the
# same verifier. Require both jobs to supply their mode and build identity.
for mode in fast deep; do
  # Match literal workflow variables, which expand only on the runner.
  # shellcheck disable=SC2016
  require_match "${messaging_workflow}" \
    './run ci:check-messaging-report "../.tmp/_qa_messaging/${QA_RUN_ID}" '"$mode"' "$QA_RUN_ID" "$GITHUB_SHA"' \
    "messaging QA workflow does not verify the $mode report for this build"
done

require_match "${repo_root}/.github/workflows/release-please.yml" 'RELEASE_PLEASE_TOKEN' 'release-please workflow is not gated on a dedicated release token'
require_match "${repo_root}/.github/workflows/release-please.yml" 'Skipping release-please: configure RELEASE_PLEASE_TOKEN' 'release-please workflow no longer skips cleanly when the release token is unavailable'

# The Docker build context is backend/. The Rust build output must stay out
# of it: one joined line ("*.docinfra/target/") once let it in.
grep -qx 'infra/target/' "${backend_dir}/.dockerignore" ||
  fail 'backend/.dockerignore does not exclude infra/target/ on its own line'

# One copy of each tool config. A second copy at another path is never read
# and drifts (a backend lefthook file once ran `|| true`).
require_single_path() {
  local expected="$1"
  local name="${expected##*/}"
  local found
  found="$(git -C "${repo_root}" ls-files | awk -F/ -v n="${name}" '$NF == n' | grep -v '^backend/priv/' || true)"
  [[ "${found}" == "${expected}" ]] ||
    fail "${name} must exist once, at ${expected}; found: ${found:-nothing}"
}
require_single_path '.lefthook.yml'
require_single_path 'release-please-config.json'
require_single_path '.release-please-manifest.json'
require_single_path 'backend/.formatter.exs'
require_single_path 'backend/.dockerignore'

# The repository root holds only these entries. Code lives in backend/,
# design docs in docs/, model checks in verification/. A new top-level
# folder (a spike, a second agents folder) goes in one of them or is deleted.
root_entries="$(git -C "${repo_root}" ls-files | cut -d/ -f1 | sort -u | tr '\n' ' ')"
allowed_root='.agents .claude .devcontainer .github .gitignore .gitleaks.toml .lefthook.yml .mcp.json .release-please-manifest.json AGENTS.md README.md backend docs release-please-config.json verification '
[[ "${root_entries}" == "${allowed_root}" ]] ||
  fail "repository root entries changed. Allowed: ${allowed_root}; found: ${root_entries}"

# Two migrations with one version run as one: Ecto records the version once
# and skips the other file for good. Each version must be unique.
dup_versions="$(git -C "${repo_root}" ls-files 'backend/priv/repo/migrations/*.exs' |
  xargs -n1 basename | cut -d_ -f1 | sort | uniq -d | tr '\n' ' ')"
[[ -z "${dup_versions}" ]] ||
  fail "migration versions used twice in backend/priv/repo/migrations: ${dup_versions}"

# ExUnit runs only files named *_test.exs. A test file with another name
# (error_html.test.exs once) never runs, and nobody sees it fail.
stray_tests="$(git -C "${repo_root}" ls-files 'backend/test/*.exs' |
  grep -v '_test\.exs$' | grep -v '^backend/test/support/' |
  grep -vx 'backend/test/test_helper.exs' | tr '\n' ' ' || true)"
[[ -z "${stray_tests}" ]] ||
  fail "test files that ExUnit never runs (name them *_test.exs): ${stray_tests}"

# A tracked file in an ignored folder is source to git and a cache to the
# tree (a 4.5 MB tla2tools.jar once). Track it or ignore it, not both.
tracked_ignored="$(git -C "${repo_root}" ls-files -ci --exclude-standard | tr '\n' ' ')"
[[ -z "${tracked_ignored}" ]] ||
  fail "tracked files that .gitignore ignores: ${tracked_ignored}"

printf 'ci contract check passed\n'

