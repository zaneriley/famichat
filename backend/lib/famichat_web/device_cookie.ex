defmodule FamichatWeb.DeviceCookie do
  @moduledoc """
  The long-lived cookie that gives one browser profile a stable device id
  for each person who signs in on it.

  The cookie holds a short list of `{user_id, device_id}` pairs, newest
  first. The server signs it, so a browser cannot choose or change a device
  id. JavaScript cannot read it. Sign-out leaves it alone: the next sign-in
  of the same person in the same browser gets the same device id.

  The cookie only remembers. `Famichat.Auth.Sessions.start_session_for_browser/4`
  decides whether a remembered id may be used again (the device must exist,
  belong to that person, and not be revoked).
  """

  import Plug.Conn

  @cookie "_famichat_devices"
  @max_entries 8
  # Browsers cap a cookie lifetime at about 400 days. Each sign-in writes the
  # cookie again, so it lasts as long as the browser is used.
  @max_age 400 * 24 * 60 * 60

  @doc "The cookie name."
  @spec name() :: String.t()
  def name, do: @cookie

  @doc "The largest number of people one browser remembers a device id for."
  @spec max_entries() :: pos_integer()
  def max_entries, do: @max_entries

  @doc """
  Returns the device id this browser holds for `user_id`, or `nil`.

  A missing, expired, tampered or malformed cookie gives `nil`.
  """
  @spec device_id_for(Plug.Conn.t(), Ecto.UUID.t()) :: String.t() | nil
  def device_id_for(%Plug.Conn{} = conn, user_id) when is_binary(user_id) do
    conn
    |> entries()
    |> List.keyfind(user_id, 0)
    |> case do
      {^user_id, device_id} -> device_id
      nil -> nil
    end
  end

  @doc """
  Records `device_id` as the device of `user_id` in this browser.

  The pair moves to the front. Pairs of other people are kept, up to
  `max_entries/0`; the oldest are dropped.
  """
  @spec remember(Plug.Conn.t(), Ecto.UUID.t(), String.t()) :: Plug.Conn.t()
  def remember(%Plug.Conn{} = conn, user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    kept = conn |> entries() |> List.keydelete(user_id, 0)
    updated = Enum.take([{user_id, device_id} | kept], @max_entries)

    put_resp_cookie(conn, @cookie, updated,
      sign: true,
      max_age: @max_age,
      http_only: true,
      same_site: "Lax",
      # Same rule as the session cookie in `FamichatWeb.Endpoint`.
      secure: true
    )
  end

  defp entries(conn) do
    conn = fetch_cookies(conn, signed: [@cookie])

    case conn.cookies do
      %{@cookie => value} when is_list(value) ->
        if Enum.all?(value, &valid_entry?/1), do: value, else: []

      _ ->
        []
    end
  end

  defp valid_entry?({user_id, device_id}),
    do: uuid?(user_id) and uuid?(device_id)

  defp valid_entry?(_), do: false

  defp uuid?(value) when is_binary(value),
    do: match?({:ok, _}, Ecto.UUID.cast(value))

  defp uuid?(_), do: false
end
