defmodule Famichat.Chat.Conversation do
  @moduledoc """
  Schema and changeset for the `Conversation` model.

  Represents a conversation between users in Famichat. Supports
  different conversation types (direct, group, self, family) and members.

  ## Type Boundaries

  Each conversation has a specific type which dictates:
    - The number of allowed participants
    - Required metadata fields
    - Validation requirements
    - Immutability (type cannot be changed after creation)

  ## Validation

  `create_changeset/2` builds a new conversation. A group's name changes
  and a group closes only through `Famichat.Chat.ConversationService`
  (CNV-07, CNV-11), which the database writes to the log.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          community_id: Ecto.UUID.t() | nil,
          family_id: Ecto.UUID.t(),
          conversation_type: :direct | :group | :self | :family,
          direct_key: String.t() | nil,
          metadata: map(),
          messages: [Famichat.Chat.Message.t()] | nil,
          members: [Famichat.Accounts.User.t()] | nil,
          security_epoch: pos_integer() | nil,
          closed_at: DateTime.t() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "conversations" do
    field :community_id, :binary_id, read_after_writes: true
    belongs_to :community, Famichat.Accounts.Community, define_field: false
    field :family_id, :binary_id

    field :conversation_type, Ecto.Enum,
      values: [:direct, :group, :self, :family],
      default: :direct

    # For enforcing uniqueness in direct conversations
    field :direct_key, :string

    # For future metadata (e.g., group chat name, etc.)
    field :metadata, :map, default: %{}

    # The epoch the next commit must name. Null: the conversation has no MLS
    # group yet and is a plain text conversation. Read only: the database
    # trigger `messages_accept_log_entry` writes it, and
    # `Famichat.Chat.ConversationLog` clears it when an orphaned group starts
    # again.
    field :security_epoch, :integer

    # The public state of the MLS group (`Famichat.Chat.MlsValidator`), after
    # the last accepted commit. Null until the first commit. Only
    # `Famichat.Chat.ConversationLog` writes it.
    field :mls_public_group, :binary, redact: true

    # A number that only goes up: database triggers raise it in the same
    # transaction as each change that can change the roster
    # (`Famichat.Chat.Roster`). Read only.
    field :roster_version, :integer, read_after_writes: true

    # When an admin closed the group (CNV-11). Set one time; the log then
    # takes no new entry but a person leaving (migration 20261209200000).
    field :closed_at, :utc_datetime_usec

    has_many :messages, Famichat.Chat.Message, foreign_key: :conversation_id

    many_to_many :members, Famichat.Accounts.User,
      join_through: Famichat.Chat.ConversationMember

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Creates a changeset for a new conversation.

  This changeset is used exclusively for creating new conversations and enforces:
  - Required fields (family_id)
  - Type-specific validation
  - Metadata validation based on type

  ## Examples

      iex> create_changeset(%Conversation{}, %{family_id: uuid, conversation_type: :direct})
      %Ecto.Changeset{...}
  """
  @spec create_changeset(%__MODULE__{} | Ecto.Changeset.t(), any()) ::
          Ecto.Changeset.t()
  def create_changeset(conversation, attrs) do
    conversation
    |> cast(attrs, [
      :family_id,
      :conversation_type,
      :metadata,
      :direct_key
    ])
    |> validate_required([:family_id, :conversation_type])
    |> validate_direct_key()
    |> validate_metadata()
  end

  defp validate_direct_key(changeset) do
    if get_field(changeset, :conversation_type) == :direct do
      if is_nil(get_field(changeset, :direct_key)) do
        add_error(
          changeset,
          :direct_key,
          "must be set for direct conversations"
        )
      else
        changeset
      end
    else
      changeset
    end
  end

  defp validate_metadata(changeset) do
    case get_field(changeset, :metadata) do
      nil -> put_change(changeset, :metadata, %{})
      _ -> changeset
    end
    |> validate_type_specific_metadata()
  end

  defp validate_type_specific_metadata(changeset) do
    case get_field(changeset, :conversation_type) do
      :direct -> changeset
      :group -> validate_group_metadata(changeset)
      :self -> changeset
      :family -> changeset
      _ -> add_error(changeset, :conversation_type, "is invalid")
    end
  end

  defp validate_group_metadata(changeset) do
    case group_name(get_field(changeset, :metadata)["name"]) do
      {:ok, _name} ->
        changeset

      {:error, :invalid_name} ->
        add_error(changeset, :metadata, "group conversations require a name")
    end
  end

  @max_group_name 100

  @doc """
  Checks a group name: 1 to #{@max_group_name} code points, not only spaces.
  The database holds the same rule (`conversations_group_name`). The name is
  kept as given; a client trims it.
  """
  @spec group_name(term()) :: {:ok, String.t()} | {:error, :invalid_name}
  def group_name(name) when is_binary(name) do
    # Code points, as `char_length` in the database counts them.
    if String.trim(name) != "" and
         length(String.codepoints(name)) <= @max_group_name,
       do: {:ok, name},
       else: {:error, :invalid_name}
  end

  def group_name(_name), do: {:error, :invalid_name}

  @doc """
  Computes a unique key for direct conversations based on the sorted user IDs,
  the family ID, and a secure salt sourced from the environment.

  ## Examples

      iex> Famichat.Chat.Conversation.compute_direct_key("user1", "user2", "family123")
      "a3c4ef..."
  """
  def compute_direct_key(user1_id, user2_id, family_id) do
    salt = Application.fetch_env!(:famichat, :unique_conversation_key_salt)
    sorted_ids = Enum.sort([user1_id, user2_id])
    raw_key = Enum.join(sorted_ids, "-") <> "-" <> family_id
    :crypto.hash(:sha256, raw_key <> salt) |> Base.encode16(case: :lower)
  end
end
