#!/usr/bin/env bash

# Controls for the dependency gates:
#   elixir:xref:cycles  a file joins a compile-time cycle
#   elixir:deps:unused  mix.lock holds a package nothing uses
#   elixir:deps:audit   a new Hex security advisory
# Each plants a violation, checks that the gate fails and names it, removes
# it, and checks that the gate passes.

# shellcheck source=test/tooling/control_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/control_helpers.sh"

printf 'control: a new compile-time cycle fails elixir:xref:cycles\n'

# A needs B at compile time (a macro); B calls A at run time.
plant lib/famichat/zz_lint_control_cycle_a.ex <<'EOF'
defmodule Famichat.ZzLintControlCycleA do
  @moduledoc false
  require Famichat.ZzLintControlCycleB

  @spec value() :: integer()
  def value, do: Famichat.ZzLintControlCycleB.one()
end
EOF
plant lib/famichat/zz_lint_control_cycle_b.ex <<'EOF'
defmodule Famichat.ZzLintControlCycleB do
  @moduledoc false
  defmacro one, do: 1

  @spec back() :: integer()
  def back, do: Famichat.ZzLintControlCycleA.value()
end
EOF

expect_fail elixir:xref:cycles \
  "ratchet xref-cycles: NEW violations" \
  "lib/famichat/zz_lint_control_cycle_a.ex" \
  "lib/famichat/zz_lint_control_cycle_b.ex"
unplant_all
expect_pass elixir:xref:cycles

printf 'control: an unused package in mix.lock fails elixir:deps:unused\n'

change mix.lock \
  '1a\  "zz_lint_control": {:hex, :zz_lint_control, "0.1.0", "00", [:mix], [], "hexpm", "00"},'
expect_fail elixir:deps:unused "zz_lint_control"
unplant_all
expect_pass elixir:deps:unused

printf 'control: a new Hex advisory fails elixir:deps:audit\n'

# hex.audit asks hex.pm, so a real new advisory cannot be planted. The
# control feeds the gate's parser and ratchet the real output plus one
# made-up advisory line, then checks the real gate passes.
fixture=test/tooling/zz_lint_control_hex_audit.txt
real_audit="$(cd "${backend_dir}" && { ./run cmd mix hex.audit 2>&1 || true; })"
plant "${fixture}" <<<"${real_audit}"
printf '  zz_lint_control 0.1.0 - EEF-CVE-0000-00000 (HIGH)\n' \
  >>"${backend_dir}/${fixture}"
expect_fail "cmd env HEX_AUDIT_OUTPUT=${fixture} bash scripts/lint/hex_audit.sh" \
  "ratchet hex-audit: NEW violations" \
  "zz_lint_control|EEF-CVE-0000-00000"
unplant_all
expect_pass elixir:deps:audit

printf 'deps controls passed\n'
