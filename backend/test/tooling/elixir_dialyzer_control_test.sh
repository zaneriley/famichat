#!/usr/bin/env bash

# Control for `./run elixir:dialyzer:check` (Dialyzer through the baseline
# ratchet). Plants a function whose @spec its body breaks, checks that the
# gate fails and names it, removes it, and checks that the gate passes.

# shellcheck source=test/tooling/control_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/control_helpers.sh"

printf 'control: a new Dialyzer warning fails elixir:dialyzer:check\n'

plant lib/famichat/zz_lint_control_dialyzer.ex <<'EOF'
defmodule Famichat.ZzLintControlDialyzer do
  @moduledoc false

  @spec answer() :: :ok
  def answer, do: :error
end
EOF

expect_fail elixir:dialyzer:check \
  "ratchet dialyzer: NEW violations" \
  "lib/famichat/zz_lint_control_dialyzer.ex|"
unplant_all

expect_pass elixir:dialyzer:check
printf 'dialyzer control passed\n'
