defmodule FamichatWeb.Plugs.EnrollmentBinding do
  @moduledoc """
  Gives the browser a random enrollment binding in its session cookie.

  The sign-up LiveViews (`SetupLive`, `FamilySetupLive`, `InviteLive`) store a
  hash of this value on the user they create or the invite they consume.
  Later, only a browser whose session holds the same value may resume that
  sign-up (the passkey step, the invite's username step, or, for the first-run
  admin, the first-invite step). This stops a stranger who opens `/setup` or a
  forwarded setup or invite link from taking over a sign-up that someone else
  started.

  The value is created once per session and then kept, so a reload or a
  LiveView reconnect in the same browser still matches.
  """

  @behaviour Plug

  import Plug.Conn

  alias FamichatWeb.SessionKeys

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case get_session(conn, SessionKeys.enrollment_binding()) do
      value when is_binary(value) and value != "" ->
        conn

      _ ->
        put_session(
          conn,
          SessionKeys.enrollment_binding(),
          Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
        )
    end
  end

  @doc "Reads the binding from a LiveView session map (string keys)."
  @spec from_session(map()) :: String.t() | nil
  def from_session(session) when is_map(session) do
    case session[Atom.to_string(SessionKeys.enrollment_binding())] do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end
end
