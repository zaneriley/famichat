defmodule Famichat.Chat.Message do
  @moduledoc """
  Schema and changeset for the `Message` model.

  Represents a message in a Famichat conversation. Handles different
  message types and validations.

  A row is one entry of the conversation log (ADR 013). Its `kind` says what
  it holds:

    * `:plain` - plain text in `content`. TEMPORARY: the plain text path. The
      kind `:plain` and the field `content` are removed when the browser
      client lands (ADR 013, phase 3).
    * `:application` - an MLS PrivateMessage in `ciphertext`. The server
      cannot read it.
    * `:commit` - an MLS PublicMessage that holds a commit, in `ciphertext`,
      with the Welcome for the devices it adds.
    * `:system` - a change to a group's members (MEM-05): `event` is
      `:added`, `:removed` or `:left`, `subject_id` the person it is about,
      `sender_id` the person who made it. Only the database writes these rows
      (migration 20261208100000).

  `changeset/2` builds plain rows only. `log_entry_changeset/1` builds
  application and commit rows; `Famichat.Chat.ConversationLog` is its one
  caller.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Famichat.Schema.Validations

  @type message_type ::
          :text | :voice | :video | :image | :file | :poke | :reaction | :gif
  @type status :: :sent | :delivered | :read
  @type kind :: :plain | :application | :commit | :system
  @type event :: :added | :removed | :left
  # Hard cap for inline text body payloads to prevent oversized echo/broadcast amplification.
  # Large media/doc content should be sent via attachment/upload flows, not `content`.
  @max_content_bytes 8_192

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          message_type: message_type() | nil,
          content: String.t() | nil,
          media_url: String.t() | nil,
          metadata: map() | nil,
          status: status() | nil,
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
    # Enum for message types
    field :message_type, Ecto.Enum,
      values: [:text, :voice, :video, :image, :file, :poke, :reaction, :gif],
      default: :text

    # For text messages, maybe captions for media in future
    field :content, :string
    # URL for media (voice, video, image, file) - nullable for text messages
    field :media_url, :string
    # For message-specific metadata (e.g., voice memo duration, reaction type)
    field :metadata, :map, default: %{}
    # Message delivery status
    field :status, Ecto.Enum, values: [:sent, :delivered, :read], default: :sent
    field :timestamp, :utc_datetime_usec
    field :message_seq, :integer, read_after_writes: true
    # Chosen by the sending client, once per message. A retry carries the same
    # id, and the unique index makes the retry a no-op. Optional on a plain
    # row, required on an application or commit row.
    field :client_message_id, Ecto.UUID

    # TEMPORARY: `:plain` (and `content` above) is the plain text path. It is
    # removed when the browser client lands (ADR 013, phase 3).
    field :kind, Ecto.Enum,
      values: [:plain, :application, :commit, :system],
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
    # System rows only: what changed, and the person it is about.
    field :event, Ecto.Enum, values: [:added, :removed, :left]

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
      :message_type,
      :content,
      :media_url,
      :metadata,
      :status,
      :timestamp,
      :client_message_id
    ])
    |> validate_required([:sender_id, :conversation_id, :message_type, :status])
    |> validate_string_field(:content,
      required: false,
      max: @max_content_bytes,
      count: :bytes
    )
    |> validate_by_type()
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

  @media_types [:image, :video, :voice, :file]

  defp validate_by_type(changeset) do
    case get_field(changeset, :message_type) do
      :text ->
        validate_required(changeset, [:content])

      type when type in @media_types ->
        validate_required(changeset, [:media_url])

      _ ->
        changeset
    end
  end
end
