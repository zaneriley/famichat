defmodule Famichat.Chat.ConversationLog do
  @moduledoc """
  The conversation log: the one ordered list of messages and commits of a
  conversation (ADR 013).

  The server is an MLS delivery service. It stores and orders bytes it cannot
  read. `append/3` checks who sends, reads the clear MLS header, and inserts
  the row. The database decides the order and applies the epoch rules (trigger
  `messages_accept_log_entry`):

    * a conversation accepts one commit for each epoch;
    * a message is accepted only for the current epoch;
    * a message is not accepted while a revoked device is still in the group.

  There is one error for all of them: `stale`. It carries the current epoch and
  the roster, so that the client can read the log, catch up, and try again.

  Each commit is checked with OpenMLS before it is ordered (step S3,
  `Famichat.Chat.MlsValidator`). The server keeps the public state of the
  group in `conversations.mls_public_group`; the first commit brings the
  GroupInfo of epoch 0, from which that state starts (a GroupInfo with a
  later commit is not read). A commit must be a
  valid next step of the group, signed by the sending device. The devices it
  adds and removes are read from the commit itself; the `welcome_device_ids`
  and `removed_device_ids` that the sender states must be the same. A device
  that a commit adds must be in the roster.

  The server cannot check the confirmation tag or the membership tag of a
  commit (only members have the keys), nor what a commit encrypts for the
  members. A member that sends a commit that is bad in those parts can block
  the group; recovery is a later step.

  ## Starting the group again

  A group is orphaned when none of its devices is in the roster any more: the
  last active device was revoked, or its user left. No device can then sign a
  commit, so no device can ever join. In that state, and only then, a roster
  device may start the group again: it sends a new first commit (for epoch 0,
  with the GroupInfo of the new group, the sender as its one member). Under
  the conversation row lock the server checks that the group is orphaned,
  starts the public state from the GroupInfo, and clears `security_epoch` so
  that the database accepts the commit for epoch 0. In the log a commit for
  epoch 0 is the start of a group: a client that reads one after other
  commits starts over with the Welcome that the new group gives it. The
  messages of the old group stay in the log; the new group cannot read them.

  ## Roster version

  `state/2` and the `stale` answer carry `roster_version`
  (`conversations.roster_version`): a number that only goes up, raised in the
  same transaction as each change to the roster. The version and the roster
  in one answer are read under one lock, so one version always comes with
  the same roster.
  """
  import Ecto.Query

  alias Famichat.Accounts.UserDevice

  alias Famichat.Chat.{
    Blobs,
    Conversation,
    ConversationSummary,
    Membership,
    Message,
    MlsHeader,
    MlsValidator,
    Roster
  }

  alias Famichat.Repo

  # SQLSTATEs that the trigger `messages_accept_log_entry` raises.
  @stale_sqlstate "MLS01"
  @closed_sqlstate "CLS01"

  @max_bytes %{application: 65_536, commit: 262_144, welcome: 262_144}
  @max_device_ids 256
  @max_page 100

  @typedoc "Who sends: the authenticated user and device."
  @type sender :: %{user_id: Ecto.UUID.t(), device_id: String.t()}

  @typedoc """
  An entry to append. `ciphertext` and `welcome` are raw bytes. The device
  lists are only for a commit.
  """
  @type entry :: %{
          required(:kind) => :application | :commit,
          required(:ciphertext) => binary(),
          required(:client_message_id) => String.t(),
          optional(:welcome) => binary() | nil,
          optional(:group_info) => binary() | nil,
          optional(:welcome_device_ids) => [String.t()],
          optional(:removed_device_ids) => [String.t()],
          optional(:blob_ids) => [String.t()],
          optional(:follows) => String.t() | nil
        }

  @typedoc """
  What a client needs to catch up. `group_orphaned`: no device of the MLS
  group is in the roster, so a roster device may start the group again.
  `latest_message_seq`: the last row of the log at that time. A device that
  starts the group again moves past every row up to it, so it does not read
  the old group's first commit as the start of the new group.
  """
  @type state :: %{
          security_epoch: pos_integer() | nil,
          roster_version: pos_integer(),
          roster: [Roster.entry()],
          device_keys: %{String.t() => map()},
          group_orphaned: boolean(),
          latest_message_seq: non_neg_integer()
        }

  @type append_error ::
          {:error, :not_found}
          | {:error, :device_not_active}
          | {:error, :device_not_enrolled}
          | {:error, {:too_large, atom(), pos_integer()}}
          | {:error, {:invalid, atom(), atom()}}
          | {:error, :stale, state()}
          | {:error, :closed}

  @doc """
  The largest accepted size in bytes of an application message, a commit or a
  Welcome.
  """
  @spec max_bytes(:application | :commit | :welcome) :: pos_integer()
  def max_bytes(part), do: Map.fetch!(@max_bytes, part)

  @doc """
  Appends an application message or a commit to the log of a conversation.

  Returns `{:ok, row, :appended}`, or `{:ok, row, :repeated}` when the same
  sender already sent this `client_message_id` (a UUID): the stored row comes back and
  nothing is inserted.

  The epoch of the row is the epoch read from the MLS header.
  """
  @spec append(Ecto.UUID.t(), sender(), entry()) ::
          {:ok, Message.t(), :appended | :repeated} | append_error()
  def append(conversation_id, %{user_id: user_id, device_id: device_id}, entry) do
    metadata = %{
      conversation_id: conversation_id,
      sender_device_id: device_id,
      kind: Map.get(entry, :kind),
      size: size(Map.get(entry, :ciphertext)),
      welcome_size: size(Map.get(entry, :welcome))
    }

    :telemetry.span([:famichat, :conversation_log, :append], metadata, fn ->
      result = do_append(conversation_id, user_id, device_id, entry)
      {result, Map.merge(metadata, result_metadata(result))}
    end)
  end

  @doc """
  Returns the current epoch and the roster of a conversation, for a member.
  """
  @spec state(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, state()} | {:error, :not_found}
  def state(conversation_id, user_id) do
    with {:ok, conversation} <- member_conversation(conversation_id, user_id) do
      {:ok, state_of(conversation)}
    end
  end

  @doc """
  Returns the commit rows of a conversation that carry a Welcome for the
  device, in log order, after the position `:after` (a `message_seq`).
  """
  @spec welcomes(Ecto.UUID.t(), sender(), keyword()) ::
          {:ok, [Message.t()]} | {:error, :not_found | :device_not_active}
  def welcomes(
        conversation_id,
        %{user_id: user_id, device_id: device_id},
        opts \\ []
      ) do
    after_seq = Keyword.get(opts, :after, 0)
    limit = opts |> Keyword.get(:limit, @max_page) |> min(@max_page)

    with {:ok, _device} <- Roster.active_device(user_id, device_id),
         {:ok, conversation} <- member_conversation(conversation_id, user_id) do
      rows =
        Repo.all(
          from m in Membership.messages(conversation.id, user_id),
            where:
              m.kind == :commit and ^device_id in m.welcome_device_ids and
                m.message_seq > ^after_seq,
            order_by: [asc: m.message_seq],
            limit: ^limit
        )

      :telemetry.execute(
        [:famichat, :conversation_log, :welcomes],
        %{count: length(rows)},
        %{conversation_id: conversation.id, device_id: device_id}
      )

      {:ok, rows}
    end
  end

  @doc """
  The reason of a refusal by the trigger `messages_accept_log_entry`:
  `:stale` (an old epoch, plain text in an MLS conversation, an open
  removal) or `:closed` (the group is closed, CNV-11). `nil` for any other
  error.
  """
  @spec refusal(Exception.t()) :: :stale | :closed | nil
  def refusal(%Postgrex.Error{postgres: %{pg_code: @stale_sqlstate}}),
    do: :stale

  def refusal(%Postgrex.Error{postgres: %{pg_code: @closed_sqlstate}}),
    do: :closed

  def refusal(_error), do: nil

  # -- Append -----------------------------------------------------------------

  defp do_append(conversation_id, user_id, device_id, entry) do
    with {:ok, kind} <- kind(entry),
         {:ok, client_message_id} <- client_message_id(entry),
         {:ok, ciphertext} <- bytes(entry, :ciphertext, kind),
         {:ok, device} <- Roster.active_device(user_id, device_id),
         :ok <- enrolled(device),
         {:ok, conversation} <- member_conversation(conversation_id, user_id),
         {:ok, epoch} <- epoch_from_header(kind, ciphertext, conversation),
         {:ok, stated} <- stated_fields(kind, entry),
         {:ok, blob_ids} <- blob_ids(kind, entry),
         {:ok, follows} <- follows(blob_ids, entry) do
      attrs =
        Map.merge(stated, %{
          conversation_id: conversation.id,
          sender_id: user_id,
          sender_device_id: device_id,
          kind: kind,
          ciphertext: ciphertext,
          epoch: epoch,
          client_message_id: client_message_id
        })

      case stored(conversation.id, user_id, client_message_id) do
        %Message{} = row ->
          {:ok, row, :repeated}

        nil when kind == :application ->
          insert(conversation, attrs, {blob_ids, follows})

        nil ->
          append_commit(conversation, device, entry, attrs)
      end
    end
  end

  # A commit: check it against the public state of the group and store the
  # new state with the row, in one transaction. The row lock makes commits of
  # one conversation run one after another, so each one is checked against
  # the state that the one before it left. It is the lock that the trigger
  # takes first anyway (see migration 20261130100001 for the lock order).
  defp append_commit(conversation, device, entry, attrs) do
    Repo.transaction(fn ->
      locked =
        Repo.one!(
          from c in Conversation,
            where: c.id == ^conversation.id,
            lock: "FOR NO KEY UPDATE"
        )

      # A send of the same commit may have finished while this one waited.
      case stored(locked.id, attrs.sender_id, attrs.client_message_id) do
        %Message{} = row -> {row, :repeated}
        nil -> checked_insert(locked, device, entry, attrs)
      end
    end)
    |> case do
      {:ok, {row, outcome}} -> {:ok, row, outcome}
      {:error, :stale} -> rejected(:stale, conversation)
      {:error, reason} -> {:error, reason}
    end
  end

  defp checked_insert(conversation, device, entry, attrs) do
    with {:ok, state, start} <- public_state(conversation, device, entry),
         {:ok, {new_state, summary}} <- check_commit(state, attrs.ciphertext),
         :ok <- sent_by(summary, device),
         {:ok, changes} <- device_changes(conversation, summary),
         :ok <- as_stated(changes, attrs),
         :ok <- start_again(conversation, start),
         {:ok, row} <- insert_row(attrs) do
      conversation
      |> Ecto.Changeset.change(mls_public_group: new_state)
      |> Repo.update!()

      {row, :appended}
    else
      {:error, %Ecto.Changeset{}} ->
        Repo.rollback({:invalid, :entry, :rejected})

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  # The state before this commit, and how the group starts: `:continue` (the
  # stored state), `:first` (no group yet) or `:again` (the stored group is
  # orphaned). Before the first commit there is no state: the sender brings
  # the GroupInfo of epoch 0, and the group must be this conversation's, with
  # the sender as its one member. An orphaned group starts again the same way.
  defp public_state(
         %Conversation{mls_public_group: nil} = conversation,
         device,
         entry
       ) do
    with {:ok, state} <- new_group(conversation, device, entry),
         do: {:ok, state, :first}
  end

  # After the first commit the stored state is the one that counts. A
  # GroupInfo that comes with a later commit is not read: the commit of a
  # device that lost the race for the first commit is then for an old epoch
  # (stale), as any other late commit. The exception is an orphaned group.
  defp public_state(
         %Conversation{mls_public_group: state} = conversation,
         device,
         entry
       ) do
    if orphaned?(conversation, state) and
         Map.get(entry, :group_info) not in [nil, ""] do
      with {:ok, new_state} <- new_group(conversation, device, entry),
           do: {:ok, new_state, :again}
    else
      {:ok, state, :continue}
    end
  end

  defp new_group(conversation, device, entry) do
    with {:ok, group_info} <- group_info(entry),
         {:ok, {state, summary}} <- start_group(group_info) do
      cond do
        summary.group_id != Ecto.UUID.dump!(conversation.id) ->
          {:error, {:invalid, :group_info, :wrong_group}}

        summary.epoch != 0 ->
          {:error, {:invalid, :group_info, :wrong_epoch}}

        summary.members != [device.mls_signature_key] ->
          {:error, {:invalid, :group_info, :members}}

        true ->
          {:ok, state}
      end
    end
  end

  # No device of the group is in the roster: none can sign a commit.
  defp orphaned?(_conversation, nil), do: false

  defp orphaned?(conversation, state) do
    case MlsValidator.group_summary(state) do
      {:ok, %{members: members}} ->
        roster = Roster.signature_keys(conversation)
        not Enum.any?(members, &MapSet.member?(roster, &1))

      {:error, _code, detail} ->
        raise "MLS public state: #{detail}"
    end
  end

  # A group that starts again: the database accepts a commit for epoch 0
  # only while the conversation has no epoch (rule 1 of
  # `messages_accept_log_entry`). The row lock is held, and the insert that
  # follows sets the epoch to 1 in the same transaction.
  defp start_again(conversation, :again) do
    {1, _} =
      Repo.update_all(
        from(c in Conversation, where: c.id == ^conversation.id),
        set: [security_epoch: nil]
      )

    :ok
  end

  defp start_again(_conversation, _start), do: :ok

  defp group_info(entry) do
    case Map.get(entry, :group_info) do
      bytes when is_binary(bytes) and byte_size(bytes) > 0 ->
        if byte_size(bytes) <= max_bytes(:commit) do
          {:ok, bytes}
        else
          {:error, {:too_large, :group_info, max_bytes(:commit)}}
        end

      _ ->
        {:error, {:invalid, :group_info, :missing}}
    end
  end

  defp start_group(group_info) do
    case MlsValidator.start_group(group_info) do
      {:ok, started} -> {:ok, started}
      {:error, :bad_state, detail} -> raise "MLS public state: #{detail}"
      {:error, code, _detail} -> {:error, {:invalid, :group_info, code}}
    end
  end

  # A commit for another epoch is stale: the client catches up and tries
  # again. Any other refusal is an invalid commit.
  defp check_commit(state, ciphertext) do
    case MlsValidator.apply_commit(state, ciphertext) do
      {:ok, applied} -> {:ok, applied}
      {:error, :wrong_epoch, _detail} -> {:error, :stale}
      {:error, :bad_state, detail} -> raise "MLS public state: #{detail}"
      {:error, code, _detail} -> {:error, {:invalid, :ciphertext, code}}
    end
  end

  # The member that signed the commit is the device that sends it.
  defp sent_by(%{sender: key}, %UserDevice{mls_signature_key: key}), do: :ok

  defp sent_by(_summary, _device),
    do: {:error, {:invalid, :ciphertext, :wrong_sender}}

  # The devices that the commit adds and removes, by their signature keys. A
  # device that is added must be in the roster (an active, enrolled device of
  # a member). A removed key that no device has any more is left out: no
  # device can be in the roster with it.
  defp device_changes(conversation, %{added: added, removed: removed}) do
    roster = MapSet.new(Roster.devices(conversation), & &1.device_id)
    added_ids = device_ids_of(added)
    removed_ids = device_ids_of(removed)

    if length(added_ids) == length(added) and
         Enum.all?(added_ids, &MapSet.member?(roster, &1)) do
      {:ok, %{welcome_device_ids: added_ids, removed_device_ids: removed_ids}}
    else
      {:error, {:invalid, :ciphertext, :added_device_not_in_roster}}
    end
  end

  defp device_ids_of([]), do: []

  defp device_ids_of(keys) do
    Repo.all(
      from d in UserDevice,
        where: d.mls_signature_key in ^keys,
        select: d.device_id
    )
  end

  # The device lists that the sender stated must be the ones in the commit.
  defp as_stated(changes, attrs) do
    Enum.reduce_while([:welcome_device_ids, :removed_device_ids], :ok, fn field,
                                                                          :ok ->
      if Enum.sort(Map.fetch!(changes, field)) ==
           Enum.sort(Map.fetch!(attrs, field)) do
        {:cont, :ok}
      else
        {:halt, {:error, {:invalid, field, :not_in_commit}}}
      end
    end)
  end

  # An application message that names blobs (ATT-01): the insert and the tie
  # are one transaction, so a refused tie leaves no message, and a message
  # never names a blob that is not tied to it.
  defp insert(conversation, attrs, {[], nil}), do: insert(conversation, attrs)

  defp insert(conversation, attrs, blobs) do
    fn -> conversation |> insert(attrs) |> tie(blobs) end
    |> Repo.transaction()
    |> case do
      {:ok, result} -> result
      {:error, {:error, _reason} = error} -> error
      {:error, {:error, :stale, _state} = error} -> error
      {:error, reason} -> {:error, reason}
    end
  end

  defp tie({:ok, row, :appended} = appended, {blob_ids, follows}) do
    case Blobs.tie(row, blob_ids, follows) do
      :ok -> appended
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp tie({:ok, _row, :repeated} = repeated, _blobs), do: repeated
  defp tie(refused, _blobs), do: Repo.rollback(refused)

  defp insert(conversation, attrs) do
    case insert_row(attrs) do
      {:ok, row} ->
        {:ok, row, :appended}

      # Two sends of one client message id raced. The other one is stored: by
      # now the epoch may have moved (stale) or the unique index refused the
      # row.
      {:error, reason} ->
        case stored(
               conversation.id,
               attrs.sender_id,
               attrs.client_message_id
             ) do
          %Message{} = row -> {:ok, row, :repeated}
          nil -> rejected(reason, conversation)
        end
    end
  end

  # Inside a caller's transaction (a test's sandbox too) the insert runs in
  # a savepoint: after a refusal `insert/2` reads the log again, and the
  # transaction must still take queries. Outside one there is no savepoint
  # to take, and a refused statement ends nothing.
  defp insert_row(attrs) do
    mode = if Repo.in_transaction?(), do: :savepoint, else: :transaction

    attrs
    |> Message.log_entry_changeset()
    |> Repo.insert(mode: mode)
  rescue
    error in Postgrex.Error ->
      case refusal(error) do
        nil -> reraise error, __STACKTRACE__
        reason -> {:error, reason}
      end
  end

  defp rejected(:closed, _conversation), do: {:error, :closed}

  defp rejected(:stale, conversation),
    do: {:error, :stale, state_of(conversation)}

  defp rejected(%Ecto.Changeset{}, _conversation),
    do: {:error, {:invalid, :entry, :rejected}}

  # The row this sender stored with `client_message_id`, or its tombstone
  # once it was erased: a retry of an erased message is a repeat (migration
  # 20261212100000). The unique index `messages_client_message_id_index` is
  # on conversation and client message id.
  defp stored(conversation_id, sender_id, client_message_id) do
    Repo.one(
      from m in Message,
        where:
          m.conversation_id == ^conversation_id and
            m.client_message_id == ^client_message_id and
            (m.sender_id == ^sender_id or m.kind == :tombstone)
    )
  end

  # The version and the roster come from one state. The read holds a FOR
  # SHARE lock on the conversation row. Each change to the roster raises the
  # version in its own transaction, and that takes a FOR NO KEY UPDATE lock on
  # the same row, so no change can commit between the reads.
  defp state_of(%Conversation{id: id}) do
    {:ok, state} =
      Repo.transaction(fn ->
        conversation =
          Repo.one!(
            from c in Conversation, where: c.id == ^id, lock: "FOR SHARE"
          )

        %{
          security_epoch: conversation.security_epoch,
          roster_version: conversation.roster_version,
          roster: Roster.devices(conversation),
          device_keys: Roster.proofs(conversation),
          group_orphaned:
            orphaned?(conversation, conversation.mls_public_group),
          latest_message_seq:
            Repo.one(
              from s in ConversationSummary,
                where: s.conversation_id == ^id,
                select: s.latest_message_seq
            ) || 0
        }
      end)

    state
  end

  # -- Checks -----------------------------------------------------------------

  # At most two blobs (one attachment: its file and its display copy), each
  # once, and only on an application message.
  defp blob_ids(kind, entry) do
    case {kind, Map.get(entry, :blob_ids, [])} do
      {_kind, []} ->
        {:ok, []}

      {:application, [id]} when is_binary(id) ->
        {:ok, [id]}

      {:application, [a, b]} when is_binary(a) and is_binary(b) and a != b ->
        {:ok, [a, b]}

      _ ->
        {:error, {:invalid, :blob_ids, :rejected}}
    end
  end

  # A follow (ATT-10) names the client message id of the message it follows
  # and brings at least one blob.
  defp follows(blob_ids, entry) do
    case Map.get(entry, :follows) do
      nil -> {:ok, nil}
      id when is_binary(id) and blob_ids != [] -> {:ok, id}
      _ -> {:error, {:invalid, :blob_ids, :rejected}}
    end
  end

  defp kind(%{kind: kind}) when kind in [:application, :commit], do: {:ok, kind}
  defp kind(_entry), do: {:error, {:invalid, :kind, :unknown}}

  # A UUID, the same as on the plain path.
  defp client_message_id(%{client_message_id: id}) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, {:invalid, :client_message_id, :format}}
    end
  end

  defp client_message_id(_entry),
    do: {:error, {:invalid, :client_message_id, :format}}

  defp bytes(entry, field, limit_name) do
    case Map.get(entry, field) do
      value when is_binary(value) and byte_size(value) > 0 ->
        limit = max_bytes(limit_name)

        if byte_size(value) <= limit do
          {:ok, value}
        else
          {:error, {:too_large, field, limit}}
        end

      _ ->
        {:error, {:invalid, field, :missing}}
    end
  end

  defp enrolled(%UserDevice{} = device) do
    if Roster.enrolled?(device), do: :ok, else: {:error, :device_not_enrolled}
  end

  defp member_conversation(conversation_id, user_id),
    do: Membership.fetch(conversation_id, user_id)

  # The clear MLS header must agree with the request. The MLS group id of a
  # conversation is the 16 bytes of its id. A commit is a PublicMessage that a
  # member sends (version 1 has no external commit); an application message is
  # a PrivateMessage. Version 1 has no standalone proposal.
  defp epoch_from_header(kind, ciphertext, %Conversation{id: conversation_id}) do
    group_id = Ecto.UUID.dump!(conversation_id)

    case {kind, MlsHeader.read_framed(ciphertext)} do
      {_kind, {:error, reason}} ->
        {:error, {:invalid, :ciphertext, reason}}

      {_kind, {:ok, %{group_id: other}}} when other != group_id ->
        {:error, {:invalid, :ciphertext, :wrong_group}}

      {:commit,
       {:ok,
        %{
          wire_format: :public_message,
          content_type: :commit,
          sender_type: :member,
          epoch: epoch
        }}} ->
        {:ok, epoch}

      {:application,
       {:ok,
        %{
          wire_format: :private_message,
          content_type: :application,
          epoch: epoch
        }}} ->
        {:ok, epoch}

      {_kind, {:ok, _header}} ->
        {:error, {:invalid, :ciphertext, :wrong_kind}}
    end
  end

  defp stated_fields(:application, entry) do
    if Map.get(entry, :welcome) in [nil, ""] and
         Map.get(entry, :group_info) in [nil, ""] and
         Map.get(entry, :welcome_device_ids, []) == [] and
         Map.get(entry, :removed_device_ids, []) == [] do
      {:ok, %{}}
    else
      {:error, {:invalid, :welcome, :only_for_commit}}
    end
  end

  defp stated_fields(:commit, entry) do
    with {:ok, added} <- device_ids(entry, :welcome_device_ids),
         {:ok, removed} <- device_ids(entry, :removed_device_ids),
         {:ok, welcome} <- welcome(entry, added) do
      {:ok,
       %{
         welcome: welcome,
         welcome_device_ids: added,
         removed_device_ids: removed
       }}
    end
  end

  defp device_ids(entry, field) do
    ids = Map.get(entry, field) || []

    if is_list(ids) and length(ids) <= @max_device_ids and
         Enum.all?(ids, &(is_binary(&1) and &1 != "")) and
         Enum.uniq(ids) == ids do
      {:ok, ids}
    else
      {:error, {:invalid, field, :format}}
    end
  end

  # A Welcome is present exactly when the commit adds a device.
  defp welcome(entry, added) do
    case {Map.get(entry, :welcome), added} do
      {empty, []} when empty in [nil, ""] ->
        {:ok, nil}

      {empty, _added} when empty in [nil, ""] ->
        {:error, {:invalid, :welcome, :missing}}

      {_welcome, []} ->
        {:error, {:invalid, :welcome_device_ids, :missing}}

      {_welcome, _added} ->
        with {:ok, welcome} <- bytes(entry, :welcome, :welcome),
             :ok <- welcome_wire_format(welcome) do
          {:ok, welcome}
        end
    end
  end

  defp welcome_wire_format(welcome) do
    case MlsHeader.wire_format(welcome) do
      {:ok, :welcome} -> :ok
      {:ok, _other} -> {:error, {:invalid, :welcome, :wrong_kind}}
      {:error, reason} -> {:error, {:invalid, :welcome, reason}}
    end
  end

  # -- Telemetry: ids, sizes and epochs only, never bytes --------------------

  defp size(value) when is_binary(value), do: byte_size(value)
  defp size(_value), do: 0

  defp result_metadata({:ok, %Message{} = row, outcome}),
    do: %{result: outcome, epoch: row.epoch, message_seq: row.message_seq}

  defp result_metadata({:error, :stale, state}),
    do: %{result: :stale, security_epoch: state.security_epoch}

  defp result_metadata({:error, {reason, field, _detail}}),
    do: %{result: reason, field: field}

  defp result_metadata({:error, reason}), do: %{result: reason}
end
