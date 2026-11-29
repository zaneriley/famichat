defmodule Famichat.Chat.MessageService do
  @moduledoc """
  Message handling pipeline implementing:
  1. Validation -> 2. Authorization -> 3. Persistence -> 4. Notification
  """
  import Ecto.Query, warn: false
  import Ecto.Changeset
  alias Famichat.Repo

  alias Famichat.Chat.{
    Conversation,
    ConversationAccess,
    ConversationLog,
    ConversationSecurityPolicy,
    Message
  }

  alias Famichat.Ecto.Pagination
  require Logger

  @default_preloads [:sender, :conversation]

  # Telemetry prefixes
  @telemetry_prefix [:famichat, :message]
  @allowed_encryption_metadata_keys ~w(key_id algorithm version version_tag encryption_flag ciphersuite epoch)

  @doc """
  Pipeline-based message retrieval with structured error handling:

  {:ok, messages} = MessageService.get_conversation_messages(conversation_id,
    limit: 20,
    offset: 0,
    preload: [:sender]
  )
  """
  @spec get_conversation_messages(Ecto.UUID.t(), Keyword.t()) ::
          {:ok, [Message.t()]} | {:error, atom()}
  def get_conversation_messages(conversation_id, opts \\ []) do
    case get_conversation_messages_page(conversation_id, opts) do
      {:ok, %{messages: messages}} -> {:ok, messages}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Cursor-aware message retrieval that returns page metadata for reconnect/catch-up.
  """
  @spec get_conversation_messages_page(Ecto.UUID.t(), Keyword.t()) ::
          {:ok,
           %{
             messages: [Message.t()],
             has_more: boolean(),
             next_cursor: Ecto.UUID.t() | nil
           }}
          | {:error, atom()}
          | {:error, {:invalid_pagination, Ecto.Changeset.t()}}
  def get_conversation_messages_page(conversation_id, opts \\ []) do
    initial_state = %{
      conversation_id: conversation_id,
      opts: opts,
      query: nil,
      base_query: nil,
      mode: :page,
      after_cursor_id: nil,
      page_limit: nil,
      page_offset: nil
    }

    initial_state
    |> validate_conversation_id()
    |> validate_cursor_option()
    |> validate_cursor_offset_combination()
    |> check_conversation_exists()
    |> build_base_query()
    |> apply_after_cursor()
    |> apply_pagination()
    |> execute_query()
    |> compute_has_more()
    |> preload_associations()
    |> assign_next_cursor()
    |> handle_result()
  end

  defp validate_conversation_id(%{conversation_id: nil} = state),
    do: Map.put(state, :error, :invalid_conversation_id)

  defp validate_conversation_id(state), do: state

  defp check_conversation_exists(%{error: _} = state), do: state

  defp check_conversation_exists(state) do
    if Repo.exists?(
         from c in Conversation,
           where: c.id == ^state.conversation_id
       ) do
      state
    else
      Map.put(state, :error, :conversation_not_found)
    end
  end

  defp build_base_query(%{error: _} = state), do: state

  defp build_base_query(state) do
    query =
      from m in Message,
        where: m.conversation_id == ^state.conversation_id,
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
    # Always include :conversation in the preload list so that
    # deserialize_message/1 can read conversation_type for telemetry without
    # issuing a per-message Repo.get (N+1). Caller-supplied preloads are
    # merged with this requirement; duplicates are deduplicated.
    requested = state.opts[:preload] || @default_preloads
    preloads = Enum.uniq([:conversation | requested])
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
    |> verify_sender_in_conversation()
    |> process_encryption_metadata()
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

  defp validate_conversation(
         %{params: %{conversation_id: conversation_id}} = state
       ) do
    case Repo.get(Conversation, conversation_id) do
      %Conversation{} = conversation ->
        Map.put(state, :conversation, conversation)

      nil ->
        Map.put(state, :error, :conversation_not_found)
    end
  end

  defp verify_sender_in_conversation(%{error: _} = state), do: state

  defp verify_sender_in_conversation(
         %{params: %{sender_id: sender_id}, conversation: conversation} = state
       ) do
    case ConversationAccess.authorize(conversation, sender_id, :send_message) do
      :ok ->
        state

      {:error, reason} ->
        Map.put(state, :error, reason)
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
    # A conversation that has an MLS group takes no plain text (trigger
    # `messages_accept_log_entry`).
    error in Postgrex.Error ->
      if ConversationLog.stale_error?(error) do
        Map.put(state, :error, :stale)
      else
        reraise error, __STACKTRACE__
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
                m.sender_id == ^Ecto.Changeset.get_field(changeset, :sender_id) and
                m.client_message_id == ^client_message_id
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

  @doc """
  Determines if a conversation type requires encryption based on policy configuration.

  ## Examples

      iex> requires_encryption?(:direct)
      true

      iex> requires_encryption?(:self)
      true
  """
  @spec requires_encryption?(atom()) :: boolean()
  def requires_encryption?(conversation_type) when is_atom(conversation_type) do
    ConversationSecurityPolicy.requires_encryption?(conversation_type)
  end

  @doc """
  Serializes a message with its encryption metadata.

  This function takes a message and extracts the encryption metadata from the params
  to store it in the message metadata field. This allows for preserving encryption
  information when messages are stored in the database.

  ## Examples

      iex> serialize_message(%{content: "Hello", encryption_metadata: %{key_id: "KEY_1"}})
      %{content: "Hello", metadata: %{"encryption" => %{"key_id" => "KEY_1"}}}
  """
  @spec serialize_message(map(), Conversation.t() | nil) :: map()
  def serialize_message(params, conversation \\ nil) when is_map(params) do
    start_time = System.monotonic_time()

    with encryption_metadata <- extract_encryption_metadata(params),
         conversation_type <-
           resolve_conversation_type(conversation, params),
         {updated_params, status} <-
           process_encryption_metadata(
             params,
             encryption_metadata,
             conversation_type
           ) do
      # Add conversation type to telemetry metadata
      telemetry_metadata = build_telemetry_metadata(status, conversation_type)

      # Execute telemetry and return result
      execute_serialization_telemetry(start_time, telemetry_metadata)
      updated_params
    end
  end

  # Extracts encryption metadata from params, handling both atom and string keys
  defp extract_encryption_metadata(params) do
    Map.get(params, :encryption_metadata) ||
      Map.get(params, "encryption_metadata")
  end

  # Gets the conversation type based on the conversation_id in params
  defp resolve_conversation_type(
         %Conversation{conversation_type: type},
         _params
       ),
       do: type

  defp resolve_conversation_type(nil, params) do
    conversation_id =
      Map.get(params, :conversation_id) || Map.get(params, "conversation_id")

    if conversation_id do
      case Repo.get(Conversation, conversation_id) do
        %Conversation{conversation_type: type} -> type
        _ -> nil
      end
    else
      nil
    end
  end

  # Processes encryption metadata based on requirements and available data
  defp process_encryption_metadata(
         params,
         encryption_metadata,
         conversation_type
       ) do
    if is_nil(encryption_metadata) && conversation_type &&
         requires_encryption?(conversation_type) do
      # Encryption is required but missing - record warning
      metadata = %{
        warning: :missing_encryption_metadata,
        conversation_type: conversation_type,
        encryption_status: "disabled"
      }

      {params, metadata}
    else
      apply_encryption_metadata(params, encryption_metadata)
    end
  end

  # Applies encryption metadata to params if present
  defp apply_encryption_metadata(params, nil),
    do: {params, %{encryption_status: "disabled"}}

  defp apply_encryption_metadata(params, encryption_metadata) do
    # Normalize metadata keys to strings
    normalized_metadata =
      for {key, value} <- encryption_metadata, into: %{} do
        {to_string(key), value}
      end

    # Store encryption metadata in the message metadata
    existing_metadata = Map.get(params, :metadata, %{})

    updated_params =
      params
      |> Map.put(
        :metadata,
        Map.put(existing_metadata, "encryption", normalized_metadata)
      )

    {updated_params, %{encryption_status: "enabled"}}
  end

  # Builds telemetry metadata including conversation type if available
  defp build_telemetry_metadata(status_metadata, nil), do: status_metadata

  defp build_telemetry_metadata(status_metadata, conversation_type) do
    Map.put(status_metadata, :conversation_type, conversation_type)
  end

  # Executes telemetry for message serialization
  defp execute_serialization_telemetry(start_time, metadata) do
    measurements = %{
      count: 1,
      start_time: start_time,
      end_time: System.monotonic_time(),
      duration_ms:
        System.convert_time_unit(
          System.monotonic_time() - start_time,
          :native,
          :millisecond
        )
    }

    :telemetry.execute(
      @telemetry_prefix ++ [:serialized],
      measurements,
      metadata
    )
  end

  @doc """
  Deserializes a message from the database format to include explicit encryption metadata.

  This function takes a message from the database and extracts any encryption metadata
  stored in the message's metadata field, adding it to a dedicated encryption_metadata field.

  ## Examples

      iex> deserialize_message(%Message{metadata: %{"encryption" => %{"key_id" => "KEY_1"}}})
      {:ok, %{encryption_metadata: %{key_id: "KEY_1"}}}
  """
  @spec deserialize_message(Message.t()) :: {:ok, map()} | {:error, atom()}
  def deserialize_message(%Message{} = message) do
    start_time = System.monotonic_time()

    # Extract encryption metadata if present
    encryption_from_metadata = get_in(message.metadata, ["encryption"])

    # Create the result structure
    {result, encryption_status} =
      if encryption_from_metadata do
        encryption_metadata =
          encryption_from_metadata
          |> Map.take(@allowed_encryption_metadata_keys)
          |> Map.new(fn {key, value} -> {String.to_atom(key), value} end)

        # Build the result with encryption metadata
        deserialized =
          Map.put(message, :encryption_metadata, encryption_metadata)

        {{:ok, deserialized}, "enabled"}
      else
        {{:ok, message}, "disabled"}
      end

    # Extract conversation type for telemetry.
    # The conversation association MUST be preloaded before calling this
    # function. A fallback Repo.get is intentionally not provided here —
    # if the association is not loaded we raise immediately so the N+1
    # surfaces at development time rather than silently in production.
    conversation_type =
      case message.conversation do
        %Conversation{conversation_type: type} ->
          type

        %Ecto.Association.NotLoaded{} ->
          raise ArgumentError,
                "deserialize_message/1 requires :conversation to be preloaded " <>
                  "(message id=#{message.id}). Add :conversation to the preload list " <>
                  "in the caller to avoid N+1 queries."

        _ ->
          nil
      end

    # Prepare telemetry metadata
    telemetry_metadata = %{encryption_status: encryption_status}

    telemetry_metadata =
      if conversation_type do
        Map.put(telemetry_metadata, :conversation_type, conversation_type)
      else
        telemetry_metadata
      end

    # Emit telemetry
    measurements = %{
      count: 1,
      start_time: start_time,
      end_time: System.monotonic_time(),
      duration_ms:
        System.convert_time_unit(
          System.monotonic_time() - start_time,
          :native,
          :millisecond
        )
    }

    :telemetry.execute(
      @telemetry_prefix ++ [:deserialized],
      measurements,
      telemetry_metadata
    )

    result
  end

  @doc """
  Simulates decryption of a message with error handling.

  This is a placeholder function that demonstrates how decryption failures
  should be handled, particularly for telemetry purposes. In a real implementation,
  this would use cryptographic libraries to decrypt the message content.

  ## Examples

      iex> decrypt_message(%Message{content: "VALID_ENCRYPTED_CONTENT"})
      {:ok, %{content: "Decrypted content"}}

      iex> decrypt_message(%Message{content: "INVALID_ENCRYPTED_CONTENT"})
      {:error, :decryption_failure}
  """
  @spec decrypt_message(Message.t()) :: {:ok, map()} | {:error, atom()}
  def decrypt_message(%Message{} = message) do
    start_time = System.monotonic_time()

    # In a real implementation, this would use proper cryptographic algorithms
    # and handle errors when decryption fails

    # Check if the message content contains the word "INVALID" to simulate decryption failure
    if String.contains?(message.content, "INVALID") do
      # Log the error (without sensitive data)
      Logger.error("Decryption failed for message_id=#{message.id}")

      # Emit telemetry for the error, avoiding including sensitive information
      measurements = %{
        count: 1,
        start_time: start_time,
        end_time: System.monotonic_time(),
        duration_ms:
          System.convert_time_unit(
            System.monotonic_time() - start_time,
            :native,
            :millisecond
          )
      }

      telemetry_metadata = %{
        error_code: 603,
        error_type: "decryption_failure",
        message_id: message.id,
        conversation_id: message.conversation_id
        # Note: We deliberately avoid including key_id, ciphertext, etc.
      }

      # Ensure the telemetry event is sent before continuing
      :telemetry.execute(
        @telemetry_prefix ++ [:decryption_error],
        measurements,
        telemetry_metadata
      )

      {:error, :decryption_failure}
    else
      # In a real implementation, actually decrypt the message here
      {:ok, message}
    end
  end

  # Add a new pipeline step for encryption metadata processing
  defp process_encryption_metadata(%{error: _} = state), do: state

  defp process_encryption_metadata(state) do
    updated_params =
      serialize_message(state.params, Map.get(state, :conversation))

    %{state | params: updated_params}
  end
end
