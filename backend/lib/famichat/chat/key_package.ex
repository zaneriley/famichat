defmodule Famichat.Chat.KeyPackage do
  @moduledoc """
  One KeyPackage that a client uploaded, so that another client can add it to
  a conversation (ADR 013).

  `bytes` is the MLSMessage that holds the KeyPackage. The server stores it and
  hands it out; it never holds the private keys that belong to it.

  A KeyPackage is given once: `claimed_at` is set when it is handed out. The
  one `last_resort` KeyPackage of a device is the exception. It is given again
  and again when the device has no other KeyPackage left, and it is never
  marked as claimed.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{
          id: Ecto.UUID.t() | nil,
          device_id: String.t() | nil,
          bytes: binary() | nil,
          last_resort: boolean(),
          expires_at: DateTime.t() | nil,
          claimed_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "key_packages" do
    # `user_devices.device_id` of the device that uploaded it.
    field :device_id, :string
    field :bytes, :binary
    field :last_resort, :boolean, default: false
    # `not_after` of the lifetime inside the KeyPackage.
    field :expires_at, :utc_datetime_usec
    field :claimed_at, :utc_datetime_usec

    timestamps(type: :utc_datetime_usec)
  end
end
