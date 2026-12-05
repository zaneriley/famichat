defmodule Famichat.Chat.Blob do
  @moduledoc """
  A blob: the encrypted bytes of one attachment (lexicon). The server has no
  key. A blob belongs to its conversation until a log entry names it
  (`message_id`), then to that entry, and is erased with it (RET-03).

  The bytes are rows of `blob_segments`, read and written by
  `Famichat.Chat.Blobs`; the rules are in migration 20261214100000.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          conversation_id: Ecto.UUID.t() | nil,
          family_id: Ecto.UUID.t() | nil,
          device_id: String.t() | nil,
          size: pos_integer() | nil,
          message_id: Ecto.UUID.t() | nil,
          inserted_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "blobs" do
    field :conversation_id, :binary_id
    field :family_id, :binary_id
    field :device_id, :string
    # The sealed size: every segment with its tag.
    field :size, :integer
    field :message_id, :binary_id
    field :inserted_at, :utc_datetime_usec, read_after_writes: true
  end
end
