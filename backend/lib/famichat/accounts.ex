defmodule Famichat.Accounts do
  @moduledoc """
  Core accounts boundary.

  Owns the singleton community root and exposes `current_community!/0` for
  use by other contexts (`Famichat.Chat`) that need the default community ID
  without taking a dependency on `Famichat.Communities`.

  Legacy compatibility shims that forwarded calls to `Famichat.Auth.*` modules
  have been removed. Callers should reference `Famichat.Auth.*` directly.
  """

  use Boundary,
    top_level?: true,
    exports: [
      Community,
      CommunityScope,
      FamilyContext,
      FirstRun,
      FamilyMember,
      Passkey,
      User,
      UserDevice,
      UserToken,
      Username
    ],
    deps: [Famichat]

  import Ecto.Query, warn: false

  alias Famichat.Accounts.Community
  alias Famichat.Accounts.CommunityScope
  alias Famichat.Accounts.User
  alias Famichat.Accounts.UserDevice
  alias Famichat.Repo

  @doc """
  Locks the account's active devices in stable order inside an enrollment
  transaction. Concurrent first uploads must not both become the first key.
  """
  @spec lock_active_devices(Ecto.UUID.t()) :: [UserDevice.t()]
  def lock_active_devices(user_id) do
    Repo.all(
      from d in UserDevice,
        where: d.user_id == ^user_id and is_nil(d.revoked_at),
        order_by: d.device_id,
        lock: "FOR NO KEY UPDATE"
    )
  end

  # Community scope ------------------------------------------------------------

  @doc """
  Returns the singleton operator-owned community, creating it with default
  values on first access.

  This function lives in `Famichat.Accounts` because it depends only on
  `Famichat.Accounts` schemas (`Community`, `CommunityScope`) and `Repo`.
  It is intentionally kept free of `Famichat.Communities` or `Famichat.Chat`
  dependencies to avoid circular boundary references.
  """
  @spec current_community!() :: Community.t()
  def current_community! do
    case Repo.one(
           from(c in Community,
             order_by: [asc: c.inserted_at, asc: c.id],
             limit: 1
           )
         ) do
      %Community{} = community ->
        community

      nil ->
        %Community{}
        |> Community.changeset(%{
          id: CommunityScope.default_id(),
          name: CommunityScope.default_name()
        })
        |> Repo.insert!()
    end
  end

  @doc "Holds the actor's status and community role through the caller's transaction."
  @spec lock_active_user(Ecto.UUID.t(), Ecto.UUID.t()) :: User.t() | nil
  def lock_active_user(actor, community_id) do
    Repo.one(
      from u in User,
        where:
          u.id == ^actor and u.community_id == ^community_id and
            u.status == :active,
        lock: "FOR SHARE"
    )
  end

  @spec community_settings!(Ecto.UUID.t()) :: map()
  def community_settings!(id), do: Repo.get!(Community, id).settings

  @doc "Updates the settings of a community admin's own community under the actor lock."
  @spec update_community_settings(User.t(), (map() -> map())) ::
          :ok | {:error, :forbidden}
  def update_community_settings(
        %User{status: :active, community_admin: true, community_id: id},
        change
      ) do
    row = Repo.one!(from c in Community, where: c.id == ^id, lock: "FOR UPDATE")

    row
    |> Ecto.Changeset.change(settings: change.(row.settings || %{}))
    |> Repo.update!()

    :ok
  end

  def update_community_settings(_, _), do: {:error, :forbidden}
end
