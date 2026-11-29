defmodule FamichatWeb.UserSocket do
  use Phoenix.Socket
  require Logger

  alias Famichat.Auth.Sessions
  alias FamichatWeb.LogReason

  # Update channel pattern to support conversation-type-aware topic formats
  # Format: message:<type>:<id> where type is one of: self, direct, group, family
  channel "message:*", FamichatWeb.MessageChannel

  # Socket params are passed from the client and can
  # be used to verify and authenticate a user. After
  # verification, you can put default assigns into
  # the socket that will be set for all channels, ie
  #
  #     {:ok, assign(socket, :user_id, verified_user_id)}
  #
  # To deny connection, return `:error`.
  #
  # See `Phoenix.Token` documentation for examples in
  # performing token verification on connect.
  #
  # Two ways to authenticate:
  #
  #   * `token` param: a channel bootstrap token. The LiveView issues it. It
  #     is short-lived and bound to one LiveView socket, so it can be in the
  #     websocket URL.
  #   * `x-famichat-access-token` request header: an access token, for
  #     clients that are not a browser (scripts, QA tools).
  #
  # An access token in the URL is refused, because URLs get into proxy and
  # server logs.
  @access_token_header "x-famichat-access-token"

  @impl true
  def connect(params, socket, connect_info) do
    case verify(params, access_token_from_headers(connect_info)) do
      {:ok, %{user_id: user_id, device_id: device_id}} ->
        Logger.debug(
          "User connected with user_id=#{user_id} device_id=#{device_id}"
        )

        {:ok,
         socket |> assign(:user_id, user_id) |> assign(:device_id, device_id)}

      {:error, reason} ->
        Logger.warning(
          "User connection failed due to invalid token: #{LogReason.tag(reason)}"
        )

        {:error, %{reason: "invalid_token"}}
    end
  end

  defp verify(_params, access_token) when is_binary(access_token),
    do: Sessions.verify_access_token(access_token)

  defp verify(%{"token" => channel_token}, nil) when is_binary(channel_token),
    do: Sessions.verify_channel_token(channel_token)

  defp verify(_params, nil), do: {:error, :missing_token}

  defp access_token_from_headers(connect_info) do
    connect_info
    |> Map.get(:x_headers, [])
    |> List.keyfind(@access_token_header, 0)
    |> case do
      {_, token} when token != "" -> token
      _ -> nil
    end
  end

  # Socket id's are topics that allow you to identify all sockets for a given user:
  #
  #     def id(socket), do: "user_socket:#{socket.assigns.user_id}"
  #
  # Would allow you to broadcast a "disconnect" event and terminate
  # all active sockets and channels for a given user:
  #
  #     FamichatWeb.Endpoint.broadcast("user_socket:#{user.id}", "disconnect", %{})
  #
  # Returning `nil` makes this socket anonymous.
  @impl true
  def id(socket), do: "user_socket:#{socket.assigns.user_id}"
end
