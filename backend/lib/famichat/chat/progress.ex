defmodule Famichat.Chat.Progress do
  @moduledoc """
  Private reading is shared by a person's devices. Delivery belongs to one
  device and can never be inferred from reading. ADR 016.

  The server checks a bounded prefix of application rows visible to this
  member. Only the device can attest to presentation or durable storage.
  Group commits between applications are covered by opening the later
  application. A trailing commit alone cannot advance either position.
  """

  import Ecto.Query

  alias Famichat.Auth.Sessions
  alias Famichat.Chat
  alias Famichat.Chat.ConversationMember
  alias Famichat.Chat.Message
  alias Famichat.Repo

  @batch 64

  @spec topic(binary(), binary()) :: String.t()
  def topic(chat, person), do: "progress:#{chat}:#{person}"

  @spec sync(binary(), binary(), binary(), map()) ::
          {:ok, map()} | {:error, term()}
  def sync(chat, person, device, payload) do
    with {:ok, {snapshot, changed}} <-
           Repo.transaction(fn ->
             synchronize(chat, person, device, payload)
           end) do
      if changed do
        Phoenix.PubSub.broadcast_from(
          Famichat.PubSub,
          self(),
          topic(chat, person),
          :progress_changed
        )
      end

      {:ok, snapshot}
    end
  end

  defp synchronize(chat, person, device, payload) do
    joined =
      Repo.one(
        from m in ConversationMember,
          where: m.conversation_id == ^chat and m.user_id == ^person,
          select: m.joined_seq,
          lock: "FOR UPDATE"
      )

    if is_nil(joined) or not Sessions.lock_active_device?(person, device),
      do: Repo.rollback(:not_found)

    read = Chat.read_position(person, chat)
    delivered = delivered_position(chat, device)

    rows =
      from m in Message,
        where:
          m.conversation_id == ^chat and m.message_seq >= ^joined and
            m.kind == :application,
        order_by: m.message_seq,
        select: m.message_seq,
        limit: @batch

    incoming = from m in rows, where: m.sender_id != ^person
    {next_read, unread} = reading(incoming, rows, read, payload)
    {next_delivery, pending} = prefix(rows, delivered, payload["delivered"])

    if next_read > read, do: save_read(person, chat, next_read)

    if next_delivery > delivered,
      do: save_delivery(person, chat, device, next_delivery)

    {%{
       read: next_read,
       delivered: next_delivery,
       incoming: unread,
       pending: pending
     }, next_read > read}
  end

  defp save_read(person, chat, next_read) do
    # lexicon:allow read_cursor existing persistence function
    case Chat.advance_read_cursor(person, chat, next_read) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp save_delivery(person, chat, device, next_delivery) do
    Repo.insert_all(
      "device_deliveries",
      [
        %{
          conversation_id: Ecto.UUID.dump!(chat),
          user_id: Ecto.UUID.dump!(person),
          device_id: device,
          delivered_seq: next_delivery
        }
      ],
      on_conflict: {:replace, [:delivered_seq]},
      conflict_target: [:conversation_id, :device_id]
    )
  end

  # An explicit action may cross gaps, but must name an existing entry
  # in this membership interval. Never take a later concurrent arrival.
  defp reading(query, rows, position, %{"mark" => seq})
       when is_integer(seq) and seq > position and seq <= 9_007_199_254_740_991 do
    next =
      if Repo.exists?(from m in rows, where: m.message_seq == ^seq),
        do: seq,
        else: position

    {next, after_position(query, next)}
  end

  defp reading(query, _, position, payload),
    do: prefix(query, position, payload["read"])

  # A stale tab, erasure or gap results in a fresh window. Never infer a
  # missing row from a later confirmation or from a client's claimed maximum.
  defp prefix(query, position, claimed) do
    window = after_position(query, position)

    if is_list(claimed) and claimed != [] and length(claimed) <= @batch and
         List.starts_with?(window, claimed) do
      last = List.last(claimed)
      {last, after_position(query, last)}
    else
      {position, window}
    end
  end

  defp after_position(query, seq),
    do: Repo.all(from m in query, where: m.message_seq > ^seq)

  defp delivered_position(chat, device) do
    id = Ecto.UUID.dump!(chat)

    Repo.one(
      from d in "device_deliveries",
        where: d.conversation_id == ^id and d.device_id == ^device,
        select: d.delivered_seq
    ) || 0
  end
end
