defmodule Famichat.Auth.Sessions.DeviceStore do
  @moduledoc false

  import Ecto.Query

  alias Famichat.Accounts.{User, UserDevice}
  alias Famichat.Repo

  @spec normalize_info(map()) ::
          {:ok,
           %{id: String.t(), user_agent: String.t() | nil, ip: String.t() | nil}}
          | {:error, :invalid_device_info}
  def normalize_info(device_info) when is_map(device_info) do
    id = device_attr(device_info, :id)

    if is_binary(id) do
      {:ok,
       %{
         id: id,
         user_agent: device_attr(device_info, :user_agent),
         ip: device_attr(device_info, :ip)
       }}
    else
      {:error, :invalid_device_info}
    end
  end

  def normalize_info(_), do: {:error, :invalid_device_info}

  # A device id belongs to one user forever. An upsert for a device id that
  # is already bound to a different user fails with `:device_owner_mismatch`
  # and leaves the row untouched. The `user_devices_user_id_immutable`
  # database trigger enforces the same rule below the application.
  #
  # A revoked device id is never used again: an upsert for a revoked row
  # fails with `:device_revoked` and leaves the row untouched.
  #
  # An upsert starts a new session on the device, so it clears the refresh
  # hashes of any earlier session. The earlier tokens stop working.
  @spec upsert(User.t(), map(), boolean(), pos_integer()) ::
          {:ok, UserDevice.t()}
          | {:error,
             :device_owner_mismatch | :device_revoked | Ecto.Changeset.t()}
  def upsert(%User{id: user_id}, %{id: id} = info, remember?, refresh_ttl) do
    attrs = %{
      user_agent: Map.get(info, :user_agent),
      ip: Map.get(info, :ip),
      trusted_until: trusted_until(remember?, refresh_ttl),
      last_active_at: DateTime.utc_now()
    }

    case locked_device(id) do
      nil ->
        insert_attrs =
          Map.merge(attrs, %{
            user_id: user_id,
            device_id: id,
            refresh_token_hash: nil
          })

        %UserDevice{}
        |> UserDevice.changeset(insert_attrs)
        |> Repo.insert()

      %UserDevice{user_id: ^user_id, revoked_at: nil} = device ->
        device
        |> UserDevice.changeset(
          Map.merge(attrs, %{refresh_token_hash: nil, previous_token_hash: nil})
        )
        |> Repo.update()

      %UserDevice{user_id: ^user_id} ->
        {:error, :device_revoked}

      %UserDevice{} ->
        {:error, :device_owner_mismatch}
    end
  end

  # The caller holds this lock from the authorization decision through
  # commit. A struct fetched before the transaction may represent an ended login.
  @spec with_lock(String.t(), (UserDevice.t() -> term())) :: term()
  def with_lock(id, fun) do
    {:ok, result} =
      Repo.transact(fn ->
        case locked_device(id) do
          nil -> {:ok, {:error, :device_not_found}}
          device -> {:ok, fun.(device)}
        end
      end)

    result
  end

  defp locked_device(id) do
    Repo.one(
      from d in UserDevice, where: d.device_id == ^id, lock: "FOR UPDATE"
    )
  end

  @spec fetch(String.t()) :: {:ok, UserDevice.t()} | {:error, :device_not_found}
  def fetch(device_id) do
    case Repo.get_by(UserDevice, device_id: device_id) do
      %UserDevice{} = device -> {:ok, device}
      nil -> {:error, :device_not_found}
    end
  end

  @spec revoke(UserDevice.t(), map()) ::
          {:ok, UserDevice.t()} | {:error, Ecto.Changeset.t()}
  def revoke(%UserDevice{} = device, attrs \\ %{}) do
    device
    |> UserDevice.changeset(
      Map.merge(
        %{
          revoked_at: DateTime.utc_now(),
          refresh_token_hash: nil,
          previous_token_hash: nil
        },
        attrs
      )
    )
    |> Repo.update()
  end

  # Ends the session on a device and keeps the device: the refresh hashes go,
  # `revoked_at` stays nil.
  @spec end_session(UserDevice.t()) ::
          {:ok, UserDevice.t()} | {:error, Ecto.Changeset.t()}
  def end_session(%UserDevice{} = device) do
    device
    |> UserDevice.changeset(%{
      refresh_token_hash: nil,
      previous_token_hash: nil
    })
    |> Repo.update()
  end

  defp trusted_until(true, refresh_ttl),
    do: DateTime.add(DateTime.utc_now(), refresh_ttl, :second)

  defp trusted_until(_remember?, _refresh_ttl), do: nil

  defp device_attr(map, key),
    do: Map.get(map, key) || Map.get(map, to_string(key))
end
