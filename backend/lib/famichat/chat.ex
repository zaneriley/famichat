defmodule Famichat.Chat do
  @moduledoc """
  The Chat context.
  """

  use Boundary,
    top_level?: true,
    exports: [
      # Schema structs used by web layer and other domains
      Conversation,
      ConversationAccess,
      ConversationParticipant,
      ConversationSummary,
      Family,
      KeyPackage,
      Message,
      Self,
      UserReadCursor,
      # The MLS delivery service (ADR 013)
      ConversationLog,
      KeyPackages,
      MlsHeader,
      Roster,
      # Service modules used by web layer and other domains
      ConversationQueries,
      ConversationSecurityPolicy,
      ConversationService,
      ConversationVisibilityService,
      MessageRateLimiter,
      MessageService,
      # OTP processes referenced by Application supervisor
      OrphanFamilyReaper
    ],
    deps: [
      Famichat,
      Famichat.Accounts,
      Famichat.Auth.Households,
      Famichat.Auth.Identity
    ]

  import Ecto.Query, warn: false
  alias Famichat.Repo
  alias Famichat.Accounts
  alias Famichat.Chat.Family
  alias Famichat.Accounts.User
  alias Famichat.Auth.Households
  alias Famichat.Auth.Identity

  @doc """
  Returns the list of families.

  ## Examples

      iex> list_families()
      [%Family{}, ...]

  """
  def list_families do
    Repo.all(Family)
  end

  @doc """
  Gets a single family.

  Raises `Ecto.NoResultsError` if the Family does not exist.

  ## Examples

      iex> get_family!(123)
      %Family{}

      iex> get_family!(456)
      ** (Ecto.NoResultsError)

  """
  def get_family!(id), do: Repo.get!(Family, id)

  @doc """
  Creates a family.

  ## Examples

      iex> create_family(%{field: value})
      {:ok, %Family{}}

      iex> create_family(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def create_family(attrs \\ %{}) do
    attrs =
      attrs
      |> Map.new()
      |> maybe_put_family_community_id()

    %Family{}
    |> Family.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Returns the list of users.

  ## Examples

      iex> list_users()
      [%User{}, ...]

  """
  def list_users do
    Repo.all(User)
  end

  @doc """
  Gets a single user.

  Raises `Ecto.NoResultsError` if the User does not exist.

  ## Examples

      iex> get_user!(123)
      %User{}

      iex> get_user!(456)
      ** (Ecto.NoResultsError)

  """
  def get_user!(id), do: Repo.get!(User, id)

  @doc """
  Creates a user.

  ## Parameters
    * `attrs` - Map of attributes for the user

  ## Returns
    * `{:ok, user}` - The created user
    * `{:error, changeset}` - If the user is invalid
    * `{:error, :invalid_input}` - If the input is invalid

  ## Examples

      iex> create_user(%{field: value})
      {:ok, %User{}}

      iex> create_user(%{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  @spec create_user(map()) ::
          {:ok, User.t()}
          | {:error, Ecto.Changeset.t()}
          | {:error, :invalid_input}
  def create_user(attrs) when is_map(attrs) do
    family_id = Map.get(attrs, :family_id) || Map.get(attrs, "family_id")
    role = Map.get(attrs, :role) || Map.get(attrs, "role")
    community_id = resolve_user_community_id(attrs, family_id)

    user_attrs =
      attrs
      |> Map.drop([:family_id, :role, "family_id", "role"])
      |> Identity.permit_user_attrs()
      |> Map.put(:community_id, community_id)

    normalized_role = normalize_role(role)

    Repo.transaction(fn ->
      with {:ok, user} <- Identity.ensure_user(user_attrs),
           {:ok, _} <- ensure_membership(user.id, family_id, normalized_role) do
        user
      else
        {:error, %Ecto.Changeset{} = changeset} ->
          Repo.rollback(changeset)

        {:error, :username_required} ->
          Repo.rollback(User.changeset(%User{}, user_attrs))

        {:error, reason} ->
          Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, user} -> {:ok, user}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
      {:error, reason} -> {:error, reason}
    end
  end

  def create_user(_), do: {:error, :invalid_input}

  defp resolve_user_community_id(attrs, family_id) do
    explicit =
      Map.get(attrs, :community_id) ||
        Map.get(attrs, "community_id")

    cond do
      is_binary(family_id) ->
        case Repo.get(Family, family_id) do
          %Family{community_id: community_id} when is_binary(community_id) ->
            community_id

          _ ->
            explicit || Accounts.current_community!().id
        end

      is_binary(explicit) ->
        explicit

      true ->
        Accounts.current_community!().id
    end
  end

  defp maybe_put_family_community_id(attrs) do
    if Map.has_key?(attrs, :community_id) or Map.has_key?(attrs, "community_id") do
      attrs
    else
      Map.put(attrs, :community_id, Accounts.current_community!().id)
    end
  end

  defp ensure_membership(_user_id, nil, _role), do: {:ok, :skipped}

  defp ensure_membership(user_id, family_id, role) do
    Households.upsert_membership(user_id, family_id, role)
  end

  @doc """
  Updates a user.

  ## Examples

      iex> update_user(user, %{field: new_value})
      {:ok, %User{}}

      iex> update_user(user, %{field: bad_value})
      {:error, %Ecto.Changeset{}}

  """
  def update_user(%User{} = user, attrs) do
    user
    |> User.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Deletes a user.

  ## Examples

      iex> delete_user(user)
      {:ok, %User{}}

      iex> delete_user(user)
      {:error, %Ecto.Changeset{}}

  """
  def delete_user(%User{} = user) do
    Repo.delete(user)
  end

  @doc """
  Returns an `%Ecto.Changeset{}` for tracking user changes.

  ## Examples

      iex> change_user(user)
      %Ecto.Changeset{data: %User{}}

  """
  def change_user(%User{} = user, attrs \\ %{}) do
    User.changeset(user, attrs)
  end

  defp normalize_role(:admin), do: :admin
  defp normalize_role(:member), do: :member
  defp normalize_role("admin"), do: :admin
  defp normalize_role("member"), do: :member
  defp normalize_role(_), do: :member

  ## Conversation Visibility

  alias Famichat.Chat.ConversationService

  @doc """
  Creates a direct conversation between two users.

  Delegates to `Famichat.Chat.ConversationService.create_direct_conversation/2`.
  """
  defdelegate create_direct_conversation(user1_id, user2_id),
    to: ConversationService

  alias Famichat.Chat.Conversation
  alias Famichat.Chat.ConversationSecurityRevocationLifecycle
  alias Famichat.Chat.ConversationVisibilityService

  @doc """
  Hides a conversation for a specific user.

  ## Parameters
    - conversation_id: The ID of the conversation to hide
    - user_id: The ID of the user hiding the conversation

  ## Returns
    - {:ok, %Conversation{}} - The updated conversation with the user added to hidden_by_users
    - {:error, :not_found} - If the conversation doesn't exist
    - {:error, %Ecto.Changeset{}} - If the update failed
  """
  @spec hide_conversation(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Conversation.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def hide_conversation(conversation_id, user_id) do
    ConversationVisibilityService.hide_conversation(conversation_id, user_id)
  end

  @doc """
  Unhides a conversation for a specific user.

  ## Parameters
    - conversation_id: The ID of the conversation to unhide
    - user_id: The ID of the user unhiding the conversation

  ## Returns
    - {:ok, %Conversation{}} - The updated conversation with the user removed from hidden_by_users
    - {:error, :not_found} - If the conversation doesn't exist
    - {:error, %Ecto.Changeset{}} - If the update failed
  """
  @spec unhide_conversation(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, Conversation.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def unhide_conversation(conversation_id, user_id) do
    ConversationVisibilityService.unhide_conversation(conversation_id, user_id)
  end

  @doc """
  Lists all non-hidden conversations for a specific user.

  ## Parameters
    - user_id: The ID of the user
    - opts: Optional parameters
      - :preload - List of associations to preload

  ## Returns
    - List of conversations that aren't hidden by the user
  """
  @spec list_visible_conversations(Ecto.UUID.t(), keyword()) :: [
          Conversation.t()
        ]
  def list_visible_conversations(user_id, opts \\ []) do
    ConversationVisibilityService.list_visible_conversations(user_id, opts)
  end

  @doc """
  Stages conversation-security revocation intents for all conversations that include the client.

  The operation is idempotent per `{conversation_id, revocation_ref}` and writes
  revocation journal rows in `:pending_commit` state.

  `revocation_ref` is an idempotency key and must be stable across retries
  (for example, do not include timestamps).
  """
  @spec stage_client_revocation(String.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), map()}
  def stage_client_revocation(client_id, revocation_ref, attrs \\ %{}) do
    ConversationSecurityRevocationLifecycle.stage_client_revocation(
      client_id,
      revocation_ref,
      attrs
    )
  end

  @doc """
  Stages conversation-security revocation intents for all conversations that include the user.

  The operation is idempotent per `{conversation_id, revocation_ref}` and writes
  revocation journal rows in `:pending_commit` state.

  `revocation_ref` is an idempotency key and must be stable across retries
  (for example, do not include timestamps).
  """
  @spec stage_user_revocation(Ecto.UUID.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), map()}
  def stage_user_revocation(user_id, revocation_ref, attrs \\ %{}) do
    ConversationSecurityRevocationLifecycle.stage_user_revocation(
      user_id,
      revocation_ref,
      attrs
    )
  end

  @doc """
  Seals a staged revocation for a conversation once commit/epoch outcome is known.

  Requires a non-negative `committed_epoch` when transitioning from
  `:in_progress`/`:pending_commit` to `:completed`.
  """
  @spec complete_conversation_revocation(Ecto.UUID.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), map()}
  def complete_conversation_revocation(
        conversation_id,
        revocation_ref,
        attrs \\ %{}
      ) do
    ConversationSecurityRevocationLifecycle.complete_conversation_revocation(
      conversation_id,
      revocation_ref,
      attrs
    )
  end

  @doc """
  Marks a staged revocation as failed with an explicit error code.

  Required attrs for state transition: `error_code`.
  """
  @spec fail_conversation_revocation(Ecto.UUID.t(), String.t(), map()) ::
          {:ok, map()} | {:error, atom(), map()}
  def fail_conversation_revocation(
        conversation_id,
        revocation_ref,
        attrs \\ %{}
      ) do
    ConversationSecurityRevocationLifecycle.fail_conversation_revocation(
      conversation_id,
      revocation_ref,
      attrs
    )
  end

  ## Read helpers for the web layer
  #
  # The web layer must not call `Famichat.Repo`. These functions are the
  # queries it needs.

  alias Famichat.Chat.{
    ConversationParticipant,
    ConversationQueries,
    ConversationSummary,
    Message,
    UserReadCursor
  }

  alias Famichat.Accounts.HouseholdMembership

  @doc "Returns the conversation with the given id, or `nil`."
  @spec get_conversation(Ecto.UUID.t()) :: Conversation.t() | nil
  def get_conversation(id), do: Repo.get(Conversation, id)

  @doc "Returns the family with the given id, or `nil`."
  @spec get_family(Ecto.UUID.t()) :: Family.t() | nil
  def get_family(id), do: Repo.get(Family, id)

  @doc "Returns `true` when the user is a member of the conversation."
  @spec conversation_member?(Conversation.t(), Ecto.UUID.t()) :: boolean()
  def conversation_member?(%Conversation{} = conversation, user_id) do
    conversation
    |> ConversationQueries.members()
    |> where([u], u.id == ^user_id)
    |> Repo.exists?()
  end

  @doc """
  Returns the `message_seq` of a message in a conversation, or `nil` when the
  conversation has no such message.
  """
  @spec message_seq(Ecto.UUID.t(), Ecto.UUID.t()) :: integer() | nil
  def message_seq(conversation_id, message_id) do
    from(m in Message,
      where: m.id == ^message_id and m.conversation_id == ^conversation_id,
      select: m.message_seq
    )
    |> Repo.one()
  end

  @doc """
  Moves the user's read cursor for a conversation forward to `message_seq`.
  The cursor never moves backward.
  """
  @spec advance_read_cursor(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer()) ::
          :ok | {:error, :cursor_write_failed}
  def advance_read_cursor(user_id, conversation_id, message_seq) do
    sql = """
    INSERT INTO user_read_cursors (user_id, conversation_id, last_acked_seq, updated_at)
    VALUES ($1, $2, $3, $4)
    ON CONFLICT (user_id, conversation_id)
    DO UPDATE SET
      last_acked_seq = GREATEST(user_read_cursors.last_acked_seq, EXCLUDED.last_acked_seq),
      updated_at = EXCLUDED.updated_at
    """

    # Raw SQL parameters require binary UUIDs, not string representations.
    {:ok, user_id_bin} = Ecto.UUID.dump(user_id)
    {:ok, conv_id_bin} = Ecto.UUID.dump(conversation_id)
    params = [user_id_bin, conv_id_bin, message_seq, DateTime.utc_now()]

    case Repo.query(sql, params) do
      {:ok, _result} -> :ok
      {:error, _reason} -> {:error, :cursor_write_failed}
    end
  end

  @doc "Returns a map of conversation id to its summary."
  @spec conversation_summaries([Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => ConversationSummary.t()
        }
  def conversation_summaries([]), do: %{}

  def conversation_summaries(conversation_ids) do
    from(cs in ConversationSummary,
      where: cs.conversation_id in ^conversation_ids,
      select: {cs.conversation_id, cs}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Returns a map of conversation id to the user's read cursor."
  @spec read_cursors(Ecto.UUID.t(), [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => UserReadCursor.t()
        }
  def read_cursors(_user_id, []), do: %{}

  def read_cursors(user_id, conversation_ids) do
    from(urc in UserReadCursor,
      where:
        urc.user_id == ^user_id and urc.conversation_id in ^conversation_ids,
      select: {urc.conversation_id, urc}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc "Loads the sender of a message."
  @spec preload_sender(Message.t()) :: Message.t()
  def preload_sender(%Message{} = message), do: Repo.preload(message, :sender)

  @doc """
  Returns the conversations in a family that the user can see, newest first:
  those where the user is a participant, plus the family conversation.
  """
  @spec list_family_conversations(Ecto.UUID.t(), Ecto.UUID.t()) :: [
          Conversation.t()
        ]
  def list_family_conversations(user_id, family_id) do
    explicit_ids =
      from p in ConversationParticipant,
        join: c in Conversation,
        on: c.id == p.conversation_id,
        where: p.user_id == ^user_id and c.family_id == ^family_id,
        select: p.conversation_id

    implicit_ids =
      from c in Conversation,
        join: m in HouseholdMembership,
        on: m.family_id == c.family_id,
        where:
          c.conversation_type == :family and
            m.user_id == ^user_id and
            c.family_id == ^family_id,
        select: c.id

    query =
      from c in Conversation,
        distinct: true,
        where:
          c.id in subquery(explicit_ids) or
            c.id in subquery(implicit_ids),
        order_by: [desc: c.inserted_at]

    Repo.all(query)
  end

  @doc "Returns `%{id, username}` for each member of a family except one user."
  @spec list_other_family_members(Ecto.UUID.t(), Ecto.UUID.t()) :: [
          %{id: Ecto.UUID.t(), username: String.t() | nil}
        ]
  def list_other_family_members(family_id, user_id) do
    from(u in User,
      join: m in HouseholdMembership,
      on: m.user_id == u.id,
      where: m.family_id == ^family_id and u.id != ^user_id,
      select: %{id: u.id, username: u.username}
    )
    |> Repo.all()
  end

  @doc "Returns each family with its member count, oldest first."
  @spec list_families_with_member_counts() :: [map()]
  def list_families_with_member_counts do
    from(f in Family,
      left_join: m in assoc(f, :memberships),
      group_by: f.id,
      select: %{
        id: f.id,
        name: f.name,
        member_count: count(m.id),
        inserted_at: f.inserted_at
      },
      order_by: [asc: f.inserted_at]
    )
    |> Repo.all()
  end
end
