defmodule Famichat.Chat.MessageService do
  @moduledoc """
  Reads the log of a conversation for a member, and unsends a message.

  Messages are written only by the client core, through
  `Famichat.Chat.ConversationLog.append/3`: the server never takes text.
  """
  import Ecto.Query, warn: false
  import Ecto.Changeset
  alias Famichat.Repo

  alias Famichat.Chat.{Membership, Message}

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
end
