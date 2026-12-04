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

  alias Ecto.Changeset
  alias Famichat.Accounts.FamilyMember
  alias Famichat.Repo

  @type role :: :admin | :member

  @doc "Adds a user to the family with the provided role."
  @spec add_member(Ecto.UUID.t(), Ecto.UUID.t(), role()) ::
          {:ok, FamilyMember.t()} | {:error, Changeset.t()}
  def add_member(family_id, user_id, role \\ :member) do
    %FamilyMember{}
    |> FamilyMember.changeset(%{
      family_id: family_id,
      user_id: user_id,
      role: role
    })
    |> Repo.insert()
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
