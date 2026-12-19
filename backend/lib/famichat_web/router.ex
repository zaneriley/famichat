defmodule FamichatWeb.Router do
  use FamichatWeb, :router
  alias FamichatWeb.Plugs.SetLocale
  alias FamichatWeb.Plugs.LocaleRedirection
  alias FamichatWeb.Plugs.CommonMetadata
  alias FamichatWeb.Plugs.CSPHeader
  alias FamichatWeb.Plugs.PutRemoteIp
  alias FamichatWeb.Plugs.SessionRefresh
  import Phoenix.LiveView.Router
  import Phoenix.LiveDashboard.Router
  import Plug.BasicAuth
  require Logger

  pipeline :locale do
    plug SetLocale
    plug LocaleRedirection
  end

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, {FamichatWeb.Layouts, :root}
    plug :protect_from_forgery

    # Phoenix 1.8 no longer sets x-frame-options by default. Keep it for
    # older browsers that ignore CSP frame-ancestors (same value as Phoenix 1.7).
    plug :put_secure_browser_headers, %{
      "strict-transport-security" => "max-age=63072000; includeSubDomains",
      "x-frame-options" => "SAMEORIGIN"
    }

    plug CSPHeader
    plug CommonMetadata
    plug PutRemoteIp
  end

  pipeline :browser_authenticated do
    plug SessionRefresh
  end

  pipeline :admin do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, {FamichatWeb.Layouts, :root}
    plug :protect_from_forgery

    plug :put_secure_browser_headers, %{
      "content-security-policy" =>
        "default-src 'self'; script-src 'self' 'unsafe-inline' 'unsafe-eval'; style-src 'self' 'unsafe-inline'; font-src 'self' data:; connect-src 'self' ws: wss:; img-src 'self' data:;"
    }

    plug CommonMetadata
    # Do not include the LocaleRedirection plug here

    plug :basic_auth, Application.compile_env(:famichat, :admin_basic_auth)
  end

  pipeline :api do
    plug :accepts, ["json"]
    plug :fetch_session
  end

  pipeline :api_authenticated do
    plug FamichatWeb.Plugs.BearerAuth
  end

  scope "/api/v1", FamichatWeb do
    pipe_through :api

    get "/health", HealthController, :index
    post "/setup", AuthController, :bootstrap_admin
    post "/auth/invites", AuthController, :issue_invite
    post "/auth/invites/accept", AuthController, :accept_invite
    post "/auth/invites/complete", AuthController, :complete_invite
    post "/auth/pairings", AuthController, :reissue_pairing
    post "/auth/pairings/redeem", AuthController, :redeem_pairing

    post "/auth/passkeys/register/challenge",
         AuthController,
         :passkey_register_challenge

    post "/auth/passkeys/register", AuthController, :passkey_register

    post "/auth/passkeys/assert/challenge",
         AuthController,
         :passkey_assert_challenge

    post "/auth/passkeys/assert", AuthController, :passkey_assert
    post "/auth/sessions/refresh", AuthController, :refresh_session
    delete "/auth/devices/:device_id", AuthController, :revoke_device
    post "/auth/recovery", AuthController, :issue_recovery
    post "/auth/recovery/redeem", AuthController, :redeem_recovery
  end

  scope "/api/v1", FamichatWeb do
    pipe_through [:api, :api_authenticated]

    get "/me", UserController, :me
  end

  # A blob segment is raw bytes (application/octet-stream) both ways; its
  # errors are JSON.
  pipeline :api_bytes do
    plug :accepts, ["bin", "json"]
    plug :fetch_session
  end

  scope "/api/v1", FamichatWeb.API do
    pipe_through [:api_bytes, :api_authenticated]

    put "/blobs/:id/segments/:n", BlobController, :put_segment
    get "/blobs/:id/segments/:n", BlobController, :show_segment
  end

  scope "/api/v1", FamichatWeb.API do
    pipe_through [:api, :api_authenticated]

    get "/me/conversations", ChatReadController, :index_me_conversations
    post "/conversations", ConversationController, :create
    get "/conversations/:id", ConversationController, :show
    patch "/conversations/:id", ConversationController, :update
    delete "/conversations/:id", ConversationController, :close

    patch "/conversations/:id/settings",
          ConversationController,
          :update_settings

    post "/conversations/:id/members", ConversationController, :add_member

    delete "/conversations/:id/members/:user_id",
           ConversationController,
           :remove_member

    put "/conversations/:id/members/:user_id",
        ConversationController,
        :update_member

    post "/conversations/:id/leave", ConversationController, :leave
    get "/conversations/:id/messages", ChatReadController, :index_messages
    post "/conversations/:id/messages", ChatWriteController, :create_message

    delete "/conversations/:id/messages/:seq", MessageController, :delete

    # Attachments (ATT-01, ATT-02): encrypted bytes only.
    post "/conversations/:id/blobs", BlobController, :create

    # MLS delivery service (ADR 013): KeyPackages, the roster and Welcomes.
    get "/me/key_packages", KeyPackageController, :show
    post "/me/key_packages", KeyPackageController, :create
    post "/conversations/:id/key_packages/claim", KeyPackageController, :claim
    get "/conversations/:id/roster", ConversationLogController, :roster
    get "/conversations/:id/welcomes", ConversationLogController, :welcomes
  end

  # Enables LiveDashboard only for development.
  #
  # If you want to use the LiveDashboard in production, you should put
  # it behind authentication and allow only admins to access it.
  # Conditional block for development-only routes
  # We're defining these first as to not trigger the :locale redirection pipeline.
  if Application.compile_env(:famichat, :environment) in [:dev, :test] do
    scope "/admin", FamichatWeb do
      pipe_through [:admin]

      live_dashboard "/dashboard", metrics: FamichatWeb.Telemetry
    end
  end

  scope "/", FamichatWeb do
    pipe_through :browser
    get "/", RootRedirectController, :index
    post "/session/qr", AuthController, :qr_sign_in
    post "/session/resume", SessionController, :resume
    get "/up", UpController, :index
    get "/up/databases", UpController, :databases
  end

  pipeline :validate_invite do
    plug FamichatWeb.Plugs.ValidateInviteToken
  end

  pipeline :enrollment_binding do
    plug FamichatWeb.Plugs.EnrollmentBinding
  end

  pipeline :validate_family_setup do
    plug FamichatWeb.Plugs.ValidateFamilySetupToken
  end

  if Application.compile_env(:famichat, :environment) in [:dev, :test] do
    scope "/:locale", FamichatWeb do
      pipe_through [:browser, :locale]

      live_session :components,
        on_mount: FamichatWeb.LiveHelpers,
        layout: {FamichatWeb.Layouts, :workbench} do
        live "/components", ComponentsLive, :index
      end
    end
  end

  # Invite route — validated at HTTP layer before LiveView mounts.
  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :locale, :validate_invite]

    live_session :invite_session, on_mount: FamichatWeb.LiveHelpers do
      live "/invites/:token", AuthLive.InviteLive, :index
    end
  end

  # Family setup link — validated at HTTP layer before LiveView mounts.
  scope "/:locale", FamichatWeb do
    pipe_through [
      :browser,
      :locale,
      :validate_family_setup,
      :enrollment_binding
    ]

    live_session :family_setup_session, on_mount: FamichatWeb.LiveHelpers do
      live "/families/start/:token", AuthLive.FamilySetupLive, :index
    end
  end

  # Self-service family creation — public, no auth, no token validation.
  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :locale]

    live_session :family_new_session, on_mount: FamichatWeb.LiveHelpers do
      live "/families/new", AuthLive.FamilyNewLive, :index
    end
  end

  # First-run admin setup — no auth required, locale-prefixed.
  # The LiveView itself gates on "admin already exists" and redirects away.
  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :locale, :enrollment_binding]

    live_session :admin_setup, on_mount: {FamichatWeb.LiveHelpers, :default} do
      live "/setup", AdminLive.SetupLive, :index
    end
  end

  # Community admin panel — requires authentication.
  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :browser_authenticated, :locale]

    live_session :admin_panel_session,
      on_mount: {FamichatWeb.LiveHelpers, :require_authenticated} do
      live "/admin", AdminLive.CommunityAdminLive, :index
    end
  end

  # All other locale-scoped routes.
  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :browser_authenticated, :locale]

    # Family context switch — form POST from LiveView to update session cookie.
    post "/families/join", FamilyContextController, :join
    post "/families/switch", FamilyContextController, :switch

    # HomeLive defers renewal until the browser checks its local device.
    live_session :home_session, on_mount: FamichatWeb.LiveHelpers do
      live "/", HomeLive, :index
    end
  end

  scope "/:locale", FamichatWeb do
    pipe_through [:browser, :locale]

    # Public browser routes intentionally skip SessionRefresh.
    live_session :default, on_mount: FamichatWeb.LiveHelpers do
      live "/login", AuthLive.LoginLive, :index
    end

    # Logout: clears the Plug session and redirects to login.
    get "/logout", SessionController, :delete
  end

  # API catch-all must be last so it does not shadow any /api/v1 routes defined
  # above. Phoenix matches routes in declaration order.
  scope "/api", FamichatWeb do
    pipe_through :api
    match :*, "/*path", FallbackController, :not_found
  end

  # Browser catch-all: any path not matched above gets a proper 404 page.
  # This replaces the old LocaleCatchAllController that returned 200 redirects.
  scope "/", FamichatWeb do
    pipe_through :browser
    get "/*path", FallbackController, :not_found_html
  end
end
