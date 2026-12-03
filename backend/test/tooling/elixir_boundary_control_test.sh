#!/usr/bin/env bash

# Control for the context boundaries (`use Boundary`, checked by
# `./run elixir:compile:check`, which compiles with --warnings-as-errors).
# Plants one violation of each rule, checks that the compile fails and names
# it, removes them, and checks that the compile passes.

# shellcheck source=test/tooling/control_helpers.sh
source "$(dirname "${BASH_SOURCE[0]}")/control_helpers.sh"

printf 'control: boundary rules fail the compile\n'

# 1. A context uses a module that another context does not export.
plant lib/famichat_web/zz_lint_control_internal.ex <<'EOF'
defmodule FamichatWeb.ZzLintControlInternal do
  @moduledoc false
  def load, do: Famichat.Chat.ConversationSecurityRevocationStore.load_by_ref(1, 2)
end
EOF

# 2. Chat uses Notifications (Notifications depends on Chat, never back).
plant lib/famichat/chat/zz_lint_control_notifications.ex <<'EOF'
defmodule Famichat.Chat.ZzLintControlNotifications do
  @moduledoc false
  def push, do: Famichat.Notifications.__info__(:module)
end
EOF

# 3. The web layer builds an Ecto query.
plant lib/famichat_web/zz_lint_control_query.ex <<'EOF'
defmodule FamichatWeb.ZzLintControlQuery do
  @moduledoc false
  import Ecto.Query
  def ids, do: from(u in "users", select: u.id)
end
EOF

# 4. The web layer runs SQL by itself.
plant lib/famichat_web/zz_lint_control_sql.ex <<'EOF'
defmodule FamichatWeb.ZzLintControlSql do
  @moduledoc false
  def ping, do: Ecto.Adapters.SQL.query!(Famichat.Repo, "SELECT 1")
end
EOF

expect_fail elixir:compile:check \
  "module Famichat.Chat.ConversationSecurityRevocationStore is not exported by its owner boundary Famichat.Chat" \
  "references from Famichat.Chat to Famichat.Notifications are not allowed" \
  "references from FamichatWeb to Ecto.Query are not allowed" \
  "references from FamichatWeb to Ecto.Adapters.SQL are not allowed"
unplant_all

# 5. Chat lists Notifications in its deps: the two boundaries form a cycle.
change lib/famichat/chat.ex \
  '/^    deps: \[$/,/^    \]/ s/^      Famichat,$/      Famichat,\n      Famichat.Notifications,/'
expect_fail elixir:compile:check "dependency cycle found"
unplant_all

expect_pass elixir:compile:check
printf 'boundary control passed\n'
