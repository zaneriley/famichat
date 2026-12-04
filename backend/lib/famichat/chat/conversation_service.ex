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
    Accounts.HouseholdMembership,
    Chat.Conversation,
    Chat.ConversationMember,
    Chat.Membership,
    Chat.ConversationSummary
  }

  import Ecto.Query
  require Logger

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
    - `:ambiguous_family` - Multiple shared households exist, so family scope must be chosen explicitly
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
  def create_direct_conversation(user1_id, user2_id)
      when is_binary(user1_id) and is_binary(user2_id) do
    metadata = %{user1_id: user1_id, user2_id: user2_id}

    # Execute the operation within a telemetry span
    :telemetry.span(
      [:famichat, :conversation_service, :create_direct_conversation],
      metadata,
      fn ->
        result = do_create_direct_conversation(user1_id, user2_id)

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
  defp do_create_direct_conversation(user1_id, user2_id) do
    with {:ok, user1} <- get_user(user1_id),
         {:ok, user2} <- get_user(user2_id),
         {:ok, family_id} <- shared_family_id(user1.id, user2.id) do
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

  @doc """
  Returns the users who are members of the given conversation.
  """
  @spec list_members(Conversation.t()) :: [User.t()]
  def list_members(%Conversation{} = conversation) do
    conversation
    |> Membership.members()
    |> Repo.all()
  end

  defp get_user(user_id) do
    case Repo.get(User, user_id) do
      nil -> {:error, :user_not_found}
      user -> {:ok, user}
    end
  end

  defp shared_family_id(user1_id, user2_id) do
    shared_family_ids =
      from(m1 in HouseholdMembership,
        join: m2 in HouseholdMembership,
        on: m1.family_id == m2.family_id,
        where: m1.user_id == ^user1_id and m2.user_id == ^user2_id,
        distinct: true,
        order_by: [asc: m1.family_id],
        limit: 2,
        select: m1.family_id
      )
      |> Repo.all()

    case shared_family_ids do
      [] -> {:error, :different_families}
      [family_id] -> {:ok, family_id}
      [_family_id_one, _family_id_two] -> {:error, :ambiguous_family}
    end
  end

  defp member_of_family?(user_id, family_id) do
    Repo.exists?(
      from m in HouseholdMembership,
        where: m.user_id == ^user_id and m.family_id == ^family_id
    )
  end

  @doc """
  Returns the person's family when they are in exactly one.
  """
  @spec only_family(Ecto.UUID.t()) ::
          {:ok, Ecto.UUID.t()} | {:error, :not_in_family | :ambiguous_family}
  def only_family(user_id) do
    # lexicon:allow HouseholdMembership the schema's name today
    from(m in HouseholdMembership,
      where: m.user_id == ^user_id,
      order_by: [asc: m.inserted_at, asc: m.family_id],
      limit: 2,
      select: m.family_id
    )
    |> Repo.all()
    |> case do
      [] -> {:error, :not_in_family}
      [family_id] -> {:ok, family_id}
      [_one, _two] -> {:error, :ambiguous_family}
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
             create_group_conversation(creator_id, family_id, name),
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
           {:ok, _member} <-
             %ConversationMember{}
             |> ConversationMember.changeset(%{
               conversation_id: conversation.id,
               user_id: member_id
             })
             |> Repo.insert() do
        {:cont, :ok}
      else
        :error -> {:halt, {:error, :invalid}}
        {:error, %Ecto.Changeset{}} -> {:halt, {:error, :not_in_family}}
      end
    end)
  end

  @doc """
  Creates a new group conversation within a family.

  ## Parameters
  - `user_id`: The ID of the user creating the conversation (will be an admin).
  - `family_id`: The ID of the family this conversation belongs to.
  - `name`: The name of the group conversation.
  - `metadata`: Optional map for additional conversation metadata.

  ## Returns
  - `{:ok, Conversation.t()}` - The newly created group conversation with the creator as admin.
  - `{:error, reason}` - An error tuple, e.g., `:user_not_found`, `:family_mismatch`, `:changeset_invalid`.
  """
  @spec create_group_conversation(String.t(), String.t(), String.t(), map()) ::
          {:ok, Conversation.t()} | {:error, atom()}
  def create_group_conversation(user_id, family_id, name, metadata \\ %{}) do
    with {:ok, user} <- get_user(user_id),
         true <-
           member_of_family?(user.id, family_id) || {:error, :family_mismatch} do
      multi =
        Ecto.Multi.new()
        |> Ecto.Multi.insert(:conversation, fn _ ->
          Conversation.create_changeset(%Conversation{}, %{
            family_id: family_id,
            conversation_type: :group,
            metadata: Map.put(metadata, "name", name)
          })
        end)
        |> Ecto.Multi.run(:summary, fn repo, %{conversation: conversation} ->
          repo.insert(%ConversationSummary{
            conversation_id: conversation.id,
            latest_message_seq: 0,
            last_message_at: nil
          })
        end)
        # After the summary: the member row writes the first log row.
        |> Ecto.Multi.insert(:creator, fn %{conversation: conversation} ->
          ConversationMember.changeset(%ConversationMember{}, %{
            conversation_id: conversation.id,
            user_id: user_id,
            role: :admin
          })
        end)
        |> Ecto.Multi.run(:preload_users, fn repo,
                                             %{conversation: conversation} ->
          {:ok, repo.preload(conversation, :members)}
        end)

      case Repo.transaction(multi) do
        {:ok, %{preload_users: conversation}} ->
          {:ok, conversation}

        {:error, failed_operation, reason, failed_changes} ->
          # Log the detailed error for debugging
          Logger.error(
            "Failed to create group conversation: operation #{inspect(failed_operation)}, reason #{inspect(reason)}, changes #{inspect(failed_changes)}"
          )

          # Return a generic error or the specific reason if appropriate
          {:error, transaction_error_atom(reason)}

        # Catch potential Ecto.Changeset errors if Repo.transaction returns it directly
        {:error, changeset} when is_struct(changeset, Ecto.Changeset) ->
          {:error, :changeset_invalid}
      end
    else
      error_reason ->
        # This will handle {:error, :user_not_found} or {:error, :family_mismatch}
        error_reason
    end
  end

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

  # Creates a participant row for each user who is not in the conversation yet.
  defp ensure_direct_participants(repo, conversation, user_ids) do
    query =
      from p in ConversationMember,
        where: p.conversation_id == ^conversation.id,
        select: p.user_id

    existing_participant_ids = repo.all(query)

    all_inserted? =
      user_ids
      |> Enum.uniq()
      |> Enum.reject(&(&1 in existing_participant_ids))
      |> Enum.map(fn user_id ->
        %ConversationMember{}
        |> ConversationMember.changeset(%{
          conversation_id: conversation.id,
          user_id: user_id
        })
        |> repo.insert()
      end)
      |> Enum.all?(&match?({:ok, _participant}, &1))

    if all_inserted? do
      {:ok, conversation}
    else
      {:error, :participant_creation_failed}
    end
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

  defp transaction_error_atom(reason) when is_atom(reason), do: reason
  defp transaction_error_atom(_reason), do: :transaction_failed
end
