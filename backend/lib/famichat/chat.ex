defmodule Famichat.Chat do
  @moduledoc """
  The Chat context.
  """

  use Boundary,
    top_level?: true,
    exports: [
      # Schema structs used by web layer and other domains
      Conversation,
      ConversationMember,
      ConversationSummary,
      Family,
      KeyPackage,
      Membership,
      Progress,
      Message,
      Self,
      UserReadCursor,
      # The MLS delivery service (ADR 013)
      Blobs,
      ConversationLog,
      KeyPackages,
      MlsHeader,
      Roster,
      # Service modules used by web layer and other domains
      Appearance,
      ConversationService,
      MessageRateLimiter,
      MessageService,
      # OTP processes referenced by Application supervisor
      BlobSweeper,
      OrphanFamilyReaper
    ],
    deps: [
      Famichat,
      Famichat.Accounts,
      Famichat.Auth.FamilyMembers,
      Famichat.Auth.Identity,
      Famichat.Auth.Sessions
    ]

  import Ecto.Query, warn: false
  alias Famichat.Repo
  alias Famichat.Accounts
  alias Famichat.Chat.Family
  alias Famichat.Accounts.User
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Auth.Identity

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
    FamilyMembers.upsert_membership(user_id, family_id, role)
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
  alias Famichat.Chat.ConversationMember
  alias Famichat.Chat.Membership

  @doc """
  Lists the conversations the user is a member of.

  `opts[:preload]` names associations to preload.
  """
  @spec list_conversations(Ecto.UUID.t(), keyword()) :: [Conversation.t()]
  def list_conversations(user_id, opts \\ []) do
    user_id
    |> Membership.for_user()
    |> Repo.all()
    |> Repo.preload(opts[:preload] || [])
  end

  ## Read helpers for the web layer
  #
  # The web layer must not call `Famichat.Repo`. These functions are the
  # queries it needs.

  alias Famichat.Chat.{
    ConversationSummary,
    Message,
    UserReadCursor
  }

  alias Famichat.Accounts.FamilyMember

  @doc "Returns the conversation with the given id, or `nil`."
  @spec get_conversation(Ecto.UUID.t()) :: Conversation.t() | nil
  def get_conversation(id), do: Repo.get(Conversation, id)

  @doc "Returns the family with the given id, or `nil`."
  @spec get_family(Ecto.UUID.t()) :: Family.t() | nil
  def get_family(id), do: Repo.get(Family, id)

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
  Moves the user's private position for a conversation forward to `message_seq`.
  The cursor never moves backward, and never past the latest seq of the
  conversation (SIG-03): an ack for a seq that does not exist yet must not
  hide the messages that come later.
  """
  @spec advance_read_cursor(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer()) ::
          :ok | {:error, :cursor_write_failed}
  def advance_read_cursor(user_id, conversation_id, message_seq) do
    sql = """
    INSERT INTO user_read_cursors (user_id, conversation_id, last_acked_seq, updated_at)
    VALUES (
      $1,
      $2,
      LEAST(
        $3,
        COALESCE(
          (SELECT latest_message_seq FROM conversation_summaries
           WHERE conversation_id = $2),
          0
        )
      ),
      $4
    )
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

  @doc "Returns a map of conversation id to the user's reading position."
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

  @spec read_position(Ecto.UUID.t(), Ecto.UUID.t()) :: non_neg_integer()
  def read_position(person, chat) do
    # lexicon:allow read_cursor existing persistence function
    case read_cursors(person, [chat]) do
      # lexicon:allow last_acked_seq legacy column
      %{^chat => row} -> row.last_acked_seq
      _ -> 0
    end
  end

  @doc "Incoming application entries only. Devices resolve encrypted revisions and file parts."
  @spec unread_estimates(Ecto.UUID.t(), [Ecto.UUID.t()]) :: map()
  def unread_estimates(person, chats) do
    Repo.all(
      from m in Message,
        join: member in ConversationMember,
        on:
          member.conversation_id == m.conversation_id and
            member.user_id == ^person,
        left_join: pos in UserReadCursor,
        on: pos.user_id == ^person and pos.conversation_id == m.conversation_id,
        where:
          m.conversation_id in ^chats and m.kind == :application and
            m.sender_id != ^person,
        where: m.message_seq >= member.joined_seq,
        # lexicon:allow last_acked_seq legacy column
        where: m.message_seq > coalesce(pos.last_acked_seq, 0),
        group_by: m.conversation_id,
        select: {m.conversation_id, count(m.id)}
    )
    |> Map.new()
  end

  @doc "Loads the sender of a message."
  @spec preload_sender(Message.t()) :: Message.t()
  def preload_sender(%Message{} = message), do: Repo.preload(message, :sender)

  @doc """
  Returns the conversations in a family that the user can see, newest first:
  those where the user is a member, the family conversation among them.
  """
  @spec list_family_conversations(Ecto.UUID.t(), Ecto.UUID.t()) :: [
          Conversation.t()
        ]
  def list_family_conversations(user_id, family_id) do
    Repo.all(
      from c in Membership.for_user(user_id),
        where: c.family_id == ^family_id,
        order_by: [desc: c.inserted_at]
    )
  end

  @doc "Returns `%{id, username}` for each member of a family except one user."
  @spec list_other_family_members(Ecto.UUID.t(), Ecto.UUID.t()) :: [
          %{id: Ecto.UUID.t(), username: String.t() | nil}
        ]
  def list_other_family_members(family_id, user_id) do
    from(u in User,
      join: m in FamilyMember,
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
