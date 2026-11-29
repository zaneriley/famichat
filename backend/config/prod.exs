import Config

config :famichat, FamichatWeb.Endpoint,
  cache_static_manifest: "priv/static/cache_manifest.json",
  server: true

# Explicit allowlist: only identifiers and short machine-readable codes reach
# production logs. `metadata: :all` must not be used here: it would also emit
# crash metadata (`conn`, `crash_reason`, process state) and free-form keys
# such as `details`, `error`, `reason` or `changeset`, which can carry message
# content, tokens or request parameters.
config :logger, :console,
  format: {LogfmtEx, :format},
  metadata: [
    :request_id,
    :user_id,
    :device_id,
    :family_id,
    :conversation_id,
    :conversation_type,
    :conversation_count,
    :revocation_ref,
    :error_code,
    :code,
    :timeout_ms
  ],
  level: :info

config :swoosh, api_client: Swoosh.ApiClient.Finch, finch_name: Famichat.Finch

# You can't use mix.env in release builds, so setting this
# let's us check for the environment in the application
config :famichat, environment: :prod

config :famichat, :csp, report_only: false

config :phoenix_live_view, :debug_heex_annotations, false
