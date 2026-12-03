defmodule Famichat.Notifications do
  @moduledoc """
  The Notifications context: push subscriptions and push delivery.

  It has no functions yet. The module exists so that its boundary holds from
  the first line of code (see "Messaging Contexts and Aggregates" in
  `docs/ia-boundary-guardrails.md`):

    * Notifications may depend on Chat: a new conversation log entry
      triggers a push.
    * Chat must not depend on Notifications. Chat does not list this boundary
      in its `deps`, and if it did, the two boundaries would form a cycle,
      which the boundary compiler rejects.
  """

  use Boundary,
    top_level?: true,
    deps: [
      Famichat,
      Famichat.Chat
    ],
    exports: []
end
