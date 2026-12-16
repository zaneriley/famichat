defmodule FamichatWeb.FamilyContextController do
  @moduledoc """
  Handles family context switching via form POST.

  LiveView cannot write to the Plug session after mount, so family switching
  is handled by this controller. It validates the switch, updates both the
  session cookie and the DB column, then redirects back to HomeLive.
  """
  use FamichatWeb, :controller

  alias Famichat.Auth.Identity
  alias Famichat.Auth.Onboarding
  alias Famichat.Auth.Sessions
  alias FamichatWeb.SessionKeys

  @spec join(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def join(conn, params) do
    # Bind this confirmation to the account shown when the form was rendered.
    # Never take the acting user, family or role from form fields.
    with {:ok, user_id} <- extract_user_id(conn),
         {:ok, %{family_id: id}} <- confirm(user_id, params) do
      Phoenix.PubSub.broadcast(Famichat.PubSub, "family:#{id}:member_joined", %{
        event: "member_joined"
      })

      conn
      |> put_session(SessionKeys.active_family_id(), id)
      |> redirect(to: home_path(conn) <> "?chat=family")
    else
      {:error, :already_member} ->
        conn
        |> put_flash(:info, gettext("You already belong to this family."))
        |> redirect(to: home_path(conn))

      _ ->
        conn
        |> put_flash(
          :error,
          gettext("Couldn’t join this family. Sign in and reopen the link.")
        )
        |> redirect(to: home_path(conn))
    end
  end

  defp confirm(id, %{
         "account_id" => id,
         "kind" => kind,
         "token" => token,
         "username" => name
       })
       when is_binary(token) and is_binary(name) do
    case kind do
      "setup" -> Onboarding.join_family(:family_setup, token, id, name)
      "invite" -> Onboarding.join_family(:invite_registration, token, id, name)
      _ -> {:error, :invalid}
    end
  end

  defp confirm(_, _), do: {:error, :invalid}

  def switch(conn, %{"family_id" => family_id}) do
    with {:ok, user_id} <- extract_user_id(conn),
         {:ok, family_id} <- Ecto.UUID.cast(family_id),
         {:ok, _user} <- Identity.set_last_active_family(user_id, family_id) do
      conn
      |> put_session(SessionKeys.active_family_id(), family_id)
      |> redirect(to: home_path(conn) <> "?chat=family")
    else
      {:error, :not_authenticated} ->
        conn
        |> redirect(to: login_path(conn))

      {:error, :not_a_member} ->
        conn
        |> put_flash(
          :error,
          gettext("That family space is no longer available to you.")
        )
        |> redirect(to: home_path(conn))

      :error ->
        conn
        |> put_flash(:error, gettext("That family space could not be found."))
        |> redirect(to: home_path(conn))

      {:error, _reason} ->
        conn
        |> put_flash(:error, gettext("Something went wrong. Try refreshing."))
        |> redirect(to: home_path(conn))
    end
  end

  def switch(conn, _params) do
    conn
    |> put_flash(:error, gettext("Something went wrong. Try refreshing."))
    |> redirect(to: home_path(conn))
  end

  defp extract_user_id(conn) do
    token = get_session(conn, SessionKeys.access_token())

    case Sessions.verify_access_token(token) do
      {:ok, %{user_id: user_id}} -> {:ok, user_id}
      _ -> {:error, :not_authenticated}
    end
  end

  defp locale(conn) do
    conn.assigns[:user_locale] || conn.params["locale"] || "en"
  end

  defp home_path(conn), do: "/#{locale(conn)}/"
  defp login_path(conn), do: "/#{locale(conn)}/login"
end
