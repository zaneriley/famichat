defmodule FamichatWeb.Navigation do
  @moduledoc """
  Main navigation LiveComponent for Famichat.

  Renders the top-level application bar with:
  - Famichat logo (links to home)
  - EN/JA language switcher

  Usage:
      <.live_component module={FamichatWeb.Navigation} id="nav" current_path={@current_path} user_locale={@locale} />

  Assigns:
  - `current_path`: Current URL path (default: "/")
  - `user_locale`: User's locale string, e.g. "en" or "ja" (default: "en")

  All user-visible labels use `gettext/1` for i18n support.

  `language_switcher/1` is a function component with the EN/JA links alone.
  """
  use FamichatWeb, :live_component
  alias FamichatWeb.Router.Helpers, as: Routes
  import FamichatWeb.Components.Typography

  @supported_locales Application.compile_env(:famichat, :supported_locales)

  def update(assigns, socket) do
    socket =
      socket
      |> assign(assigns)
      |> assign_new(:current_path, fn -> assigns[:current_path] || "/" end)
      |> assign_new(:user_locale, fn -> assigns[:user_locale] || "en" end)

    {:ok, socket}
  end

  def render(assigns) do
    ~H"""
    <nav role="banner" class="flex items-center justify-between p-md">
      <.link
        navigate={Routes.home_path(@socket, :index, @user_locale)}
        aria-label={gettext("%{app_name} home", app_name: app_name())}
      >
        <.typography tag="span" size="1xl" font="cardinal">
          {app_name()}
        </.typography>
      </.link>
      <div class="flex flex-wrap items-center gap-md justify-end">
        <.language_switcher
          current_path={@current_path}
          user_locale={@user_locale}
        />
      </div>
    </nav>
    """
  end

  @doc """
  The links that change the language. The chat header shows them too.
  """
  attr :current_path, :string, required: true
  attr :user_locale, :string, required: true

  def language_switcher(assigns) do
    assigns = assign(assigns, :locales, @supported_locales)

    ~H"""
    <nav aria-label={gettext("Language switcher")}>
      <ul class="flex gap-md">
        <li :for={locale <- @locales}>
          <.link
            href={build_localized_path(@current_path, locale)}
            aria-current={if @user_locale == locale, do: "page", else: "false"}
          >
            <.typography
              tag="span"
              size="1xs"
              color={if @user_locale == locale, do: "main", else: "deemphasized"}
            >
              {String.upcase(locale)}
            </.typography>
          </.link>
        </li>
      </ul>
    </nav>
    """
  end

  defp build_localized_path(current_path, locale) do
    base_path = FamichatWeb.Layouts.remove_locale_from_path(current_path)

    if base_path == "/" do
      "/#{locale}"
    else
      "/#{locale}#{base_path}"
    end
  end
end
