defmodule Famichat.Chat.ConversationMember do
  @moduledoc """
  A person in a direct, group or self conversation, with their role.

  The database owns the rules (migration 20261204110000): it copies the
  conversation's family and type onto the row, sets `joined_seq`, allows
  admins only in groups, keeps a group's admin, and removes the row when the
  person leaves the family. Write only `conversation_id`, `user_id` and
  `role`.

  The row also holds the person's own settings (CNV-06, migration
  20261211100000): `archived`, `pinned` and `muted_until`. Only the person
  changes them (`settings_changeset/2`); a new message unarchives the
  conversation unless the person muted it.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @type role :: :admin | :member

  @type t :: %__MODULE__{
          conversation_id: Ecto.UUID.t(),
          user_id: Ecto.UUID.t(),
          role: role(),
          joined_seq: pos_integer() | nil,
          archived: boolean(),
          pinned: boolean(),
          muted_until: DateTime.t() | nil,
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
    field :archived, :boolean, default: false
    field :pinned, :boolean, default: false
    field :muted_until, :utc_datetime_usec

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

  @settings [:archived, :pinned, :muted_until]

  @doc """
  Changeset for the person's own settings. Archive takes the pin off, and a
  pin takes the archive off; asking for both is an error. A mute ends at
  `muted_until`, which must be later than `now`; `nil` unmutes.
  """
  @spec settings_changeset(t(), map(), DateTime.t()) :: Ecto.Changeset.t()
  def settings_changeset(member, attrs, now \\ DateTime.utc_now()) do
    member
    |> cast(attrs, @settings, empty_values: [])
    |> validate_required([:archived, :pinned])
    |> validate_change(:muted_until, fn :muted_until, until ->
      if DateTime.after?(until, now),
        do: [],
        else: [muted_until: "must be later than now"]
    end)
    |> one_of_archived_or_pinned()
    |> check_constraint(:archived,
      name: :conversation_members_archived_or_pinned
    )
  end

  # The one asked for in this change wins; asking for both is an error.
  defp one_of_archived_or_pinned(changeset) do
    asked = Map.keys(changeset.params)

    cond do
      not (get_field(changeset, :archived) == true and
               get_field(changeset, :pinned) == true) ->
        changeset

      "archived" in asked and "pinned" in asked ->
        add_error(changeset, :pinned, "cannot pin and archive")

      "archived" in asked ->
        put_change(changeset, :pinned, false)

      true ->
        put_change(changeset, :archived, false)
    end
  end

  @doc "True while the person's mute is in effect at `now`."
  @spec muted?(t(), DateTime.t()) :: boolean()
  def muted?(%__MODULE__{muted_until: nil}, _now), do: false

  def muted?(%__MODULE__{muted_until: until}, now),
    do: DateTime.after?(until, now)

  @doc "The person's own settings, as the API shows them."
  @spec settings(t(), DateTime.t()) :: map()
  def settings(%__MODULE__{} = member, now \\ DateTime.utc_now()) do
    %{
      archived: member.archived,
      pinned: member.pinned,
      muted_until: if(muted?(member, now), do: member.muted_until)
    }
  end
end
