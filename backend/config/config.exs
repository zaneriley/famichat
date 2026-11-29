# This file is responsible for configuring your application and its
# dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.
import Config

config :famichat,
  app_name: "Famichat",
  ecto_repos: [Famichat.Repo],
  generators: [timestamp_type: :utc_datetime],
  registration_open: true,
  default_locale: "en",
  default_theme: "dark",
  supported_locales: ["en", "ja"],
  static_asset_extensions: [
    "png",
    "jpg",
    "jpeg",
    "svg",
    "ico",
    "xml",
    "woff",
    "woff2"
  ]

config :famichat, FamichatWeb.Endpoint,
  # Enable both ipv4 and ipv6 on all interfaces. By the way, the port is
  # configured with an environment variable and it's in the runtime.exs config.
  http: [ip: {0, 0, 0, 0, 0, 0, 0, 0}],
  adapter: Phoenix.Endpoint.Cowboy2Adapter,
  render_errors: [
    formats: [html: FamichatWeb.ErrorHTML, json: FamichatWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Famichat.PubSub,
  live_view: [signing_salt: "aC4Hk8o2"]

config :famichat, Famichat.Repo, adapter: Ecto.Adapters.Postgres

# Safe default for every environment: an explicit allowlist of identifiers and
# machine-readable codes. Never use `metadata: :all`; dev and test widen this
# list in their own config files.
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
  ]

# Redact secrets and message content wherever Phoenix logs request, channel or
# LiveView parameters. Matching is by case-sensitive substring of the parameter
# name, so "token" also covers access_token, refresh_token, invite_token,
# register_token and registration_token.
config :phoenix, :filter_parameters, [
  # Secrets and bearer values
  "password",
  "secret",
  "token",
  "code",
  "cookie",
  "csrf",
  # Passkey (WebAuthn) ceremony payloads, snake_case and camelCase
  "passkey",
  "credential",
  "Credential",
  "attestation",
  "assertion",
  "authenticator",
  "client_data",
  "clientData",
  "signature",
  "challenge",
  "public_key",
  "user_handle",
  "userHandle",
  "rawId",
  # Message content: "body" (channel and API sends), "content", "message"
  # (welcome message), "value" (compose box updates), "welcome", "ciphertext"
  "body",
  "content",
  "message",
  "value",
  "welcome",
  "ciphertext",
  # MLS KeyPackage uploads and claims: "key_packages",
  # "last_resort_key_package"
  "key_package"
]

config :phoenix, :json_library, Jason

config :tzdata, :autoupdate, :disabled

config :famichat, Famichat.Mailer, adapter: Swoosh.Adapters.Local

config :swoosh, :api_client, false

import_config "#{Mix.env()}.exs"
