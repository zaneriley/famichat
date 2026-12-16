defmodule Famichat.Chat.Blobs do
  @moduledoc """
  Blobs: the encrypted bytes of attachments (ATT-01, ATT-02, ATT-04, RET-03).

  A device seals a file in the client core (`seal.rs`), then:

    1. `create/4` makes a blob of the sealed size in a conversation;
    2. `put_segment/5` writes each segment, once;
    3. the device's next application message names the blob, and
       `ConversationLog.append/3` calls `tie/3` in the same transaction.
       A follow (ATT-10) brings the display copy or the file after its
       message: its blobs tie to that message, not to the follow. The tie
       can come before every segment is there (video loop V3): the device
       goes on writing the missing segments after it;
    4. members download with `segment/3`, which waits for a segment that is
       still to come, so the receiver downloads while the sender uploads.

  The rules live in the database (migration 20261214100000) and in the design
  model verification/blobs/tla/Blobs.tla:

    * a blob is tied once, to an application message of its own conversation
      and device, complete or not (TieOwn); only its device writes its
      segments, each once;
    * erasing the entry erases the blob (EraseBlob, RET-03), and so
      unsend of a photo erases the blobs its follows brought (TieTarget);
    * a follow ties only to a message of the same device; a follow of an
      unsent message ties nothing, and the sweep takes its blobs
      (FollowCheck);
    * `sweep/1` deletes only blobs that no entry names, or that are still
      not complete, after 24 hours (SweepLoose);
    * a download needs a tie to an entry that the person may read: a member,
      joined at or before it (ReadTied, ReadJoin, MEM-06). Any other request
      gets `:not_found`, the same as a blob that does not exist;
    * a family keeps at most `family_limit` sealed bytes at one time (Limit).
  """
  import Ecto.Query

  alias Famichat.Chat.{Blob, Membership, Message, Roster}
  alias Famichat.Repo

  # One sealed segment: 1 MiB of the padded file and its 16-byte tag
  # (famichat_mls_core/src/blob.rs). The migration has the same number.
  @segment 1_048_592
  @tag_bytes 16
  @loose_hours 24
  # How long a download waits for a segment that its device has not written
  # yet (the client asks again after it).
  @wait_ms 15_000

  @doc "The bytes of every segment but the last."
  @spec segment_bytes() :: pos_integer()
  def segment_bytes, do: @segment

  @doc """
  The largest sealed size accepted: a file of `max_file_bytes` (Z's choice,
  default 500 MB, the limit of a movie; the page takes other files up to
  100 MB, and the server cannot tell them apart) after padding (at most 1/8
  more) and a tag per segment.
  """
  @spec max_size() :: pos_integer()
  def max_size do
    padded = config(:max_file_bytes) + div(config(:max_file_bytes), 8)
    padded + @tag_bytes * (div(padded, @segment - @tag_bytes) + 1)
  end

  @doc """
  Makes a blob of `size` sealed bytes in a conversation of the person, for
  their device. Refused: `:not_found` (not a member, or not an active
  device), `{:too_large, max}`, `{:over_limit, limit}` (the family has too
  many bytes kept, ATT-04).
  """
  @spec create(Ecto.UUID.t(), String.t(), term(), term()) ::
          {:ok, Blob.t()}
          | {:error, :not_found | {:too_large, pos_integer()}}
          | {:error, {:over_limit, pos_integer()} | {:invalid, :size}}
  def create(user_id, device_id, conversation_id, size) do
    with :ok <- valid_size(size),
         {:ok, _device} <- active(user_id, device_id),
         {:ok, conversation} <- Membership.fetch(conversation_id, user_id) do
      Repo.transaction(fn -> reserve(conversation, device_id, size) end)
    end
  end

  @doc """
  Writes segment `n` of a blob made by this device. A repeat of the same
  bytes is `:ok`. A blob already tied to its message still takes its
  missing segments (video loop V3). Refused: `:not_found` (not this device's blob, or no
  such blob), `:conflict` (other bytes are already there), `:invalid` (no such segment number, or the
  wrong length for it).
  """
  @spec put_segment(Ecto.UUID.t(), String.t(), term(), term(), binary()) ::
          :ok | {:error, :not_found | :conflict | :invalid}
  def put_segment(user_id, device_id, blob_id, n, bytes)
      when is_binary(bytes) do
    with {:ok, n} <- segment_number(n),
         {:ok, _device} <- active(user_id, device_id),
         %Blob{} = blob <- own_blob(blob_id, device_id) do
      case stored_segment(blob.id, n) do
        ^bytes ->
          :ok

        nil ->
          write_new(blob.id, n, bytes)

        _other ->
          {:error, :conflict}
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Segment `n` of a blob, for a person who may read the entry that names it.
  A segment that its device has not written yet is waited for, at most
  `wait` ms. Anything else is `:not_found`.
  """
  @spec segment(Ecto.UUID.t(), term(), term(), non_neg_integer()) ::
          {:ok, binary()} | {:error, :not_found}
  def segment(user_id, blob_id, n, wait \\ @wait_ms) do
    with {:ok, n} <- segment_number(n),
         {:ok, blob_id} <- Ecto.UUID.cast(blob_id),
         %Blob{message_id: message_id} = blob when is_binary(message_id) <-
           Repo.get(Blob, blob_id),
         true <- n < segment_count(blob.size),
         true <- reads?(blob, user_id),
         bytes when is_binary(bytes) <- stored_or_wait(blob.id, n, wait) do
      {:ok, bytes}
    else
      _ -> {:error, :not_found}
    end
  end

  # Listens before it reads again, so a segment written between the two is
  # not missed.
  defp stored_or_wait(blob_id, n, wait) do
    case stored_segment(blob_id, n) do
      nil when wait > 0 ->
        topic = topic(blob_id)
        Phoenix.PubSub.subscribe(Famichat.PubSub, topic)

        try do
          stored_segment(blob_id, n) ||
            receive do
              {:blob_segment, ^blob_id, ^n} -> stored_segment(blob_id, n)
            after
              wait -> nil
            end
        after
          Phoenix.PubSub.unsubscribe(Famichat.PubSub, topic)
        end

      found ->
        found
    end
  end

  defp topic(blob_id), do: "blob_segments:" <> blob_id

  # Writes a segment, then wakes the downloads that wait for it.
  defp write_new(blob_id, n, bytes) do
    with :ok <- insert_segment(blob_id, n, bytes) do
      Phoenix.PubSub.broadcast(
        Famichat.PubSub,
        topic(blob_id),
        {:blob_segment, blob_id, n}
      )
    end
  end

  defp segment_count(size), do: div(size + @segment - 1, @segment)

  @doc """
  Ties blobs to a just inserted application message (step 3), or, when
  `follows` is a client message id, to that earlier message: an
  application message of the same device in the same conversation. When
  that message was unsent, the follow ties nothing. Call it
  in the transaction of the insert. Each blob must be this message's device's,
  in its conversation and not named before; at most two blobs per post and
  18 per message (an attachment's file, its display copy and 16 more pieces
  of a movie's display copy), each once. Otherwise
  `{:error, {:invalid, :blob_ids, :rejected}}`, and the caller rolls back.
  """
  @spec tie(Message.t(), [Ecto.UUID.t()], Ecto.UUID.t() | nil) ::
          :ok | {:error, {:invalid, :blob_ids, atom()}}
  def tie(message, blob_ids, nil), do: tie(message, blob_ids)

  def tie(%Message{kind: :application} = follow, [_ | _] = blob_ids, follows) do
    with {:ok, id} <- Ecto.UUID.cast(follows),
         %Message{} = message <-
           Repo.one(
             from m in Message,
               where:
                 m.conversation_id == ^follow.conversation_id and
                   m.client_message_id == ^id and m.id != ^follow.id
           ) do
      followed(message, follow, blob_ids)
    else
      _ -> {:error, {:invalid, :blob_ids, :rejected}}
    end
  end

  def tie(_follow, _blob_ids, _follows),
    do: {:error, {:invalid, :blob_ids, :rejected}}

  defp tie(_message, []), do: :ok

  defp tie(%Message{kind: :application} = message, blob_ids)
       when length(blob_ids) in 1..2 do
    with {:ok, ids} <- distinct_uuids(blob_ids) do
      Enum.reduce_while(ids, :ok, fn id, :ok -> tie_next(message, id) end)
    end
  end

  defp tie(_message, _blob_ids), do: {:error, {:invalid, :blob_ids, :rejected}}

  # The followed message is the device's own: tie to it. It was unsent (a
  # tombstone keeps only its id): keep the follow but tie nothing, so the
  # sender's outbox goes on and the sweep takes the blobs (FollowCheck).
  defp followed(%Message{kind: :application} = message, follow, blob_ids)
       when message.sender_device_id == follow.sender_device_id,
       do: tie(message, blob_ids)

  defp followed(%Message{kind: :tombstone}, _follow, _blob_ids), do: :ok

  defp followed(_message, _follow, _blob_ids),
    do: {:error, {:invalid, :blob_ids, :rejected}}

  @doc """
  Deletes the blobs that no entry names, or that are still not complete,
  made before `now` minus 24 hours (ATT-04). Returns how many.
  """
  @spec sweep(DateTime.t()) :: non_neg_integer()
  def sweep(now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@loose_hours, :hour)

    {count, _} =
      Repo.delete_all(
        from b in Blob,
          where:
            b.inserted_at < ^cutoff and
              (is_nil(b.message_id) or
                 fragment(
                   "(SELECT count(*) FROM blob_segments s WHERE s.blob_id = ?) < blob_segment_count(?)",
                   b.id,
                   b.size
                 ))
      )

    count
  end

  # -- helpers ----------------------------------------------------------------

  # In a transaction: holds the family row, so two creates cannot pass the
  # limit together, then adds the blob if the family stays in its limit.
  defp reserve(conversation, device_id, size) do
    Repo.one!(
      from f in "families",
        where: f.id == type(^conversation.family_id, :binary_id),
        select: f.id,
        lock: "FOR UPDATE"
    )

    kept =
      Repo.one(
        from b in Blob,
          where: b.family_id == ^conversation.family_id,
          select: type(coalesce(sum(b.size), 0), :integer)
      )

    if kept + size > config(:family_limit),
      do: Repo.rollback({:over_limit, config(:family_limit)})

    Repo.insert!(%Blob{
      conversation_id: conversation.id,
      family_id: conversation.family_id,
      device_id: device_id,
      size: size
    })
  end

  defp distinct_uuids(blob_ids) do
    casts = Enum.map(blob_ids, &Ecto.UUID.cast/1)

    if Enum.all?(casts, &match?({:ok, _}, &1)) and Enum.uniq(casts) == casts,
      do: {:ok, Enum.map(casts, &elem(&1, 1))},
      else: {:error, {:invalid, :blob_ids, :rejected}}
  end

  defp tie_next(message, blob_id) do
    case tie_one(message, blob_id) do
      :ok -> {:cont, :ok}
      refused -> {:halt, refused}
    end
  end

  defp tie_one(message, blob_id) do
    {count, _} =
      Repo.update_all(
        from(b in Blob,
          where:
            b.id == ^blob_id and is_nil(b.message_id) and
              b.conversation_id == ^message.conversation_id and
              b.device_id == ^message.sender_device_id
        ),
        set: [message_id: message.id]
      )

    if count == 1, do: :ok, else: {:error, {:invalid, :blob_ids, :rejected}}
  rescue
    error in Postgrex.Error ->
      if error.postgres.pg_code == "BLB03",
        do: {:error, {:invalid, :blob_ids, :rejected}},
        else: reraise(error, __STACKTRACE__)
  end

  defp config(key) do
    defaults = [max_file_bytes: 500_000_000, family_limit: 5_000_000_000]

    :famichat
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key, Keyword.fetch!(defaults, key))
  end

  defp valid_size(size) when is_integer(size) and size >= @tag_bytes do
    if size <= max_size(), do: :ok, else: {:error, {:too_large, max_size()}}
  end

  defp valid_size(_size), do: {:error, {:invalid, :size}}

  defp active(user_id, device_id) do
    case Roster.active_device(user_id, device_id) do
      {:ok, device} -> {:ok, device}
      {:error, _reason} -> {:error, :not_found}
    end
  end

  defp own_blob(blob_id, device_id) do
    case Ecto.UUID.cast(blob_id) do
      {:ok, id} ->
        Repo.one(
          from b in Blob, where: b.id == ^id and b.device_id == ^device_id
        )

      :error ->
        nil
    end
  end

  defp segment_number(n) when is_integer(n) and n >= 0 and n < 1_000_000,
    do: {:ok, n}

  defp segment_number(n) when is_binary(n) do
    case Integer.parse(n) do
      {value, ""} -> segment_number(value)
      _ -> {:error, :invalid}
    end
  end

  defp segment_number(_n), do: {:error, :invalid}

  defp stored_segment(blob_id, n) do
    Repo.one(
      from s in "blob_segments",
        where: s.blob_id == type(^blob_id, :binary_id) and s.n == ^n,
        select: s.bytes
    )
  end

  defp insert_segment(blob_id, n, bytes) do
    {:ok, blob_id} = Ecto.UUID.dump(blob_id)
    Repo.insert_all("blob_segments", [%{blob_id: blob_id, n: n, bytes: bytes}])
    :ok
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{pg_code: "BLB01"} -> {:error, :conflict}
        %{pg_code: "BLB02"} -> {:error, :invalid}
        %{code: :unique_violation} -> {:error, :conflict}
        _ -> reraise error, __STACKTRACE__
      end
  end

  # The one read rule (MEM-06): the entry is in the person's read of the log.
  defp reads?(
         %Blob{conversation_id: conversation_id, message_id: message_id},
         user_id
       ) do
    Repo.exists?(
      from m in Membership.messages(conversation_id, user_id),
        where: m.id == ^message_id and m.kind == :application
    )
  end
end
