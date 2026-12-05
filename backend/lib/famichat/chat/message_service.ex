defmodule Famichat.Chat.MessageService do
  @moduledoc """
  Message handling pipeline implementing:
  1. Validation -> 2. Authorization -> 3. Persistence -> 4. Notification
  """
  import Ecto.Query, warn: false
  import Ecto.Changeset
  alias Famichat.Repo

  alias Famichat.Chat.{
    ConversationLog,
    Membership,
    Message
  }

  alias Famichat.Ecto.Pagination

  @default_preloads [:sender, :subject, :conversation]

  @doc """
  Pipeline-based message retrieval with structured error handling:

  {:ok, messages} = MessageService.get_conversation_messages(conversation_id,
    reader_id,
    limit: 20,
    offset: 0,
    preload: [:sender]
  )
  """
  @spec get_conversation_messages(term(), Ecto.UUID.t(), Keyword.t()) ::
          {:ok, [Message.t()]} | {:error, atom()}
  def get_conversation_messages(conversation_id, reader_id, opts \\ []) do
    case get_conversation_messages_page(conversation_id, reader_id, opts) do
      {:ok, %{messages: messages}} -> {:ok, messages}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Cursor-aware message retrieval that returns page metadata for reconnect/catch-up.

  The reader sees only the messages from when they joined (MEM-06), through
  `Membership.messages/2`. A reader who is not a member, a missing
  conversation and an id that is not a UUID all give `{:error, :not_found}`.
  """
  @spec get_conversation_messages_page(term(), Ecto.UUID.t(), Keyword.t()) ::
          {:ok,
           %{
             messages: [Message.t()],
             has_more: boolean(),
             next_cursor: Ecto.UUID.t() | nil
           }}
          | {:error, atom()}
          | {:error, {:invalid_pagination, Ecto.Changeset.t()}}
  def get_conversation_messages_page(conversation_id, reader_id, opts \\ []) do
    initial_state = %{
      conversation_id: conversation_id,
      reader_id: reader_id,
      opts: opts,
      query: nil,
      base_query: nil,
      mode: :page,
      after_cursor_id: nil,
      page_limit: nil,
      page_offset: nil
    }

    initial_state
    |> check_reader_is_member()
    |> validate_cursor_option()
    |> validate_cursor_offset_combination()
    |> build_base_query()
    |> apply_after_cursor()
    |> apply_pagination()
    |> execute_query()
    |> compute_has_more()
    |> preload_associations()
    |> assign_next_cursor()
    |> handle_result()
  end

  defp check_reader_is_member(state) do
    case Membership.fetch(state.conversation_id, state.reader_id) do
      {:ok, conversation} -> %{state | conversation_id: conversation.id}
      {:error, :not_found} -> Map.put(state, :error, :not_found)
    end
  end

  defp build_base_query(%{error: _} = state), do: state

  defp build_base_query(state) do
    query =
      from m in Membership.messages(state.conversation_id, state.reader_id),
        order_by: [asc: m.message_seq]

    Map.put(state, :query, query)
  end

  defp validate_cursor_option(%{error: _} = state), do: state

  defp validate_cursor_option(%{opts: opts} = state) do
    after_value = opts[:after]

    case normalize_after_cursor(after_value) do
      {:ok, after_cursor_id} ->
        Map.put(state, :after_cursor_id, after_cursor_id)

      {:error, changeset} ->
        Map.put(state, :error, {:invalid_pagination, changeset})
    end
  end

  defp validate_cursor_offset_combination(%{error: _} = state), do: state

  defp validate_cursor_offset_combination(%{after_cursor_id: nil} = state),
    do: state

  defp validate_cursor_offset_combination(%{opts: opts} = state) do
    if Keyword.has_key?(opts, :offset) and not is_nil(opts[:offset]) do
      Map.put(
        state,
        :error,
        {:invalid_pagination,
         pagination_error_changeset(
           :offset,
           "must be empty when after is provided"
         )}
      )
    else
      state
    end
  end

  defp apply_after_cursor(%{error: _} = state), do: state
  defp apply_after_cursor(%{after_cursor_id: nil} = state), do: state

  defp apply_after_cursor(%{after_cursor_id: after_seq, query: query} = state)
       when is_integer(after_seq) do
    filtered_query = from m in query, where: m.message_seq > ^after_seq
    %{state | query: filtered_query}
  end

  defp apply_pagination(%{error: _} = state), do: state

  defp apply_pagination(%{query: query, opts: opts} = state) do
    params =
      opts
      |> Keyword.take([:limit, :offset])
      |> Enum.into(%{})

    case Pagination.apply_or_default(query, params) do
      {:ok, paginated_query} ->
        %{
          state
          | query: paginated_query,
            base_query: query,
            page_limit: pagination_limit(params),
            page_offset: pagination_offset(params)
        }

      {:error, {:invalid_pagination, _changeset} = reason} ->
        Map.put(state, :error, reason)
    end
  end

  defp execute_query(%{error: _} = state), do: state

  defp execute_query(state) do
    case Repo.all(state.query) do
      [] -> Map.put(state, :result, [])
      messages -> Map.put(state, :result, messages)
    end
  rescue
    _ -> Map.put(state, :error, :query_execution_failed)
  end

  defp compute_has_more(%{error: _} = state), do: state

  defp compute_has_more(
         %{
           mode: :page,
           result: result,
           page_limit: limit,
           page_offset: offset,
           base_query: base_query
         } = state
       )
       when is_list(result) and is_integer(limit) and is_integer(offset) do
    has_more =
      if length(result) < limit do
        false
      else
        Repo.exists?(from m in base_query, offset: ^(offset + limit), limit: 1)
      end

    Map.put(state, :has_more, has_more)
  end

  defp compute_has_more(state), do: Map.put(state, :has_more, false)

  defp preload_associations(%{error: _} = state), do: state

  defp preload_associations(state) do
    preloads = state.opts[:preload] || @default_preloads
    Map.update!(state, :result, &Repo.preload(&1, preloads))
  end

  defp assign_next_cursor(%{error: _} = state), do: state

  defp assign_next_cursor(%{mode: :page, result: result} = state)
       when is_list(result) do
    next_cursor =
      case List.last(result) do
        %Message{message_seq: seq} when not is_nil(seq) -> seq
        _ -> nil
      end

    Map.put(state, :next_cursor, next_cursor)
  end

  defp assign_next_cursor(state), do: state

  defp handle_result(%{error: error}), do: {:error, error}

  defp handle_result(%{mode: :page, result: messages} = state) do
    {:ok,
     %{
       messages: messages,
       has_more: Map.get(state, :has_more, false),
       next_cursor: Map.get(state, :next_cursor)
     }}
  end

  defp handle_result(%{message: message}), do: {:ok, message}
  defp handle_result(%{result: result}), do: {:ok, result}

  defp normalize_after_cursor(value) when value in [nil, ""], do: {:ok, nil}

  defp normalize_after_cursor(value) when is_integer(value) and value > 0 do
    {:ok, value}
  end

  defp normalize_after_cursor(value) when is_binary(value) do
    value = String.trim(value)

    if value == "" do
      {:ok, nil}
    else
      case Integer.parse(value) do
        {int, ""} when int > 0 ->
          {:ok, int}

        _ ->
          {:error, pagination_error_changeset(:after, "is invalid")}
      end
    end
  end

  defp normalize_after_cursor(_value) do
    {:error, pagination_error_changeset(:after, "is invalid")}
  end

  defp pagination_limit(params) do
    params
    |> get_param(:limit)
    |> normalize_positive_integer(20)
  end

  defp pagination_offset(params) do
    params
    |> get_param(:offset)
    |> normalize_non_negative_integer(0)
  end

  defp get_param(params, key) do
    Map.get(params, key) || Map.get(params, Atom.to_string(key))
  end

  defp normalize_positive_integer(nil, default), do: default

  defp normalize_positive_integer(value, _default) when is_integer(value),
    do: value

  defp normalize_positive_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> default
    end
  end

  defp normalize_positive_integer(_value, default), do: default

  defp normalize_non_negative_integer(nil, default), do: default

  defp normalize_non_negative_integer(value, _default) when is_integer(value),
    do: value

  defp normalize_non_negative_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> default
    end
  end

  defp normalize_non_negative_integer(_value, default), do: default

  defp pagination_error_changeset(field, message) do
    {%{}, %{after: :string, offset: :integer}}
    |> cast(%{}, [:after, :offset])
    |> add_error(field, message)
  end

  @doc """
  Unsends a message for everyone (MSG-09), named by its seq: the server
  erases its bytes and keeps a tombstone at that seq. A route names a log
  entry by its seq, which the client core knows (Z, 2026-12-05). Only the sender can, and only a message
  (`plain` or `application`). A message that is already a tombstone is a
  no-op, for any member. Gives the tombstone.

  The database checks the same rule (`messages_only_erase`), so no other
  path can erase another person's message.
  """
  @spec unsend(Ecto.UUID.t(), term(), term()) ::
          {:ok, Message.t()}
          | {:error, :not_found | :not_sender | :not_a_message}
  def unsend(actor_id, conversation_id, seq) do
    Membership.acting(actor_id, fn ->
      with {:ok, conversation} <- Membership.fetch(conversation_id, actor_id),
           {:ok, message} <- lock_entry(conversation.id, actor_id, seq),
           :ok <- may_unsend(message, actor_id) do
        Repo.query!("SELECT messages_erase($1, $2, $2)", [
          Ecto.UUID.dump!(conversation.id),
          message.message_seq
        ])

        {:ok, Repo.get!(Message, message.id)}
      end
    end)
  end

  defp lock_entry(conversation_id, actor_id, seq) do
    with {:ok, seq} <- position(seq),
         %Message{} = message <-
           Repo.one(
             from m in Membership.messages(conversation_id, actor_id),
               where: m.message_seq == ^seq,
               lock: "FOR UPDATE OF m0"
           ) do
      {:ok, message}
    else
      _ -> {:error, :not_found}
    end
  end

  defp position(seq) when is_integer(seq) and seq > 0, do: {:ok, seq}

  defp position(seq) when is_binary(seq) do
    case Integer.parse(seq) do
      {seq, ""} when seq > 0 -> {:ok, seq}
      _ -> :error
    end
  end

  defp position(_seq), do: :error

  defp may_unsend(%Message{kind: :tombstone}, _actor_id), do: :ok

  defp may_unsend(%Message{kind: kind, sender_id: sender_id}, actor_id)
       when kind in [:plain, :application] do
    if sender_id == actor_id, do: :ok, else: {:error, :not_sender}
  end

  defp may_unsend(_message, _actor_id), do: {:error, :not_a_message}

  @doc """
  Message creation pipeline:

  {:ok, message} = MessageService.send_message(%{
    sender_id: "uuid",
    conversation_id: "uuid",
    content: "Hello",
    type: :text
  })
  """
  @spec send_message(map()) :: {:ok, Message.t()} | {:error, any()}
  def send_message(params) do
    params |> run_send_pipeline() |> handle_result()
  end

  @doc """
  Like `send_message/1`, and also says if the message was stored by this call.

  When `params` has a `:client_message_id` that this sender already used in
  this conversation, nothing is written. The stored message comes back with
  `:duplicate`. A client can thus send again after a lost reply.
  """
  @spec send_message_once(map()) ::
          {:ok, Message.t(), :new | :duplicate} | {:error, any()}
  def send_message_once(params) do
    case run_send_pipeline(params) do
      %{error: error} -> {:error, error}
      %{message: message, duplicate?: true} -> {:ok, message, :duplicate}
      %{message: message} -> {:ok, message, :new}
    end
  end

  defp run_send_pipeline(params) do
    initial_state = %{
      params: params,
      changeset: nil,
      message: nil
    }

    initial_state
    |> validate_required_fields()
    |> validate_sender()
    |> validate_conversation()
    |> build_changeset()
    |> persist_message()
    |> notify_participants()
  end

  # Private pipeline implementations
  defp validate_required_fields(state) do
    required = [:sender_id, :conversation_id, :content]
    missing = Enum.reject(required, &Map.has_key?(state.params, &1))

    case missing do
      [] -> state
      _ -> Map.put(state, :error, {:missing_fields, missing})
    end
  end

  defp validate_sender(%{error: _} = state), do: state

  defp validate_sender(state) do
    if Repo.exists?(
         from u in Famichat.Accounts.User,
           where: u.id == ^state.params.sender_id
       ) do
      state
    else
      Map.put(state, :error, :sender_not_found)
    end
  end

  defp validate_conversation(%{error: _} = state), do: state

  # One question answers both "does it exist" and "is the sender in it", so
  # the answer does not say whether a conversation exists (Membership.fetch).
  defp validate_conversation(
         %{params: %{conversation_id: conversation_id, sender_id: sender_id}} =
           state
       ) do
    case Membership.fetch(conversation_id, sender_id) do
      {:ok, conversation} -> Map.put(state, :conversation, conversation)
      {:error, :not_found} -> Map.put(state, :error, :not_found)
    end
  end

  defp build_changeset(%{error: _} = state), do: state

  defp build_changeset(state) do
    changeset =
      %Message{}
      |> Message.changeset(state.params)

    if changeset.valid? do
      Map.put(state, :changeset, changeset)
    else
      Map.put(state, :error, changeset)
    end
  end

  defp persist_message(%{error: _} = state), do: state

  # A message that carries a client message id is stored at most once. A
  # client that got no reply sends the same id again; the second send returns
  # the stored message and sets `duplicate?`, and nothing new is written.
  defp persist_message(state) do
    case existing_for_client_message_id(state.changeset) do
      %Message{} = existing ->
        state |> Map.put(:message, existing) |> Map.put(:duplicate?, true)

      nil ->
        insert_message(state)
    end
  end

  defp insert_message(state) do
    case Repo.insert(state.changeset) do
      {:ok, message} ->
        Map.put(state, :message, message)

      {:error, changeset} ->
        # Two sends with the same client message id can race past the lookup.
        # The unique index stops the second insert; return the stored message.
        case client_message_id_taken?(changeset) &&
               existing_for_client_message_id(state.changeset) do
          %Message{} = existing ->
            state |> Map.put(:message, existing) |> Map.put(:duplicate?, true)

          _ ->
            Map.put(state, :error, changeset)
        end
    end
  rescue
    # A conversation that has an MLS group takes no plain text, and a closed
    # group takes nothing (trigger `messages_accept_log_entry`).
    error in Postgrex.Error ->
      case ConversationLog.refusal(error) do
        nil -> reraise error, __STACKTRACE__
        reason -> Map.put(state, :error, reason)
      end
  end

  defp existing_for_client_message_id(changeset) do
    case Ecto.Changeset.get_field(changeset, :client_message_id) do
      nil ->
        nil

      client_message_id ->
        Repo.one(
          from m in Message,
            where:
              m.conversation_id ==
                ^Ecto.Changeset.get_field(changeset, :conversation_id) and
                m.client_message_id == ^client_message_id and
                (m.sender_id == ^Ecto.Changeset.get_field(changeset, :sender_id) or
                   m.kind == :tombstone)
        )
    end
  end

  defp client_message_id_taken?(changeset) do
    Enum.any?(changeset.errors, fn
      {:client_message_id, {_message, opts}} ->
        Keyword.get(opts, :constraint) == :unique

      _ ->
        false
    end)
  end

  defp notify_participants(%{error: _} = state), do: state
  defp notify_participants(%{duplicate?: true} = state), do: state

  defp notify_participants(state) do
    # Placeholder for real notification system
    :telemetry.execute([:famichat, :message, :sent], %{count: 1}, %{
      conversation_id: state.message.conversation_id,
      sender_id: state.message.sender_id
    })

    state
  end
end
