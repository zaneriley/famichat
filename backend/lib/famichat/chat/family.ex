defmodule Famichat.Chat.Family do
  @moduledoc """
  Schema and changeset for the Family model.
  """
  use Ecto.Schema
  import Ecto.Changeset
  import Ecto.Query, only: [from: 2]
  import Famichat.Schema.Validations

  alias Famichat.Accounts.FamilyMember
  alias Famichat.Repo

  @type t :: %__MODULE__{
          id: Ecto.UUID.t(),
          community_id: Ecto.UUID.t() | nil,
          name: String.t(),
          settings: map(),
          inserted_at: DateTime.t(),
          updated_at: DateTime.t()
        }

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  schema "families" do
    field :community_id, :binary_id, read_after_writes: true
    belongs_to :community, Famichat.Accounts.Community, define_field: false
    field :name, :string
    field :settings, :map, default: %{}

    has_many :memberships, Famichat.Accounts.FamilyMember
    has_many :users, through: [:memberships, :user]
    has_many :conversations, Famichat.Chat.Conversation

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Serializes setup links on a family, including links issued again."
  @spec lock_empty_family(Ecto.UUID.t()) :: {:ok, t()} | {:error, atom()}
  def lock_empty_family(id) do
    case Repo.one(from f in __MODULE__, where: f.id == ^id, lock: "FOR UPDATE") do
      nil ->
        {:error, :family_not_found}

      family ->
        if Repo.exists?(from m in FamilyMember, where: m.family_id == ^id),
          do: {:error, :used_setup_token},
          else: {:ok, family}
    end
  end

  @doc false
  def changeset(family, attrs) do
    family
    |> cast(attrs, [:name, :settings, :community_id])
    |> validate_string_field(:name, max: 100)
    |> foreign_key_constraint(:community_id)
  end
end
