#!/usr/bin/env bash

# Control for `./run elixir:lint` (Credo, strict, through the baseline
# ratchet). Plants one violation of each rule added to .credo.exs, checks
# that the gate fails and names each one as a NEW key, removes them, and
# checks that the gate passes.

# shellcheck source=test/tooling/control_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/control_helpers.sh"

printf 'control: Credo rules fail elixir:lint\n'

# Custom.NoCrossContextRepo: Chat reads a table of Identity through Repo.
plant lib/famichat/chat/zz_lint_control_cross_context.ex <<'EOF'
defmodule Famichat.Chat.ZzLintControlCrossContext do
  @moduledoc false
  alias Famichat.Accounts.User
  alias Famichat.Repo

  @spec user(term()) :: term()
  def user(id), do: Repo.get(User, id)
end
EOF

# Custom.SchemaInContextFolder: a table schema in the web layer.
plant lib/famichat_web/zz_lint_control_schema.ex <<'EOF'
defmodule FamichatWeb.ZzLintControlSchema do
  @moduledoc false
  use Ecto.Schema

  schema "zz_lint_control" do
    field :name, :string
  end
end
EOF

# Custom.NoRepoInWeb: the web layer calls Repo.
plant lib/famichat_web/zz_lint_control_repo.ex <<'EOF'
defmodule FamichatWeb.ZzLintControlRepo do
  @moduledoc false
  def all, do: Famichat.Repo.all("users")
end
EOF

# Readability.Specs (public function of a context without @spec) and
# Warning.UnsafeToAtom.
plant lib/famichat/zz_lint_control_specs.ex <<'EOF'
defmodule Famichat.ZzLintControlSpecs do
  @moduledoc false
  def to_atom(name), do: String.to_atom(name)
end
EOF

# strict: true. AliasOrder is a low-priority check that only strict reports.
plant lib/famichat/zz_lint_control_strict.ex <<'EOF'
defmodule Famichat.ZzLintControlStrict do
  @moduledoc false
  alias Famichat.Repo
  alias Famichat.Cache

  @spec modules() :: [module()]
  def modules, do: [Repo, Cache]
end
EOF

# Design.SkipTestWithoutComment.
plant test/zz_lint_control_skip_test.exs <<'EOF'
defmodule Famichat.ZzLintControlSkipTest do
  use ExUnit.Case, async: true

  @tag :skip
  test "skipped" do
    assert true
  end
end
EOF

expect_fail elixir:lint \
  "ratchet credo: NEW violations" \
  "zz_lint_control_cross_context.ex|Custom.NoCrossContextRepo|" \
  "zz_lint_control_schema.ex|Custom.SchemaInContextFolder|" \
  "zz_lint_control_repo.ex|Custom.NoRepoInWeb|" \
  "zz_lint_control_specs.ex|Readability.Specs|" \
  "zz_lint_control_specs.ex|Warning.UnsafeToAtom|" \
  "zz_lint_control_strict.ex|Readability.AliasOrder|" \
  "zz_lint_control_skip_test.exs|Design.SkipTestWithoutComment|"
unplant_all

expect_pass elixir:lint
printf 'credo control passed\n'
