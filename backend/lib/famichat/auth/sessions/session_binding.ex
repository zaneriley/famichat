defmodule Famichat.Auth.Sessions.SessionBinding do
  @moduledoc false

  # The "sid" claim of an access token or a channel token. It is derived
  # from the hash of the refresh token of the session that issued the token.
  # The claim does not reveal the hash, and the hash does not reveal the
  # refresh token.

  @context "famichat:session-binding:v1:"

  @spec from_refresh_hash(binary()) :: String.t()
  def from_refresh_hash(refresh_hash) when is_binary(refresh_hash) do
    :crypto.hash(:sha256, @context <> refresh_hash)
    |> binary_part(0, 16)
    |> Base.url_encode64(padding: false)
  end

  @spec matches?(binary() | nil, String.t()) :: boolean()
  def matches?(refresh_hash, sid)
      when is_binary(refresh_hash) and is_binary(sid),
      do: Plug.Crypto.secure_compare(from_refresh_hash(refresh_hash), sid)

  def matches?(_refresh_hash, _sid), do: false
end
