defmodule FamichatWeb do
  @moduledoc """
  The entrypoint for defining your web interface, such
  as controllers, views, channels and so on.

  This can be used in your application as:

      use FamichatWeb, :controller
      use FamichatWeb, :view

  The definitions below will be executed for every view,
  controller, etc, so keep them short and clean, focused
  on imports, uses and aliases.

  Do NOT define functions inside the quoted expressions
  below. Instead, define any helper function in modules
  and import those modules here.
  """

  # The web layer never builds an Ecto query and never talks to the database
  # on its own: `check: [apps: ...]` makes every call into :ecto and :ecto_sql
  # a compile error unless the module is listed in `deps`. Ecto.Query and
  # Ecto.Adapters.SQL are not listed on purpose. Ask a context instead.
  use Boundary,
    check: [apps: [:ecto, :ecto_sql]],
    deps: [
      # Changesets come back from contexts and are rendered as form errors.
      Ecto.Changeset,
      Ecto.UUID,
      # Exceptions the web layer rescues to show a friendly error.
      Ecto.ConstraintError,
      Ecto.QueryError,
      Famichat,
      Famichat.Accounts,
      Famichat.Auth.FamilyMembers,
      Famichat.Auth.Identity,
      Famichat.Auth.Onboarding,
      Famichat.Auth.Passkeys,
      Famichat.Auth.RateLimit,
      Famichat.Auth.Recovery,
      Famichat.Auth.Sessions,
      Famichat.Auth.Tokens,
      Famichat.Chat
    ],
    exports: [Endpoint]

  def static_paths,
    do:
      ~w(app css fonts images js play_worker.js favicon.ico favicon-32x32.png favicon-16x16.png site.webmanifest
        robots.txt 502.html maintenance.html
        apple-touch-icon.png android-chrome-192x192.png android-chrome-512x512.png
        browserconfig mstile
        safari-pinned-tab.svg)

  def router do
    quote do
      use Phoenix.Router

      import Plug.Conn
      import Phoenix.Controller
      import Phoenix.LiveView.Router
    end
  end

  def channel do
    quote do
      use Phoenix.Channel
      use Gettext, backend: FamichatWeb.Gettext
    end
  end

  def controller do
    quote do
      use Phoenix.Controller,
        formats: [:html, :json],
        layouts: [html: FamichatWeb.Layouts]

      import Plug.Conn
      use Gettext, backend: FamichatWeb.Gettext
      import FamichatWeb.AppName

      unquote(verified_routes())
    end
  end

  def live_view do
    quote do
      use Phoenix.LiveView,
        layout: {FamichatWeb.Layouts, :app}

      import FamichatWeb.LiveHelpers
      unquote(html_helpers())
    end
  end

  def live_component do
    quote do
      use Phoenix.LiveComponent

      unquote(html_helpers())
    end
  end

  def html do
    quote do
      use Phoenix.Component

      # Import convenience functions from controllers
      import Phoenix.Controller,
        only: [get_csrf_token: 0, view_module: 1, view_template: 1]

      # Include general helpers for rendering HTML
      unquote(html_helpers())
    end
  end

  defp html_helpers do
    quote do
      # HTML escaping functionality
      import Phoenix.HTML
      # Core UI components and translation
      import FamichatWeb.CoreComponents
      use Gettext, backend: FamichatWeb.Gettext
      import FamichatWeb.Components.Typography
      import FamichatWeb.AppName

      # Shortcut for generating JS commands
      alias Phoenix.LiveView.JS

      # Routes generation with the ~p sigil
      unquote(verified_routes())
    end
  end

  def verified_routes do
    quote do
      use Phoenix.VerifiedRoutes,
        endpoint: FamichatWeb.Endpoint,
        router: FamichatWeb.Router,
        statics: FamichatWeb.static_paths()
    end
  end

  @doc """
  When used, dispatch to the appropriate controller/view/etc.
  """
  defmacro __using__(which) when is_atom(which) do
    apply(__MODULE__, which, [])
  end
end
