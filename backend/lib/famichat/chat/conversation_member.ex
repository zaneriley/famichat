defmodule Famichat.Chat.ConversationMember do
  @moduledoc """
  A person in a direct, group or self conversation, with their role.

  The database owns the rules (migration 20261204110000): it copies the
  conversation's family and type onto the row, sets `joined_seq`, allows
  admins only in groups, keeps a group's admin, and removes the row when the
  person leaves the family. Write only `conversation_id`, `user_id` and
  `role`.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type role :: :admin | :member

  @type t :: %__MODULE__{
          conversation_id: Ecto.UUID.t(),
          user_id: Ecto.UUID.t(),
          role: role(),
          joined_seq: pos_integer() | nil,
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @primary_key false
  @foreign_key_type :binary_id
  schema "conversation_members" do
    field :conversation_id, :binary_id, primary_key: true
    field :user_id, :binary_id, primary_key: true
    field :role, Ecto.Enum, values: [:admin, :member], default: :member
    field :joined_seq, :integer, read_after_writes: true

    belongs_to :conversation, Famichat.Chat.Conversation, define_field: false
    belongs_to :user, Famichat.Accounts.User, define_field: false

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  Changeset for a new member. The database fills everything else.
  """
  @spec changeset(%__MODULE__{} | Ecto.Changeset.t(), map()) ::
          Ecto.Changeset.t()
  def changeset(member, attrs) do
    member
    |> cast(attrs, [:conversation_id, :user_id, :role])
    |> validate_required([:conversation_id, :user_id])
    |> unique_constraint([:conversation_id, :user_id],
      name: :conversation_members_conversation_id_user_id_index
    )
    |> unique_constraint(:user_id,
      name: :conversation_members_one_self_per_person
    )
    |> check_constraint(:role, name: :conversation_members_admin_only_in_group)
    |> check_constraint(:conversation_id,
      name: :conversation_members_shape,
      message: "would break the conversation's shape"
    )
    |> foreign_key_constraint(:user_id,
      name: :conversation_members_family_member_fkey,
      message: "is not in the conversation's family"
    )
  end
end
