defmodule Famichat.Auth.FamilyMembers do
  @moduledoc """
  Family governance helpers (membership + role lookups).
  """

  use Boundary,
    top_level?: true,
    exports: [],
    deps: [
      Famichat,
      Famichat.Accounts
    ]

  import Ecto.Query, only: [from: 2]
  alias Ecto.Changeset
  alias Famichat.Accounts.FamilyContext
  alias Famichat.Accounts.FamilyMember
  alias Famichat.Repo

  @type role :: :admin | :member

  @doc "Adds a user to the family with the provided role."
  @spec add_member(Ecto.UUID.t(), Ecto.UUID.t(), role(), String.t() | nil) ::
          {:ok, FamilyMember.t()} | {:error, Changeset.t()}
  def add_member(family_id, user_id, role \\ :member, display_name \\ nil) do
    %FamilyMember{}
    |> FamilyMember.changeset(%{
      family_id: family_id,
      user_id: user_id,
      role: role,
      display_name: display_name
    })
    |> Repo.insert()
  end

  @doc """
  Names for the requested families, batched for the conversation list.
  A repeated name gets a local number in membership order. The stored
  spelling and the IDs used for actions and identity checks never change.
  """
  @spec family_names([Ecto.UUID.t()]) :: map()
  def family_names(family_ids) do
    from(m in FamilyMember,
      join: u in assoc(m, :user),
      where: m.family_id in ^family_ids,
      select: {m.family_id, u.id, coalesce(m.display_name, u.username)},
      order_by: [asc: m.inserted_at, asc: m.id]
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {id, rows} ->
      people = Enum.map(rows, fn {_, user_id, name} -> {user_id, name} end)
      {id, FamilyContext.labels(people)}
    end)
  end

  @doc "Returns the stored family role for the given user."
  @spec member_role(Ecto.UUID.t(), Ecto.UUID.t()) :: {:ok, role()} | :error
  def member_role(family_id, user_id) do
    case Repo.get_by(FamilyMember,
           family_id: family_id,
           user_id: user_id
         ) do
      %FamilyMember{role: role} -> {:ok, role}
      nil -> :error
    end
  end

  @doc """
  Ensures the user belongs to the family, returning the stored membership or
  `{:error, :not_in_family}`.
  """
  @spec ensure_membership(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, FamilyMember.t()} | {:error, :not_in_family}
  def ensure_membership(user_id, family_id) do
    case Repo.get_by(FamilyMember,
           user_id: user_id,
           family_id: family_id
         ) do
      %FamilyMember{} = membership -> {:ok, membership}
      nil -> {:error, :not_in_family}
    end
  end

  @doc """
  Ensures the user is an admin of the family.
  """
  @spec ensure_admin_membership(Ecto.UUID.t(), Ecto.UUID.t()) ::
          {:ok, FamilyMember.t()}
          | {:error, :forbidden | :not_in_family}
  def ensure_admin_membership(user_id, family_id) do
    with {:ok, membership} <- ensure_membership(user_id, family_id),
         true <- membership.role == :admin || {:error, :forbidden} do
      {:ok, membership}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Inserts or updates the family membership with the provided role.
  """
  @spec upsert_membership(Ecto.UUID.t(), Ecto.UUID.t(), role()) ::
          {:ok, FamilyMember.t()} | {:error, Changeset.t()}
  def upsert_membership(user_id, family_id, role \\ :member) do
    attrs = %{
      user_id: user_id,
      family_id: family_id,
      role: role
    }

    case Repo.get_by(FamilyMember,
           user_id: user_id,
           family_id: family_id
         ) do
      nil ->
        %FamilyMember{}
        |> FamilyMember.changeset(attrs)
        |> Repo.insert()

      %FamilyMember{} = membership ->
        membership
        |> FamilyMember.changeset(attrs)
        |> Repo.update()
    end
  end
end
