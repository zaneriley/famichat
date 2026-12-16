defmodule FamichatWeb.SessionController do
  @moduledoc """
  Handles browser session lifecycle operations that require a Plug pipeline.

  LiveView cannot call clear_session/1 directly. Any action that must write
  or clear the Plug session cookie must go through a controller action so it
  runs inside the Plug pipeline.
  """

  use FamichatWeb, :controller
  require Logger

  alias Famichat.Auth.Sessions
  alias FamichatWeb.ConnHelpers
  alias FamichatWeb.LogReason
  alias FamichatWeb.SessionKeys

  # A waiting tab makes this request with the browser's *current* cookie.
  # It can use the winner's new access token without rotating again.
  @spec resume(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def resume(conn, params) do
    conn = put_resp_header(conn, "cache-control", "no-store")
    session = get_session(conn)
    tag = ConnHelpers.login_tag(session)

    cond do
      is_nil(tag) or params["login"] != tag ->
        unchanged(conn, 401)

      match?({:ok, _}, Sessions.verify_access_token(session["access_token"])) ->
        unchanged(conn, 204)

      params["check"] == "only" ->
        unchanged(conn, 409)

      Sessions.can_resume?(session["device_id"], session["refresh_token"]) ->
        rotate(conn, session, tag)

      true ->
        unchanged(conn, 401)
    end
  end

  # Even a plug writing the same IP can cause Set-Cookie. A late probe
  # must never overwrite the winning tab's cookie with its old snapshot.
  defp unchanged(conn, status) do
    conn
    |> configure_session(ignore: true)
    |> send_resp(status, "")
  end

  defp rotate(conn, session, tag) do
    case Sessions.refresh_session(
           session["device_id"],
           session["refresh_token"]
         ) do
      {:ok, tokens} ->
        conn
        |> put_session(:login_tag, tag)
        |> ConnHelpers.put_session_from_issued(tokens)
        |> send_resp(204, "")

      {:error, {:rate_limited, _}} ->
        unchanged(conn, 429)

      {:error, _} ->
        unchanged(conn, 401)
    end
  end

  @doc """
  Ends the session on this device, clears all session data, then redirects
  to the login page.

  Sign-out keeps the device: the device row is not revoked and the device
  cookie (`FamichatWeb.DeviceCookie`) is left alone, so the next sign-in of
  the same person in this browser gets the same device id. The access and
  refresh tokens of the ended session stop working. Only an explicit device
  removal revokes a device.

  Called via GET /:locale/logout from a LiveView redirect. GET is used
  because Phoenix.LiveView.redirect/2 only generates GET navigations.
  """
  def delete(conn, %{"locale" => locale}) do
    device_id = get_session(conn, SessionKeys.device_id())
    refresh_token = get_session(conn, SessionKeys.refresh_token())

    # `{:error, :not_found}` means there was no live session to end (it was
    # ended or the device was removed already). The cookie is cleared anyway.
    case Sessions.end_session_with_refresh_token(device_id, refresh_token) do
      {:error, reason} ->
        Logger.debug(
          "[SessionController.delete] No session ended: #{LogReason.tag(reason)}"
        )

      _ ->
        :ok
    end

    if topic = get_session(conn, :live_socket_id) do
      FamichatWeb.Endpoint.broadcast(topic, "disconnect", %{})
    end

    conn
    |> clear_session()
    |> redirect(to: "/#{locale}/login")
  end
end
