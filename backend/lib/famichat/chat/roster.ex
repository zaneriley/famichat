defmodule Famichat.Chat.Roster do
  @moduledoc """
  The roster of a conversation: the devices that should be in its MLS group
  (ADR 013).

  The roster is every device that is not revoked and has uploaded an MLS
  credential, of every current member of the conversation. It is computed from
  memberships and devices each time. It is not stored. Its version,
  `conversations.roster_version`, is stored: a number that only goes up, which
  database triggers raise with each change to the roster.

  A difference between the roster and the MLS group is a gap. The server does
  not close a gap and does not push a task to close it: a member client reads
  the roster and closes the gap with a commit.
  """
  import Ecto.Query

  alias Famichat.Accounts.UserDevice
  alias Famichat.Chat.{Conversation, Membership}
  alias Famichat.Repo

  @typedoc "One device of the roster. `device_id` is `user_devices.device_id`."
  @type entry :: %{device_id: String.t(), user_id: Ecto.UUID.t()}

  @doc """
  Returns the roster of `conversation`, ordered by user and device.
  """
  @spec devices(Conversation.t()) :: [entry()]
  def devices(%Conversation{} = conversation) do
    conversation
    |> roster_query()
    |> order_by([u, device: d], asc: u.id, asc: d.device_id)
    |> select([u, device: d], %{device_id: d.device_id, user_id: u.id})
    |> Repo.all()
  end

  @doc "Public keys and optional signed approvals, indexed by roster device id."
  @spec proofs(Conversation.t()) :: %{String.t() => map()}
  def proofs(%Conversation{} = conversation) do
    conversation
    |> roster_query()
    |> select([device: d], {d.device_id, d.mls_signature_key, d.mls_approval})
    |> Repo.all()
    |> Map.new(fn {id, key, approval} ->
      {id, %{signature_key: Base.encode64(key), approval: approval}}
    end)
  end

  # The one definition of the roster. The triggers of migration
  # 20261202100000 bump `conversations.roster_version` on every change to it.
  defp roster_query(conversation) do
    conversation
    |> Membership.members()
    |> join(:inner, [u], d in UserDevice, on: d.user_id == u.id, as: :device)
    |> where(
      [device: d],
      is_nil(d.revoked_at) and not is_nil(d.mls_credential)
    )
  end

  @doc """
  Returns the MLS signature keys of the roster devices of `conversation`.
  """
  @spec signature_keys(Conversation.t()) :: MapSet.t(binary())
  def signature_keys(%Conversation{} = conversation) do
    conversation
    |> roster_query()
    |> where([device: d], not is_nil(d.mls_signature_key))
    |> select([device: d], d.mls_signature_key)
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  Returns the device `device_id` of `user_id` when it may act as a client:
  it exists, it belongs to that user, and it is not revoked.
  """
  @spec active_device(Ecto.UUID.t(), String.t()) ::
          {:ok, UserDevice.t()} | {:error, :device_not_active}
  def active_device(user_id, device_id)
      when is_binary(user_id) and is_binary(device_id) do
    case Repo.get_by(UserDevice, device_id: device_id, user_id: user_id) do
      %UserDevice{revoked_at: nil} = device -> {:ok, device}
      _ -> {:error, :device_not_active}
    end
  end

  def active_device(_user_id, _device_id), do: {:error, :device_not_active}

  @doc """
  Returns whether the device has uploaded its MLS credential.
  """
  @spec enrolled?(UserDevice.t()) :: boolean()
  def enrolled?(%UserDevice{mls_credential: credential}),
    do: is_binary(credential)
end
