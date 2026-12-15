defmodule Famichat.Chat.KeyPackages do
  @moduledoc """
  KeyPackages: a device uploads them, and a member of a conversation claims
  one for each device it wants to add (ADR 013).

  The first upload of a device also sets the MLS credential and the signature
  key of that device. They are read from the KeyPackage itself, and they do not
  change afterwards: an upload with another signature key or credential is
  refused. One signature key names one device: a key that another device
  already has is refused (`signature_key_in_use`). The credential must be a
  basic credential whose identity is the 16 bytes of the uploading device's
  id, as the client core writes it; another identity is refused
  (`{:invalid, :key_packages, :identity}`).

  A KeyPackage is given once. When a device has none left, its last-resort
  KeyPackage is given, again and again, until the device uploads more.

  Each KeyPackage is checked with OpenMLS (`Famichat.Chat.MlsValidator`): its
  structure, its signature and the signature of its leaf node. The clear
  fields that the server stores are read by `Famichat.Chat.MlsHeader`, and
  the two readings must agree.
  """
  import Ecto.Query

  alias Famichat.Accounts
  alias Famichat.Accounts.UserDevice

  alias Famichat.Chat.{
    KeyPackage,
    Membership,
    MlsHeader,
    MlsValidator,
    Roster
  }

  alias Famichat.Chat.DeviceApproval
  alias Famichat.Repo

  # A basic credential (RFC 9420, section 5.3).
  @credential_basic 1

  @max_bytes 16_384
  @max_per_upload 100
  @max_per_claim 100

  @typedoc "The authenticated user and device."
  @type sender :: %{user_id: Ecto.UUID.t(), device_id: String.t()}

  @typedoc "How many KeyPackages a device has left."
  @type supply :: %{
          required(:available) => non_neg_integer(),
          required(:last_resort) => boolean(),
          optional(:signature_key) => binary() | nil,
          optional(:linked) => boolean()
        }

  @typedoc """
  What a claim gives for one device. `key_package` is `nil` when the device
  has no KeyPackage that can be given.
  """
  @type claimed :: %{
          device_id: String.t(),
          key_package: binary() | nil,
          last_resort: boolean()
        }

  @type publish_error ::
          {:error, :device_not_active}
          | {:error, :approval_required | :invalid_approval}
          | {:error, :signature_key_mismatch}
          | {:error, :signature_key_in_use}
          | {:error, {:invalid, atom(), atom()}}
          | {:error, {:too_large, atom(), pos_integer()}}

  @doc "The largest accepted size of one KeyPackage in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Stores KeyPackages of the authenticated device.

  `key_packages` are given once each. `last_resort`, when present, replaces
  the last-resort KeyPackage of the device. Each one is the bytes of an
  MLSMessage that holds a KeyPackage.
  """
  @spec publish(sender(), [binary()], binary() | nil) ::
          {:ok, supply()} | publish_error()
  @spec publish(sender(), [binary()], binary() | nil, term()) ::
          {:ok, supply()} | publish_error()
  def publish(sender, key_packages, last_resort \\ nil, approval \\ nil)

  def publish(
        %{user_id: user_id, device_id: device_id},
        key_packages,
        last_resort,
        approval
      )
      when is_list(key_packages) do
    metadata = %{
      device_id: device_id,
      count: length(key_packages),
      last_resort: is_binary(last_resort),
      size: Enum.sum(for b <- key_packages, is_binary(b), do: byte_size(b))
    }

    :telemetry.span([:famichat, :key_packages, :publish], metadata, fn ->
      result =
        do_publish(user_id, device_id, key_packages, last_resort, approval)

      {result, Map.put(metadata, :result, result_name(result))}
    end)
  end

  def publish(_sender, _key_packages, _last_resort, _approval),
    do: {:error, {:invalid, :key_packages, :format}}

  @doc """
  Returns how many KeyPackages the authenticated device has left, so that it
  knows when to upload more.
  """
  @spec supply(sender()) :: {:ok, supply()} | {:error, :device_not_active}
  def supply(%{user_id: user_id, device_id: device_id}) do
    with {:ok, device} <- Roster.active_device(user_id, device_id) do
      # A full or depleted supply says nothing about which browser holds
      # the private key. Include the same public key as the roster.
      {:ok,
       Map.merge(supply_of(device_id), %{
         signature_key: device.mls_signature_key,
         linked: not is_nil(device.mls_approval)
       })}
    end
  end

  @doc """
  Claims one KeyPackage for each of `device_ids`, to add them to a
  conversation.

  The caller must be a member of the conversation and every device must be in
  its roster. For each device one unclaimed, unexpired KeyPackage is given and
  marked as claimed (those of an earlier upload first). When none is left, the last-resort KeyPackage
  is given and stays.
  """
  @spec claim(Ecto.UUID.t(), sender(), [String.t()]) ::
          {:ok, [claimed()]}
          | {:error, :not_found}
          | {:error, :device_not_active}
          | {:error, {:not_in_roster, [String.t()]}}
          | {:error, {:invalid, :device_ids, :format}}
  def claim(
        conversation_id,
        %{user_id: user_id, device_id: device_id},
        device_ids
      ) do
    metadata = %{
      conversation_id: conversation_id,
      device_id: device_id,
      requested: if(is_list(device_ids), do: length(device_ids), else: 0)
    }

    :telemetry.span([:famichat, :key_packages, :claim], metadata, fn ->
      result = do_claim(conversation_id, user_id, device_id, device_ids)
      {result, Map.merge(metadata, claim_metadata(result))}
    end)
  end

  # -- Publish ----------------------------------------------------------------

  defp do_publish(user_id, device_id, key_packages, last_resort, approval) do
    with {:ok, _device} <- Roster.active_device(user_id, device_id),
         :ok <- upload_size(key_packages, last_resort),
         {:ok, read} <- read_all(key_packages, :key_packages),
         {:ok, read_last_resort} <- read_last_resort(last_resort),
         {:ok, client} <- one_client(read ++ read_last_resort),
         :ok <- names_device(client, device_id) do
      now = DateTime.utc_now()

      Repo.transaction(fn ->
        {device, approved} =
          lock_and_authorize(user_id, device_id, client, approval)

        enrol_and_store(device, approved, read, read_last_resort, now)
      end)
    end
  end

  defp lock_and_authorize(user_id, device_id, client, approval) do
    devices = Accounts.lock_active_devices(user_id)

    device =
      Enum.find(devices, &(&1.device_id == device_id)) ||
        Repo.rollback(:device_not_active)

    {device, authorize(device, devices, client, approval)}
  end

  defp authorize(
         %UserDevice{mls_signature_key: nil} = device,
         devices,
         client,
         approval
       ) do
    others = Enum.filter(devices, &Roster.enrolled?/1)

    case DeviceApproval.check(device, client.signature_key, others, approval) do
      {:ok, proof} -> Map.put(client, :approval, proof)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  # A top-up is checked against the immutable enrolled key by enrol/2.
  defp authorize(_device, _devices, client, _approval), do: client

  defp enrol_and_store(
         %{device_id: device_id} = device,
         client,
         read,
         read_last_resort,
         now
       ) do
    case enrol(device, client) do
      :ok ->
        store(device_id, read, now)
        store_last_resort(device_id, read_last_resort, now)
        supply_of(device_id)

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  defp upload_size(key_packages, last_resort) do
    cond do
      length(key_packages) > @max_per_upload ->
        {:error, {:invalid, :key_packages, :too_many}}

      key_packages == [] and is_nil(last_resort) ->
        {:error, {:invalid, :key_packages, :missing}}

      true ->
        :ok
    end
  end

  defp read_last_resort(nil), do: {:ok, []}
  defp read_last_resort(bytes), do: read_all([bytes], :last_resort)

  defp read_all(key_packages, field) do
    now = System.os_time(:second)

    Enum.reduce_while(key_packages, {:ok, []}, fn bytes, {:ok, read} ->
      case read_one(bytes, field, now) do
        {:ok, key_package} -> {:cont, {:ok, [key_package | read]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      error -> error
    end
  end

  defp read_one(bytes, field, _now) when not is_binary(bytes),
    do: {:error, {:invalid, field, :format}}

  defp read_one(bytes, field, _now) when byte_size(bytes) > @max_bytes,
    do: {:error, {:too_large, field, @max_bytes}}

  defp read_one(bytes, field, now) do
    case MlsHeader.read_key_package(bytes) do
      {:ok, %{not_after: not_after}} when not_after <= now ->
        {:error, {:invalid, field, :expired}}

      {:ok, key_package} ->
        checked(key_package, bytes, field)

      {:error, reason} ->
        {:error, {:invalid, field, reason}}
    end
  end

  # OpenMLS checks the signatures. It must read the same client as the
  # header reader.
  defp checked(key_package, bytes, field) do
    case MlsValidator.check_key_package(bytes) do
      {:ok, %{signature_key: signature_key, not_after: not_after}}
      when signature_key == key_package.signature_key and
             not_after == key_package.not_after ->
        stamped(key_package, bytes, field)

      {:ok, _other} ->
        {:error, {:invalid, field, :mismatch}}

      {:error, code, _detail} ->
        {:error, {:invalid, field, code}}
    end
  end

  defp stamped(key_package, bytes, field) do
    case DateTime.from_unix(key_package.not_after) do
      {:ok, expires_at} ->
        {:ok,
         key_package
         |> Map.put(:bytes, bytes)
         |> Map.put(:expires_at, %{expires_at | microsecond: {0, 6}})}

      {:error, _reason} ->
        {:error, {:invalid, field, :lifetime}}
    end
  end

  # All KeyPackages of one upload belong to one client.
  defp one_client([first | rest]) do
    client = Map.take(first, [:signature_key, :credential])

    if Enum.all?(rest, &(Map.take(&1, [:signature_key, :credential]) == client)) do
      {:ok, client}
    else
      {:error, :signature_key_mismatch}
    end
  end

  # The credential must name the device that uploads it: a basic credential
  # whose identity is the 16 bytes of the device id (`identity_of/1` in the
  # client core). Other members read the device id from the credential, so a
  # credential that names another device must not get into a group.
  defp names_device(%{credential: credential}, device_id) do
    case Ecto.UUID.dump(device_id) do
      {:ok, identity}
      when credential == <<@credential_basic::16, 16, identity::binary>> ->
        :ok

      _other ->
        {:error, {:invalid, :key_packages, :identity}}
    end
  end

  # Sets the MLS client of the device on its first upload. Afterwards the
  # signature key and the credential must stay the same. The row lock makes
  # two first uploads of one device run one after the other.
  defp enrol(
         device,
         %{signature_key: signature_key, credential: credential} = client
       ) do
    case device do
      %UserDevice{mls_signature_key: nil} ->
        device
        |> Ecto.Changeset.change(
          mls_signature_key: signature_key,
          mls_credential: credential,
          mls_approval: client.approval
        )
        |> Ecto.Changeset.unique_constraint(:mls_signature_key,
          name: :user_devices_mls_signature_key_index
        )
        |> Repo.update()
        |> case do
          {:ok, _device} -> :ok
          {:error, _changeset} -> {:error, :signature_key_in_use}
        end

      %UserDevice{
        mls_signature_key: ^signature_key,
        mls_credential: ^credential
      } ->
        :ok

      %UserDevice{} ->
        {:error, :signature_key_mismatch}
    end
  end

  defp store(_device_id, [], _now), do: :ok

  defp store(device_id, read, now) do
    rows = Enum.map(read, &row(device_id, &1, false, now))

    # The same bytes are stored once (index key_packages_device_id_bytes_index).
    Repo.insert_all(KeyPackage, rows, on_conflict: :nothing)
    :ok
  end

  defp store_last_resort(_device_id, [], _now), do: :ok

  defp store_last_resort(device_id, [read], now) do
    Repo.delete_all(
      from k in KeyPackage,
        where:
          k.device_id == ^device_id and k.last_resort and
            k.bytes != ^read.bytes
    )

    Repo.insert_all(KeyPackage, [row(device_id, read, true, now)],
      on_conflict: {:replace, [:last_resort, :updated_at]},
      conflict_target: {:unsafe_fragment, "(device_id, sha256(bytes))"}
    )

    :ok
  end

  defp row(device_id, read, last_resort, now) do
    %{
      id: Ecto.UUID.generate(),
      device_id: device_id,
      bytes: read.bytes,
      last_resort: last_resort,
      expires_at: read.expires_at,
      inserted_at: now,
      updated_at: now
    }
  end

  defp supply_of(device_id) do
    now = DateTime.utc_now()

    unexpired =
      from k in KeyPackage,
        where: k.device_id == ^device_id and k.expires_at > ^now

    %{
      available:
        Repo.aggregate(
          from(k in unexpired,
            where: is_nil(k.claimed_at) and not k.last_resort
          ),
          :count
        ),
      last_resort: Repo.exists?(from k in unexpired, where: k.last_resort)
    }
  end

  # -- Claim ------------------------------------------------------------------

  defp do_claim(conversation_id, user_id, device_id, device_ids) do
    with :ok <- claim_format(device_ids),
         {:ok, _device} <- Roster.active_device(user_id, device_id),
         {:ok, conversation} <-
           Membership.fetch(conversation_id, user_id),
         :ok <- in_roster(conversation, device_ids) do
      now = DateTime.utc_now()

      claimed =
        device_ids
        |> Enum.sort()
        |> Map.new(&{&1, claim_one(&1, now)})

      {:ok, Enum.map(device_ids, &Map.fetch!(claimed, &1))}
    end
  end

  defp claim_format(device_ids) do
    if is_list(device_ids) and device_ids != [] and
         length(device_ids) <= @max_per_claim and
         Enum.all?(device_ids, &(is_binary(&1) and &1 != "")) and
         Enum.uniq(device_ids) == device_ids do
      :ok
    else
      {:error, {:invalid, :device_ids, :format}}
    end
  end

  defp in_roster(conversation, device_ids) do
    roster = conversation |> Roster.devices() |> MapSet.new(& &1.device_id)

    case Enum.reject(device_ids, &MapSet.member?(roster, &1)) do
      [] -> :ok
      missing -> {:error, {:not_in_roster, missing}}
    end
  end

  # One KeyPackage that can still be given, from the earliest upload. The claims for one device
  # run one after the other (the advisory lock in `claim_one/2`), so each claim
  # sees what the one before it took.
  @claim_sql """
  UPDATE key_packages
     SET claimed_at = $2, updated_at = $2
   WHERE id = (
           SELECT id
             FROM key_packages
            WHERE device_id = $1
              AND claimed_at IS NULL
              AND NOT last_resort
              AND expires_at > $2
            ORDER BY inserted_at, id
            LIMIT 1
         )
  RETURNING bytes
  """

  # A row lock on the candidate KeyPackage is not enough: a second claim that
  # waits for it finds the row taken when it wakes, and would wrongly fall
  # back to the last-resort KeyPackage while others are left. So the claims
  # for one device take a transaction-level advisory lock on the device id.
  defp claim_one(device_id, now) do
    {:ok, claimed} =
      Repo.transaction(fn -> claim_under_lock(device_id, now) end)

    claimed
  end

  defp claim_under_lock(device_id, now) do
    Repo.query!(
      "SELECT pg_advisory_xact_lock(hashtext('key_packages:' || $1))",
      [device_id]
    )

    case Repo.query!(@claim_sql, [device_id, now]) do
      %Postgrex.Result{rows: [[bytes]]} ->
        %{device_id: device_id, key_package: bytes, last_resort: false}

      %Postgrex.Result{rows: []} ->
        last_resort = last_resort_of(device_id, now)

        %{
          device_id: device_id,
          key_package: last_resort,
          last_resort: is_binary(last_resort)
        }
    end
  end

  defp last_resort_of(device_id, now) do
    Repo.one(
      from k in KeyPackage,
        where:
          k.device_id == ^device_id and k.last_resort and k.expires_at > ^now,
        select: k.bytes
    )
  end

  # -- Telemetry: ids, sizes and counts only, never bytes --------------------

  defp result_name({:ok, _}), do: :ok
  defp result_name({:error, {reason, _field, _detail}}), do: reason
  defp result_name({:error, reason}), do: reason

  defp claim_metadata({:ok, claimed}) do
    %{
      result: :ok,
      given: Enum.count(claimed, &is_binary(&1.key_package)),
      last_resort: Enum.count(claimed, & &1.last_resort)
    }
  end

  defp claim_metadata({:error, {reason, _detail}}), do: %{result: reason}

  defp claim_metadata({:error, {reason, _field, _detail}}),
    do: %{result: reason}

  defp claim_metadata({:error, reason}), do: %{result: reason}
end
