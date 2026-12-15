defmodule Famichat.Chat.Membership do
  @moduledoc """
  The one way to ask who is in a conversation (lexicon: "conversation
  member"). Membership is a row in `conversation_members`, for every
  conversation type; the database keeps those rows correct (migrations
  20261204110000 and 20261205100000).

  A refusal emits `[:famichat, :conversation, :authorization_denied]`, so
  probes can be counted. Its metadata holds ids only.
  """

  import Ecto.Query

  alias Famichat.Accounts.User
  alias Famichat.Chat.{Conversation, ConversationMember, Message}
  alias Famichat.Repo

  @denied [:famichat, :conversation, :authorization_denied]

  @doc """
  Fetches a conversation for one of its members.

  An id that is not a UUID, a conversation that does not exist and a person
  who is not a member all give `{:error, :not_found}`, so that the answer does
  not say whether the conversation exists.
  """
  @spec fetch(term(), Ecto.UUID.t()) ::
          {:ok, Conversation.t()} | {:error, :not_found}
  def fetch(conversation_id, user_id) do
    with {:ok, conversation_id} <- Ecto.UUID.cast(conversation_id),
         %Conversation{} = conversation <-
           Repo.one(
             from c in for_user(user_id), where: c.id == ^conversation_id
           ) do
      {:ok, conversation}
    else
      nil ->
        deny(conversation_id, user_id)
        {:error, :not_found}

      :error ->
        {:error, :not_found}
    end
  end

  @doc "Returns the member rows of a conversation with their people, in join order."
  @spec list(Conversation.t()) :: [ConversationMember.t()]
  def list(%Conversation{id: conversation_id}) do
    Repo.all(
      from m in ConversationMember,
        where: m.conversation_id == ^conversation_id,
        order_by: [asc: m.joined_seq, asc: m.inserted_at, asc: m.user_id],
        preload: [:user]
    )
  end

  @doc "Returns a composable query for the members of `conversation`."
  @spec members(Conversation.t()) :: Ecto.Query.t()
  def members(%Conversation{id: conversation_id}) do
    from u in User,
      join: m in ConversationMember,
      on: m.user_id == u.id,
      where: m.conversation_id == ^conversation_id
  end

  @doc """
  The person's own member rows of the given conversations, by conversation
  id. Each row carries the person's settings.
  """
  @spec mine(Ecto.UUID.t(), [Ecto.UUID.t()]) :: %{
          Ecto.UUID.t() => ConversationMember.t()
        }
  def mine(_user_id, []), do: %{}

  def mine(user_id, conversation_ids) do
    Repo.all(
      from m in ConversationMember,
        where: m.user_id == ^user_id and m.conversation_id in ^conversation_ids,
        select: {m.conversation_id, m}
    )
    |> Map.new()
  end

  @doc "Returns a composable query of the conversations the person is a member of."
  @spec for_user(Ecto.UUID.t()) :: Ecto.Query.t()
  def for_user(user_id) do
    from c in Conversation,
      join: m in ConversationMember,
      on: m.conversation_id == c.id,
      where: m.user_id == ^user_id
  end

  @doc """
  Returns a composable query for the messages of a conversation that the
  person may read: none when they are not a member, and from their
  `joined_seq` on when they are (MEM-06). Every read of messages for a
  person goes through this query; `MessageReadBoundaryTest` checks it.
  """
  @spec messages(Ecto.UUID.t() | [Ecto.UUID.t()], Ecto.UUID.t()) ::
          Ecto.Query.t()
  def messages(conversations, user_id) do
    ids = List.wrap(conversations)

    from msg in Message,
      join: m in ConversationMember,
      on:
        m.conversation_id == msg.conversation_id and m.user_id == ^user_id and
          msg.message_seq >= m.joined_seq,
      where: msg.conversation_id in ^ids
  end

  @doc """
  Lock the entry and recipient membership for the dispatch decision.
  The current join interval must include the entry. Mutes affect alerts
  only, so this check must never gate ordinary message delivery.
  """
  @spec alertable?(Ecto.UUID.t(), Ecto.UUID.t(), pos_integer()) :: boolean()
  def alertable?(conversation_id, user_id, seq) do
    true = Repo.in_transaction?()

    query =
      from [message, member] in messages(conversation_id, user_id),
        where:
          message.message_seq == ^seq and message.kind == :application and
            message.sender_id != ^user_id,
        select: member,
        lock: "FOR SHARE"

    case Repo.one(query) do
      nil -> false
      member -> not ConversationMember.muted?(member, DateTime.utc_now())
    end
  end

  # --- live delivery (MEM-07) ---------------------------------------------
  #
  # A live channel asks `reads?/3` before it pushes a row, and closes when it
  # gets `{:removed_from, conversation_id}` on `removal_topic/2`. The model
  # is verification/membership/tla/Removal.tla.

  @doc """
  True when the person may read the row at `seq` now: they are a member, and
  they joined at or before it (MEM-06). A channel asks this before each push,
  so a row from after a removal never reaches the removed person, also when
  the broadcast arrives before the removal notice.
  """
  @spec reads?(Ecto.UUID.t(), Ecto.UUID.t(), integer()) :: boolean()
  def reads?(conversation_id, user_id, seq) when is_integer(seq) do
    Repo.exists?(
      from m in ConversationMember,
        where:
          m.conversation_id == ^conversation_id and m.user_id == ^user_id and
            m.joined_seq <= ^seq
    )
  end

  def reads?(_conversation_id, _user_id, _seq), do: false

  @doc "The PubSub topic on which a person's channel hears of their removal."
  @spec removal_topic(Ecto.UUID.t(), Ecto.UUID.t()) :: String.t()
  def removal_topic(conversation_id, user_id),
    do: "membership:removed:#{conversation_id}:#{user_id}"

  defp notify_removed(:ok, conversation_id, user_id) do
    {:ok, conversation_id} = Ecto.UUID.cast(conversation_id)
    {:ok, user_id} = Ecto.UUID.cast(user_id)

    Phoenix.PubSub.broadcast(
      Famichat.PubSub,
      removal_topic(conversation_id, user_id),
      {:removed_from, conversation_id}
    )

    :ok
  end

  defp notify_removed(result, _conversation_id, _user_id), do: result

  # --- the person's own settings (CNV-06) --------------------------------

  @doc """
  Changes the person's own settings on a conversation (CNV-06): `archived`,
  `pinned`, `muted_until`. Keys left out keep their value. A closed group
  still takes settings: they are the person's, not the group's.
  """
  @spec update_settings(Ecto.UUID.t(), term(), map()) ::
          {:ok, ConversationMember.t()} | {:error, :not_found | :invalid}
  def update_settings(user_id, conversation_id, attrs) when is_map(attrs) do
    acting(user_id, fn ->
      with {:ok, conversation} <- fetch(conversation_id, user_id),
           {:ok, member} <- lock_member(conversation.id, user_id) do
        member
        |> ConversationMember.settings_changeset(attrs)
        |> Repo.update()
        |> invalid_on_error()
      end
    end)
  end

  def update_settings(_user_id, _conversation_id, _attrs),
    do: {:error, :invalid}

  # --- changes to a group's members (MEM-01 to MEM-04) -------------------
  #
  # Only an admin of the group adds, removes or changes a role; any member
  # can leave. The actor's member row is locked FOR SHARE, so a concurrent
  # change to the actor's role waits for this one. The database keeps the
  # rest: same family, one row per person, a group with members keeps an
  # admin, and the first joiner takes over when the last admin leaves.

  @type change_error ::
          :not_found
          | :not_a_group
          | :not_admin
          | :not_member
          | :already_member
          | :not_in_family
          | :last_admin
          | :closed
          | :invalid

  @doc "Adds a person to a group as a member (MEM-01). Only an admin can."
  @spec add(Ecto.UUID.t(), term(), term()) ::
          {:ok, ConversationMember.t()} | {:error, change_error()}
  def add(actor_id, conversation_id, user_id) do
    as_admin(actor_id, conversation_id, fn conversation ->
      with {:ok, user_id} <- cast_id(user_id),
           do: insert(conversation.id, user_id)
    end)
  end

  @doc "Removes a person from a group (MEM-02). Only an admin can."
  @spec remove(Ecto.UUID.t(), term(), term()) :: :ok | {:error, change_error()}
  def remove(actor_id, conversation_id, user_id) do
    actor_id
    |> as_admin(conversation_id, fn conversation ->
      with {:ok, user_id} <- cast_id(user_id),
           do: delete_member(conversation.id, user_id)
    end)
    |> done()
    |> notify_removed(conversation_id, user_id)
  end

  @doc """
  Leaves a group (MEM-03). When the last admin leaves, the member who joined
  first becomes admin; the database does this.
  """
  @spec leave(Ecto.UUID.t(), term()) :: :ok | {:error, change_error()}
  def leave(user_id, conversation_id) do
    user_id
    |> guarded(fn ->
      with {:ok, conversation} <- fetch(conversation_id, user_id),
           :ok <- group(conversation),
           do: delete_member(conversation.id, user_id)
    end)
    |> done()
    |> notify_removed(conversation_id, user_id)
  end

  @doc """
  Sets a member's role (MEM-04). Only an admin can. A group with members
  keeps an admin, so the last admin cannot step down: `:last_admin`.
  """
  @spec set_role(Ecto.UUID.t(), term(), term(), term()) ::
          {:ok, ConversationMember.t()} | {:error, change_error()}
  def set_role(actor_id, conversation_id, user_id, role) do
    as_admin(actor_id, conversation_id, fn conversation ->
      with {:ok, user_id} <- cast_id(user_id),
           {:ok, role} <- cast_role(role),
           do: update_role(conversation.id, user_id, role)
    end)
  end

  @doc """
  Runs `change` with the group as `actor_id`, when the actor is an admin of
  an open group. A closed group takes no admin change (CNV-11): `:closed`.
  Members may still leave it.
  """
  @spec as_admin(
          Ecto.UUID.t(),
          term(),
          (Conversation.t() -> {:ok, result} | {:error, change_error()})
        ) :: {:ok, result} | {:error, change_error()}
        when result: term()
  def as_admin(actor_id, conversation_id, change) do
    guarded(actor_id, fn ->
      with {:ok, conversation} <- fetch(conversation_id, actor_id),
           :ok <- group(conversation),
           :ok <- admin(conversation.id, actor_id),
           :ok <- open(conversation),
           do: change.(conversation)
    end)
  end

  @doc """
  Runs `change` in a transaction as `actor_id`. The database writes one log
  row for each member added or removed in it (MEM-05) and names the actor as
  its sender: `removed` when the actor removes another person, `left` when
  the actor removes themself. Inside the transaction the actor is in the
  setting `famichat.actor`. A commit clears it here and a rollback undoes
  it, so a later change in the same outer transaction does not take it.
  """
  @spec acting(Ecto.UUID.t(), (-> {:ok, result} | {:error, reason})) ::
          {:ok, result} | {:error, reason}
        when result: term(), reason: term()
  def acting(actor_id, change) do
    Repo.transact(fn ->
      set_actor(actor_id)

      with {:ok, _value} = result <- change.() do
        set_actor("")
        result
      end
    end)
  end

  defp set_actor(actor_id) do
    Repo.query!("SELECT set_config('famichat.actor', $1, true)", [actor_id])
  end

  # The shape rule is deferred to commit; checked now, inside the
  # transaction, its refusal is an answer and not a failed commit.
  defp guarded(actor_id, change) do
    acting(actor_id, fn ->
      Repo.query!("SET CONSTRAINTS conversation_members_shape IMMEDIATE")
      change.()
    end)
  rescue
    error in Postgrex.Error ->
      case error.postgres do
        %{constraint: "conversation_members_shape"} -> {:error, :last_admin}
        # The group closed while this change waited (rule 5 of
        # `messages_accept_log_entry`).
        %{pg_code: "CLS01"} -> {:error, :closed}
        _ -> reraise error, __STACKTRACE__
      end
  end

  defp group(%Conversation{conversation_type: :group}), do: :ok
  defp group(_conversation), do: {:error, :not_a_group}

  defp open(%Conversation{closed_at: nil}), do: :ok
  defp open(_conversation), do: {:error, :closed}

  defp admin(conversation_id, user_id) do
    role =
      Repo.one(
        from m in ConversationMember,
          where:
            m.conversation_id == ^conversation_id and m.user_id == ^user_id,
          lock: "FOR SHARE",
          select: m.role
      )

    if role == :admin, do: :ok, else: {:error, :not_admin}
  end

  @doc """
  Writes one member row: the one way to put a person in a conversation.
  The database refuses a person outside the conversation's family
  (`:not_in_family`) and a second row (`:already_member`). It does not check
  who acts: `add/3` does, and so do the functions that start a
  conversation.
  """
  @spec insert(Ecto.UUID.t(), Ecto.UUID.t(), :admin | :member) ::
          {:ok, ConversationMember.t()}
          | {:error, :not_in_family | :already_member | :invalid}
  def insert(conversation_id, user_id, role \\ :member) do
    %ConversationMember{}
    |> ConversationMember.changeset(%{
      conversation_id: conversation_id,
      user_id: user_id,
      role: role
    })
    |> Repo.insert()
    |> case do
      {:ok, member} -> {:ok, member}
      {:error, changeset} -> {:error, insert_error(changeset)}
    end
  end

  defp update_role(conversation_id, user_id, role) do
    case Repo.update_all(
           from(m in ConversationMember,
             where:
               m.conversation_id == ^conversation_id and m.user_id == ^user_id,
             select: m
           ),
           set: [role: role, updated_at: DateTime.utc_now()]
         ) do
      {1, [member]} -> {:ok, member}
      {0, _} -> {:error, :not_member}
    end
  end

  defp delete_member(conversation_id, user_id) do
    case Repo.delete_all(
           from m in ConversationMember,
             where:
               m.conversation_id == ^conversation_id and m.user_id == ^user_id
         ) do
      {1, _} -> {:ok, :removed}
      {0, _} -> {:error, :not_member}
    end
  end

  defp lock_member(conversation_id, user_id) do
    Repo.one(
      from m in ConversationMember,
        where: m.conversation_id == ^conversation_id and m.user_id == ^user_id,
        lock: "FOR UPDATE"
    )
    |> case do
      nil -> {:error, :not_found}
      member -> {:ok, member}
    end
  end

  defp invalid_on_error({:ok, member}), do: {:ok, member}
  defp invalid_on_error({:error, %Ecto.Changeset{}}), do: {:error, :invalid}

  defp done({:ok, _}), do: :ok
  defp done(error), do: error

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid}
    end
  end

  defp cast_role(role) when role in [:admin, :member], do: {:ok, role}
  defp cast_role("admin"), do: {:ok, :admin}
  defp cast_role("member"), do: {:ok, :member}
  defp cast_role(_role), do: {:error, :invalid}

  defp insert_error(%Ecto.Changeset{errors: errors}) do
    cond do
      Keyword.has_key?(errors, :user_id) -> :not_in_family
      Keyword.has_key?(errors, :conversation_id) -> :already_member
      true -> :invalid
    end
  end

  defp deny(conversation_id, user_id) do
    :telemetry.execute(@denied, %{count: 1}, %{
      conversation_id: conversation_id,
      user_id: user_id,
      reason: :not_member
    })
  end
end
