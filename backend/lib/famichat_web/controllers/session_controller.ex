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
  alias FamichatWeb.LogReason
  alias FamichatWeb.SessionKeys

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
    access_token = get_session(conn, SessionKeys.access_token())
    refresh_token = get_session(conn, SessionKeys.refresh_token())

    # `{:error, :not_found}` means there was no live session to end (it was
    # ended or the device was removed already). The cookie is cleared anyway.
    case end_session(device_id, access_token, refresh_token) do
      {:error, reason} ->
        Logger.debug(
          "[SessionController.delete] No session ended: #{LogReason.tag(reason)}"
        )

      _ ->
        :ok
    end

    conn
    |> clear_session()
    |> redirect(to: "/#{locale}/login")
  end

  # The access token lives 15 minutes, so it has often expired by the time a
  # person signs out. The refresh token of the same session is then the
  # proof that this browser owns the session.
  defp end_session(device_id, access_token, refresh_token)
       when is_binary(device_id) do
    with true <- is_binary(access_token),
         {:ok, %{user_id: user_id, device_id: ^device_id}} <-
           Sessions.verify_access_token(access_token) do
      Sessions.end_session(user_id, device_id)
    else
      _ -> Sessions.end_session_with_refresh_token(device_id, refresh_token)
    end
  end

  defp end_session(_device_id, _access_token, _refresh_token), do: :no_session
end
