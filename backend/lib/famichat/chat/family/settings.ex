defmodule Famichat.Chat.Family.Settings do
  @moduledoc "Family settings and the family role that permits changes."

  import Ecto.Query

  alias Famichat.Accounts.FamilyMember
  alias Famichat.Chat.Family
  alias Famichat.Repo

  @spec fetch!(Ecto.UUID.t()) :: Family.t()
  def fetch!(id), do: Repo.get!(Family, id)

  @doc "Keep the admin and settings locks until the caller's transaction commits."
  @spec update_as_admin(Ecto.UUID.t(), Ecto.UUID.t(), (map() -> map())) ::
          :ok | {:error, :forbidden}
  def update_as_admin(actor, id, change) do
    role =
      Repo.one(
        from m in FamilyMember,
          where: m.user_id == ^actor and m.family_id == ^id,
          select: m.role,
          lock: "FOR SHARE"
      )

    if role == :admin do
      family =
        Repo.one!(from f in Family, where: f.id == ^id, lock: "FOR UPDATE")

      family
      |> Ecto.Changeset.change(settings: change.(family.settings || %{}))
      |> Repo.update!()

      :ok
    else
      {:error, :forbidden}
    end
  end
end
