defmodule Famichat.Notifications do
  @moduledoc """
  Recipient policy for one notification attempt (ADR 016). Chat owns
  conversation access. Sessions owns device access. No sender input can
  grant either. Subscription storage and provider delivery are not wired.
  """
  use Boundary,
    top_level?: true,
    deps: [Famichat, Famichat.Auth.Sessions, Famichat.Chat],
    exports: []

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.Membership
  alias Famichat.Repo

  @type target :: %{
          chat: Ecto.UUID.t(),
          seq: pos_integer(),
          person: Ecto.UUID.t(),
          device: String.t(),
          opted_in: boolean(),
          online_here: boolean(),
          expires_at: DateTime.t()
        }

  @doc """
  Consume one previously admitted opportunity and recheck it before handoff.

  The internal store callback must atomically take the unique pending row
  for an original eligible append and read the current subscription and
  activity. Hold both stable until commit. Return nil if another worker
  won. The callback must never send.
  A suppression consumes the row too. Rollback leaves it available.

  Only a committed handoff permits a provider attempt. A crash after
  commit may lose that attempt. Never retry an uncertain handoff.
  """
  @spec claim((-> target() | nil)) ::
          {:ok, :silent | {:handoff, String.t()}} | {:error, term()}
  def claim(take) when is_function(take, 0) do
    if Repo.in_transaction?() do
      {:error, :nested_transaction}
    else
      Repo.transaction(fn -> decide(take.()) end)
    end
  end

  defp decide(%{opted_in: true, online_here: false} = target) do
    %{person: person, device: device, chat: chat, seq: seq} = target

    # A locked mute can only lapse. Check it first, then check trust
    # and expiry after any wait for the chat or device locks.
    if Membership.alertable?(chat, person, seq) and
         Sessions.lock_active_device?(person, device) and
         DateTime.after?(target.expires_at, DateTime.utc_now()) do
      {:handoff, device}
    else
      :silent
    end
  end

  defp decide(_), do: :silent
end
