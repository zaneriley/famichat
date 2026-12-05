defmodule FamichatWeb.FallbackController do
  @moduledoc """
  The router's catch-all routes: 404 as JSON for the API, and the 404 page
  for everything else.
  """
  use FamichatWeb, :controller

  def not_found(conn, _params) do
    conn
    |> put_status(:not_found)
    |> json(%{error: %{code: "not_found"}})
  end

  def not_found_html(conn, _params) do
    locale = infer_locale(conn)
    Gettext.put_locale(FamichatWeb.Gettext, locale)

    conn
    |> assign(:user_locale, locale)
    |> put_status(:not_found)
    |> put_layout(false)
    |> put_view(FamichatWeb.ErrorHTML)
    |> render("404.html")
  end

  defp infer_locale(conn) do
    case conn.path_info do
      [maybe_locale | _rest] ->
        supported = FamichatWeb.Plugs.LocaleRedirection.supported_locales()

        if maybe_locale in supported,
          do: maybe_locale,
          else: fallback_locale(conn)

      _ ->
        fallback_locale(conn)
    end
  end

  defp fallback_locale(conn) do
    FamichatWeb.Plugs.SetLocale.extract_preferred_locale(conn)
  end
end
