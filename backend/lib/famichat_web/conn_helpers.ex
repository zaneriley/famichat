defmodule FamichatWeb.ConnHelpers do
  @moduledoc """
  Shared connection helpers for web controllers and plugs.
  """

  import Plug.Conn

  alias FamichatWeb.SessionKeys

  # A non-authorizing tag for grouping tabs and drafts by login, including
  # cookies issued before live_socket_id was introduced. Never send the
  # socket topic, cookie or refresh credential to the client script.
  @spec login_tag(map()) :: String.t() | nil
  def login_tag(%{"login_tag" => tag}) when is_binary(tag), do: tag

  def login_tag(session) do
    case session["live_socket_id"] || session["refresh_token"] do
      value when is_binary(value) ->
        :crypto.hash(:sha256, "chat-login:" <> value)
        |> Base.url_encode64(padding: false)

      _ ->
        nil
    end
  end

  @spec put_session_from_issued(Plug.Conn.t(), %{
          access_token: String.t(),
          refresh_token: String.t(),
          device_id: String.t()
        }) :: Plug.Conn.t()
  def put_session_from_issued(
        conn,
        %{
          access_token: access_token,
          refresh_token: refresh_token,
          device_id: device_id
        }
      ) do
    conn
    |> put_session(SessionKeys.access_token(), access_token)
    |> put_session(SessionKeys.refresh_token(), refresh_token)
    |> put_session(SessionKeys.device_id(), device_id)
  end
end
