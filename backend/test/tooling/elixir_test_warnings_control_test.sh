#!/usr/bin/env bash

# Control for `./run elixir:test:warnings`. Plants a test file with an unused
# variable, checks that the gate fails and names it, removes it, and checks
# that the gate passes. It needs the test environment (MIX_ENV=test and its
# variables), so `./run ci:test` runs it, not ci:tooling-test.

# shellcheck source=test/tooling/control_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/control_helpers.sh"

printf 'control: a warning in a test file fails elixir:test:warnings\n'

plant test/zz_lint_control_warning_test.exs <<'EOF'
defmodule Famichat.ZzLintControlWarningTest do
  use ExUnit.Case, async: true

  test "computes a value and never checks it" do
    value = 1 + 1
    assert true
  end
end
EOF

expect_fail elixir:test:warnings \
  "ratchet test-warnings: NEW violations" \
  'test/zz_lint_control_warning_test.exs|variable "value" is unused'
unplant_all

expect_pass elixir:test:warnings
printf 'test warnings control passed\n'
