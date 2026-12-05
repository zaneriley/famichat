defmodule Famichat.Chat.Message do
  @moduledoc """
  Schema and changeset for the `Message` model.

  A row is one entry of the conversation log (ADR 013). Its `kind` says what
  it holds:

    * `:plain` - plain text in `content`. TEMPORARY: the plain text path. The
      kind `:plain` and the field `content` are removed when the browser
      client lands (ADR 013, phase 3).
    * `:application` - an MLS PrivateMessage in `ciphertext`. The server
      cannot read it.
    * `:commit` - an MLS PublicMessage that holds a commit, in `ciphertext`,
      with the Welcome for the devices it adds.
    * `:system` - a change to a group (MEM-05): `event` is `:added`,
      `:removed` or `:left` with `subject_id` the person it is about, or
      `:renamed` or `:closed` with no subject. `sender_id` is the person who
      made it. Only the database writes these rows (migrations
      20261208100000 and 20261209200000).
    * `:tombstone` - an erased entry (ADR 014): its id, seq, time and
      client message id only.
      The database makes it from any other kind and never changes it again
      (migration 20261212100000).

  `changeset/2` builds plain rows only. `log_entry_changeset/1` builds
  application and commit rows; `Famichat.Chat.ConversationLog` is its one
  caller.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Famichat.Schema.Validations

  @type kind :: :plain | :application | :commit | :system | :tombstone
  @type event :: :added | :removed | :left | :renamed | :closed
  # Hard cap for inline text body payloads to prevent oversized echo/broadcast amplification.
  @max_content_bytes 8_192

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          content: String.t() | nil,
          sender_id: Ecto.UUID.t() | nil,
          conversation_id: Ecto.UUID.t() | nil,
          sender: Famichat.Accounts.User.t() | nil,
          conversation: Famichat.Chat.Conversation.t() | nil,
          message_seq: integer() | nil,
          client_message_id: Ecto.UUID.t() | nil,
          kind: kind(),
          ciphertext: binary() | nil,
          epoch: non_neg_integer() | nil,
          sender_device_id: String.t() | nil,
          welcome: binary() | nil,
          welcome_device_ids: [String.t()],
          removed_device_ids: [String.t()],
          event: event() | nil,
          subject_id: Ecto.UUID.t() | nil,
          subject: Famichat.Accounts.User.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  # Explicit primary key type if needed - defaults to UUID
  @primary_key {:id, :binary_id, autogenerate: true}
  schema "messages" do
    # The plain text of a `:plain` row.
    field :content, :string
    field :message_seq, :integer, read_after_writes: true
    # Chosen by the sending client, once per message. A retry carries the same
    # id, and the unique index makes the retry a no-op. Optional on a plain
    # row, required on an application or commit row.
    field :client_message_id, Ecto.UUID

    # TEMPORARY: `:plain` (and `content` above) is the plain text path. It is
    # removed when the browser client lands (ADR 013, phase 3).
    field :kind, Ecto.Enum,
      values: [:plain, :application, :commit, :system, :tombstone],
      default: :plain

    # The MLS message bytes of an application or commit row. Null for plain.
    field :ciphertext, :binary
    # The epoch read from the clear MLS header. Null for plain.
    field :epoch, :integer
    # `user_devices.device_id` of the device that sent the row.
    field :sender_device_id, :string
    # Commit rows only: the Welcome, the devices it is for, and the devices
    # the commit removes.
    field :welcome, :binary
    field :welcome_device_ids, {:array, :string}, default: []
    field :removed_device_ids, {:array, :string}, default: []
    # System rows only: what changed, and the person it is about (none for
    # a rename or close).
    field :event, Ecto.Enum,
      values: [:added, :removed, :left, :renamed, :closed]

    belongs_to :subject, Famichat.Accounts.User,
      foreign_key: :subject_id,
      type: :binary_id

    # Sender of the message
    belongs_to :sender, Famichat.Accounts.User,
      foreign_key: :sender_id,
      type: :binary_id

    # Conversation message belongs to
    belongs_to :conversation, Famichat.Chat.Conversation,
      foreign_key: :conversation_id,
      type: :binary_id

    timestamps(type: :utc_datetime_usec)
  end

  @doc false
  @spec changeset(%__MODULE__{} | Ecto.Changeset.t(), map()) ::
          Ecto.Changeset.t()
  def changeset(message, attrs) do
    message
    |> cast(attrs, [
      :sender_id,
      :conversation_id,
      :content,
      :client_message_id
    ])
    |> validate_required([:sender_id, :conversation_id])
    |> validate_string_field(:content,
      required: true,
      max: @max_content_bytes,
      count: :bytes
    )
    |> unique_constraint(:client_message_id,
      name: :messages_client_message_id_index
    )
  end

  @doc """
  Builds an application or commit row of the conversation log.

  The caller has already checked the sender and read the MLS header; `epoch`
  must be the epoch read from the bytes. The database decides whether the row
  is accepted (trigger `messages_accept_log_entry`).
  """
  @spec log_entry_changeset(map()) :: Ecto.Changeset.t()
  def log_entry_changeset(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :sender_id,
      :conversation_id,
      :kind,
      :ciphertext,
      :epoch,
      :sender_device_id,
      :client_message_id,
      :welcome,
      :welcome_device_ids,
      :removed_device_ids
    ])
    |> validate_required([
      :sender_id,
      :conversation_id,
      :kind,
      :ciphertext,
      :epoch,
      :sender_device_id,
      :client_message_id
    ])
    |> validate_inclusion(:kind, [:application, :commit])
    |> check_constraint(:kind, name: :messages_kind_shape)
    |> check_constraint(:welcome, name: :messages_commit_fields)
    |> foreign_key_constraint(:sender_device_id)
    |> unique_constraint(:client_message_id,
      name: :messages_client_message_id_index
    )
  end

  @spec max_content_bytes() :: pos_integer()
  def max_content_bytes, do: @max_content_bytes
end
