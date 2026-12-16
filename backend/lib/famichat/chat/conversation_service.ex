defmodule Famichat.Chat.ConversationService do
  @moduledoc """
  Provides service functions for managing conversations.

  ## Key Responsibilities

  - Direct/self conversation creation with conflict prevention
  - Family membership validation
  - Conversation listing with efficient preloading
  - Transactional integrity for conversation operations

  ## Core Concepts

  1. **Direct Conversations**: Private 1:1 chats between family members
  2. **Self Conversations**: Personal message threads (user ↔ themselves)
  3. **Family Boundary**: All participants must share the same family ID

  ## Telemetry Events

  Emits events via `[:famichat, :conversation_service, :create_direct_conversation]` with measurements:
  - `:duration` - Time taken to execute the operation
  Metadata:
  - `:result` - "created" or "error"
  - `:user1_id`, `:user2_id` - Participant IDs

  ## Example Usage

      {:ok, conv} = ConversationService.create_direct_conversation(user1_id, user2_id)
  """

  alias Famichat.{
    Repo,
    Accounts.User,
    Accounts.FamilyMember,
    Chat.Conversation,
    Chat.Membership,
    Chat.ConversationSummary
  }

  import Ecto.Query

  @doc """
  Creates a validated conversation between two users with conflict prevention.

  ## Flow

  1. Validate user existence
  2. Verify family membership
  3. Check for existing conversation
  4. Create new conversation if needed
  5. Create participants if needed
  6. Preload associations

  ## Parameters

    - user1_id: Binary ID for initiating user
    - user2_id: Binary ID for receiving user (can match user1_id for self-conversation)

  ## Returns

    - `{:ok, Conversation.t()}` - Created/existing conversation with explicit users preloaded
    - `{:error, reason}` - Tuple with error atom

  ## Errors

    - `:user_not_found` - Missing user records
    - `:different_families` - Cross-family conversation attempt
    - `:ambiguous_family` - Multiple shared families exist, so family scope must be chosen explicitly
    - `:changeset_invalid` - Validation failures

  ## Examples

      # Successful direct conversation
      {:ok, conv} = create_direct_conversation(uuid1, uuid2)

      # Self-conversation
      {:ok, conv} = create_direct_conversation(uuid1, uuid1)

      # Cross-family error
      {:error, :different_families} = create_direct_conversation(uuid1, uuid3)
  """
  @spec create_direct_conversation(String.t(), String.t()) ::
          {:ok, Conversation.t()}
          | {:error,
             :user_not_found
             | :different_families
             | :ambiguous_family
             | :participant_creation_failed
             | term()}
  def create_direct_conversation(user1_id, user2_id),
    do: create_direct_conversation(user1_id, user2_id, nil)

  @spec create_direct_conversation(String.t(), String.t(), Ecto.UUID.t() | nil) ::
          {:ok, Conversation.t()} | {:error, term()}
  def create_direct_conversation(user1_id, user2_id, scope)
      when is_binary(user1_id) and is_binary(user2_id) do
    metadata = %{user1_id: user1_id, user2_id: user2_id}

    # Execute the operation within a telemetry span
    :telemetry.span(
      [:famichat, :conversation_service, :create_direct_conversation],
      metadata,
      fn ->
        result = do_create_direct_conversation(user1_id, user2_id, scope)

        # Determine the result status for metadata
        metadata_with_result =
          case result do
            {:ok, _} -> Map.put(metadata, :result, "created")
            {:error, _} -> Map.put(metadata, :result, "error")
          end

        # Return the result and the metadata
        {result, metadata_with_result}
      end
    )
  end

  # Private implementation of create_direct_conversation without telemetry
  defp do_create_direct_conversation(user1_id, user2_id, scope) do
    with {:ok, user1} <- get_user(user1_id),
         {:ok, user2} <- get_user(user2_id),
         {:ok, family_id} <- shared_family_id(user1.id, user2.id, scope) do
      direct_key =
        Conversation.compute_direct_key(user1.id, user2.id, family_id)

      # Create a new Multi for the transaction
      multi =
        Ecto.Multi.new()
        |> Ecto.Multi.run(:existing, fn repo, _changes ->
          query =
            from c in Conversation,
              where:
                c.direct_key == ^direct_key and c.conversation_type == ^:direct

          {:ok, repo.one(query)}
        end)
        |> Ecto.Multi.run(:create, fn repo, %{existing: existing} ->
          ensure_direct_conversation(repo, existing, family_id, direct_key)
        end)
        |> Ecto.Multi.run(:participants, fn repo, %{create: conversation} ->
          ensure_direct_participants(repo, conversation, [user1.id, user2.id])
        end)
        |> Ecto.Multi.run(:summary, fn repo, changes ->
          ensure_direct_summary(repo, changes)
        end)
        |> Ecto.Multi.run(:preload, fn repo, %{participants: conversation} ->
          {:ok, repo.preload(conversation, :members)}
        end)

      case Repo.transaction(multi) do
        {:ok, %{preload: conversation}} ->
          {:ok, conversation}

        {:error, _op, reason, _changes} ->
          {:error, reason}
      end
    else
      error -> error
    end
  end

  defp get_user(user_id) do
    case Repo.get(User, user_id) do
      nil -> {:error, :user_not_found}
      user -> {:ok, user}
    end
  end

  defp shared_family_id(user1_id, user2_id, scope) do
    query =
      from(m1 in FamilyMember,
        join: m2 in FamilyMember,
        on: m1.family_id == m2.family_id,
        where: m1.user_id == ^user1_id and m2.user_id == ^user2_id,
        distinct: true,
        order_by: [asc: m1.family_id],
        limit: 2,
        select: m1.family_id
      )

    query =
      if scope, do: from(m in query, where: m.family_id == ^scope), else: query

    case Repo.all(query) do
      [] -> {:error, :different_families}
      [family_id] -> {:ok, family_id}
      [_family_id_one, _family_id_two] -> {:error, :ambiguous_family}
    end
  end

  @doc """
  Starts a group with a name and members (CNV-02). The creator is its admin;
  everyone else is a member. Every member must be in the family: the
  database refuses anyone else (`:not_in_family`).
  """
  @spec create_group(Ecto.UUID.t(), Ecto.UUID.t(), String.t(), [term()]) ::
          {:ok, Conversation.t()} | {:error, atom()}
  def create_group(creator_id, family_id, name, member_ids) do
    Membership.acting(creator_id, fn ->
      with {:ok, conversation} <-
             insert_group(creator_id, family_id, name),
           :ok <- add_members(conversation, member_ids, creator_id) do
        {:ok, Repo.preload(conversation, :members, force: true)}
      end
    end)
  end

  @doc """
  Renames a group (CNV-07). Only an admin of an open group can. The
  database writes one `renamed` row to the log (MEM-05). The same name again
  changes nothing and writes no row.
  """
  @spec rename_group(Ecto.UUID.t(), term(), term()) ::
          {:ok, Conversation.t()} | {:error, Membership.change_error()}
  def rename_group(actor_id, conversation_id, name) do
    with {:ok, name} <- valid_name(name) do
      Membership.as_admin(actor_id, conversation_id, fn conversation ->
        conversation
        |> Ecto.Changeset.change(
          metadata: Map.put(conversation.metadata, "name", name)
        )
        |> Repo.update()
      end)
    end
  end

  @doc """
  Closes a group (CNV-11). Only an admin can, one time. The database writes
  one `closed` row to the log, and after it takes no new entry but a person
  leaving: no message, commit, member or rename.
  """
  @spec close_group(Ecto.UUID.t(), term()) ::
          {:ok, Conversation.t()} | {:error, Membership.change_error()}
  def close_group(actor_id, conversation_id) do
    Membership.as_admin(actor_id, conversation_id, fn conversation ->
      conversation
      |> Ecto.Changeset.change(closed_at: DateTime.utc_now())
      |> Repo.update()
    end)
  end

  defp valid_name(name) do
    case Conversation.group_name(name) do
      {:ok, name} -> {:ok, name}
      {:error, :invalid_name} -> {:error, :invalid}
    end
  end

  defp add_members(conversation, member_ids, creator_id) do
    member_ids
    |> Enum.uniq()
    |> Enum.reject(&(&1 == creator_id))
    |> Enum.reduce_while(:ok, fn member_id, :ok ->
      with {:ok, member_id} <- Ecto.UUID.cast(member_id),
           {:ok, _member} <- Membership.insert(conversation.id, member_id) do
        {:cont, :ok}
      else
        :error -> {:halt, {:error, :invalid}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # The group row, its summary and its admin. Runs inside create_group/4,
  # which holds the transaction and names the actor. The database refuses a
  # creator outside the family (`:not_in_family`).
  defp insert_group(creator_id, family_id, name) do
    with {:ok, conversation} <-
           %Conversation{}
           |> Conversation.create_changeset(%{
             family_id: family_id,
             conversation_type: :group,
             metadata: %{"name" => name}
           })
           |> Repo.insert()
           |> invalid_on_error(),
         {:ok, _summary} <-
           Repo.insert(%ConversationSummary{
             conversation_id: conversation.id,
             latest_message_seq: 0,
             last_message_at: nil
           }),
         # After the summary: the member row writes the first log row.
         {:ok, _admin} <- Membership.insert(conversation.id, creator_id, :admin) do
      {:ok, conversation}
    end
  end

  defp invalid_on_error({:ok, row}), do: {:ok, row}
  defp invalid_on_error({:error, %Ecto.Changeset{}}), do: {:error, :invalid}

  # Private helper functions
  defp ensure_direct_conversation(_repo, %Conversation{} = existing, _, _),
    do: {:ok, existing}

  defp ensure_direct_conversation(repo, nil, family_id, direct_key) do
    attrs = %{
      family_id: family_id,
      conversation_type: :direct,
      direct_key: direct_key,
      metadata: %{}
    }

    repo.insert(Conversation.create_changeset(%Conversation{}, attrs))
  end

  # Adds each person who is not in the conversation yet.
  defp ensure_direct_participants(repo, conversation, user_ids) do
    existing =
      repo.all(from u in Membership.members(conversation), select: u.id)

    user_ids
    |> Enum.uniq()
    |> Enum.reject(&(&1 in existing))
    |> Enum.reduce_while({:ok, conversation}, fn user_id, ok ->
      case Membership.insert(conversation.id, user_id) do
        {:ok, _member} -> {:cont, ok}
        {:error, _reason} -> {:halt, {:error, :participant_creation_failed}}
      end
    end)
  end

  defp ensure_direct_summary(repo, %{existing: nil, create: conversation}) do
    repo.insert(%ConversationSummary{
      conversation_id: conversation.id,
      latest_message_seq: 0,
      last_message_at: nil
    })
  end

  # Conversation already existed, summary should already exist too.
  defp ensure_direct_summary(_repo, _changes), do: {:ok, :skipped}
end
