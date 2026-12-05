defmodule Famichat.MlsFixtures do
  @moduledoc """
  MLS bytes and enrolled devices for tests of the MLS delivery service.

  Each enrolled device that `device_fixture/2` makes has a real OpenMLS
  client (`Famichat.MlsTestClient`), kept in the process dictionary of the
  test by device id (`client/1`). The server checks every commit and
  KeyPackage with OpenMLS, so commits and KeyPackages come from these
  clients: `commit_entry/3`, `settle/4`, `key_package/1`.

  The hand-built bytes (`commit_bytes/2`, `application_bytes/2`,
  `welcome_bytes/0`, `key_package_bytes/2`) have a correct clear header
  (RFC 9420, section 6) and random bytes where the encrypted or signed parts
  would be. They stand in for an application message, whose content the
  server cannot check, and for bytes that the server must refuse. Golden bytes
  from OpenMLS for the header reader are in
  `test/support/fixtures/mls/golden_messages.json` (`golden/0`).
  """

  alias Famichat.Accounts.{User, UserDevice}
  alias Famichat.Chat.{ConversationLog, MlsHeader}
  alias Famichat.MlsTestClient, as: Client
  alias Famichat.Repo

  @golden_path Path.expand("mls/golden_messages.json", __DIR__)
  @external_resource @golden_path
  @golden @golden_path |> File.read!() |> Jason.decode!()

  @doc "The golden fixture that OpenMLS wrote."
  def golden, do: @golden

  @doc "The bytes of the golden message with the given name."
  def golden_bytes(name) do
    @golden["messages"]
    |> Enum.find(&(&1["name"] == name))
    |> Map.fetch!("bytes")
    |> Base.decode64!()
  end

  @doc """
  A commit: a PublicMessage from a member, for `conversation_id` at `epoch`.
  """
  def commit_bytes(conversation_id, epoch) do
    <<1::16, 1::16>> <>
      vector(Ecto.UUID.dump!(conversation_id)) <>
      <<epoch::64, 1, 0::32>> <>
      vector(<<>>) <>
      <<3>> <> :crypto.strong_rand_bytes(48)
  end

  @doc """
  An application message: a PrivateMessage for `conversation_id` at `epoch`.
  """
  def application_bytes(conversation_id, epoch) do
    <<1::16, 2::16>> <>
      vector(Ecto.UUID.dump!(conversation_id)) <>
      <<epoch::64, 1>> <>
      vector(<<>>) <>
      vector(:crypto.strong_rand_bytes(24)) <>
      vector(:crypto.strong_rand_bytes(80))
  end

  @doc "A Welcome: an MLSMessage of wire format welcome."
  def welcome_bytes, do: <<1::16, 3::16>> <> :crypto.strong_rand_bytes(64)

  @doc """
  A KeyPackage for the client with `signature_key`.

  Options: `:identity` (the identity of the basic credential), `:not_after`
  (seconds since the Unix epoch; default: 90 days from now).
  """
  def key_package_bytes(signature_key, opts \\ []) do
    now = System.os_time(:second)
    identity = Keyword.get(opts, :identity, "test-device")
    not_after = Keyword.get(opts, :not_after, now + 90 * 86_400)

    leaf_node =
      vector(:crypto.strong_rand_bytes(32)) <>
        vector(signature_key) <>
        <<1::16>> <>
        vector(identity) <>
        :binary.copy(vector(<<>>), 5) <>
        <<1, now - 3_600::64, not_after::64>> <>
        vector(<<>>) <>
        vector(:crypto.strong_rand_bytes(64))

    <<1::16, 5::16, 1::16, 1::16>> <>
      vector(:crypto.strong_rand_bytes(32)) <>
      leaf_node <>
      vector(<<>>) <>
      vector(:crypto.strong_rand_bytes(64))
  end

  @doc "A new signature public key (32 random bytes)."
  def signature_key, do: :crypto.strong_rand_bytes(32)

  @doc """
  A device of `user`, with a real MLS client (`client/1`). With
  `enrolled: true` (the default) the device has the credential and signature
  key of that client, as after its first KeyPackage upload. Returns the
  device id.
  """
  def device_fixture(%User{} = user, opts \\ []) do
    device_id = Ecto.UUID.generate()

    client = new_client(device_id)

    mls =
      if Keyword.get(opts, :enrolled, true) do
        {:ok, read} = MlsHeader.read_key_package(Client.key_package!(client))

        %{
          mls_credential: read.credential,
          mls_signature_key: read.signature_key
        }
      else
        %{}
      end

    %UserDevice{}
    |> UserDevice.changeset(%{user_id: user.id, device_id: device_id})
    |> Ecto.Changeset.change(mls)
    |> Repo.insert!()

    device_id
  end

  @doc """
  Gives an existing device (made by a sign-in) a real MLS client, and enrols
  it with the credential and signature key of that client.
  """
  def enrol_device(device_id) do
    client = new_client(device_id)
    {:ok, read} = MlsHeader.read_key_package(Client.key_package!(client))

    device_id
    |> then(&Repo.get_by!(UserDevice, device_id: &1))
    |> Ecto.Changeset.change(
      mls_credential: read.credential,
      mls_signature_key: read.signature_key
    )
    |> Repo.update!()

    client
  end

  @doc "The JSON body of `POST /api/v1/conversations/:id/messages` for a commit entry."
  def commit_body(entry) do
    %{
      "kind" => "commit",
      "ciphertext" => Base.encode64(entry.ciphertext),
      "client_message_id" => entry.client_message_id,
      "welcome_device_ids" => entry.welcome_device_ids,
      "removed_device_ids" => entry.removed_device_ids
    }
    |> put_base64("welcome", entry.welcome)
    |> put_base64("group_info", entry.group_info)
  end

  defp put_base64(body, _field, nil), do: body

  defp put_base64(body, field, bytes),
    do: Map.put(body, field, Base.encode64(bytes))

  @doc """
  A new MLS client for `device_id`, kept for `client/1`. Its credential
  names the device as the client core does: the 16 bytes of the id.
  """
  def new_client(device_id) do
    client = Client.new!(Ecto.UUID.dump!(device_id))
    Process.put({:mls_client, device_id}, client)
    client
  end

  @doc "The MLS client of a device made by `device_fixture/2`."
  def client(device_id) do
    Process.get({:mls_client, device_id}) ||
      raise "no MLS client for device #{device_id}"
  end

  @doc "A new real KeyPackage of the device's client."
  def key_package(device_id), do: Client.key_package!(client(device_id))

  @doc """
  A commit by the device `sender` in the group of `conversation_id`, as an
  entry for `ConversationLog.append/3`. It stays pending in the sender's
  client: pass the result of the append to `settle/4`.

  When the sender's client has no group for the conversation, it creates one.
  The first commit of a group (epoch 0) carries its GroupInfo.

  Options:

    * `add: [device_id]` - adds the devices, with a Welcome;
    * `remove: [device_id]` - removes the devices;
    * without either, the commit renews the sender's own leaf.
  """
  def commit_entry(conversation_id, sender, opts \\ []) do
    client = client(sender)
    add = Keyword.get(opts, :add, [])
    remove = Keyword.get(opts, :remove, [])

    # A group at epoch 0 has had no commit yet: its first commit carries the
    # GroupInfo.
    group_info =
      case Client.epoch(client, Ecto.UUID.dump!(conversation_id)) do
        {:ok, 0} ->
          Client.discard!(client, conversation_id)
          Client.group_info!(client, conversation_id)

        {:ok, _epoch} ->
          Client.discard!(client, conversation_id)
          nil

        {:error, _no_group} ->
          Process.put({:mls_group, conversation_id}, [sender])
          Client.create_group!(client, conversation_id)
      end

    {commit, welcome} =
      cond do
        add != [] ->
          Client.add!(client, conversation_id, Enum.map(add, &key_package/1))

        remove != [] ->
          keys = Enum.map(remove, &(&1 |> client() |> Client.signature_key!()))
          {Client.remove!(client, conversation_id, keys), nil}

        true ->
          {Client.update!(client, conversation_id), nil}
      end

    %{
      kind: :commit,
      ciphertext: commit,
      client_message_id: Ecto.UUID.generate(),
      group_info: group_info,
      welcome: welcome,
      welcome_device_ids: add,
      removed_device_ids: remove
    }
  end

  @doc """
  Brings the clients up to date after `ConversationLog.append/3` of a commit
  entry, and returns `result`. When the server stored the commit, the sender
  merges it, the other members process it, and the added devices join from
  the Welcome. Otherwise the sender drops it.
  """
  def settle(conversation_id, sender, entry, result) do
    case result do
      {:ok, _row, :appended} ->
        members = Process.get({:mls_group, conversation_id}, [sender])
        Client.merge!(client(sender), conversation_id)

        for member <- members, member != sender do
          Client.process(
            client(member),
            Ecto.UUID.dump!(conversation_id),
            entry.ciphertext
          )
        end

        for removed <- entry.removed_device_ids do
          Client.forget(client(removed), Ecto.UUID.dump!(conversation_id))
        end

        for added <- entry.welcome_device_ids do
          Client.join!(client(added), entry.welcome)
        end

        Process.put(
          {:mls_group, conversation_id},
          Enum.uniq(members ++ entry.welcome_device_ids) --
            entry.removed_device_ids
        )

      _refused ->
        Client.discard(client(sender), Ecto.UUID.dump!(conversation_id))
    end

    result
  end

  @doc """
  Builds a commit with `commit_entry/3`, merges `fields` into the entry,
  appends it as `sender` (`%{user_id, device_id}`) and settles the clients.
  """
  def append_commit(conversation_id, sender, opts \\ [], fields \\ []) do
    entry =
      conversation_id
      |> commit_entry(sender.device_id, opts)
      |> Map.merge(Map.new(fields))

    result = ConversationLog.append(conversation_id, sender, entry)
    settle(conversation_id, sender.device_id, entry, result)
  end

  @doc """
  A real application message from the device, at the epoch of its client.
  """
  def message_bytes(conversation_id, sender, plaintext \\ "hello"),
    do: Client.send!(client(sender), conversation_id, plaintext)

  @doc """
  Sends an encrypted message to the conversation as the person `user`
  (a `%User{}` or an id), as the client core does: an application entry
  through `ConversationLog.append/3`. The server takes no text, so this is
  the one way a test writes a message.

  The person gets one enrolled device per test (`sender_device/1`). A
  conversation with no MLS group yet first gets one: the sender's device
  makes the first commit. The bytes have a correct clear header and random
  content (`application_bytes/2`), at the current epoch.

  Gives `{:ok, row}` or `{:error, reason}`, as the send did. Options:
  `:client_message_id`; `:fields`, more fields for the entry (for example
  a field that the server must ignore).
  """
  def send_encrypted(conversation_id, user, opts \\ []) do
    user_id = user_id(user)
    sender = %{user_id: user_id, device_id: sender_device(user_id)}

    with {:ok, epoch} <- current_epoch(conversation_id, sender) do
      entry =
        Map.merge(
          %{
            kind: :application,
            ciphertext: application_bytes(conversation_id, epoch),
            client_message_id:
              Keyword.get(opts, :client_message_id, Ecto.UUID.generate())
          },
          Map.new(Keyword.get(opts, :fields, []))
        )

      case ConversationLog.append(conversation_id, sender, entry) do
        {:ok, row, _outcome} -> {:ok, row}
        {:error, reason, _state} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  @doc "Like `send_encrypted/3`, and raises if the send is refused."
  def send_encrypted!(conversation_id, user, opts \\ []) do
    {:ok, row} = send_encrypted(conversation_id, user, opts)
    row
  end

  @doc """
  Starts the MLS group of a conversation that has none: the person's device
  (`sender_device/1`) makes the first commit. Gives the new epoch.
  """
  def start_group!(conversation_id, user) do
    user_id = user_id(user)

    {:ok, epoch} =
      current_epoch(conversation_id, %{
        user_id: user_id,
        device_id: sender_device(user_id)
      })

    epoch
  end

  @doc """
  The JSON body of `POST /api/v1/conversations/:id/messages` for an
  encrypted message at the conversation's current epoch (the group must
  exist, see `start_group!/2`). Option: `:client_message_id`.
  """
  def application_body(conversation_id, opts \\ []) do
    %{security_epoch: epoch} =
      Repo.get!(Famichat.Chat.Conversation, conversation_id)

    %{
      "kind" => "application",
      "ciphertext" => Base.encode64(application_bytes(conversation_id, epoch)),
      "client_message_id" =>
        Keyword.get(opts, :client_message_id, Ecto.UUID.generate())
    }
  end

  @doc """
  The enrolled device that `send_encrypted/3` uses for the person, made on
  first use in this test.
  """
  def sender_device(user_id) do
    case Process.get({:sender_device, user_id}) do
      nil ->
        device_id = device_fixture(Repo.get!(User, user_id))
        Process.put({:sender_device, user_id}, device_id)
        device_id

      device_id ->
        device_id
    end
  end

  # The epoch of the conversation's group. A conversation the sender is in
  # but that has no group yet gets its first commit from the sender.
  defp current_epoch(conversation_id, sender) do
    case Repo.get(Famichat.Chat.Conversation, conversation_id) do
      %{security_epoch: nil} ->
        case append_commit(conversation_id, sender) do
          {:ok, row, _outcome} -> {:ok, row.epoch + 1}
          {:error, reason, _state} -> {:error, reason}
          {:error, reason} -> {:error, reason}
        end

      %{security_epoch: epoch} ->
        {:ok, epoch}

      nil ->
        {:error, :not_found}
    end
  end

  defp user_id(%User{id: id}), do: id
  defp user_id(id) when is_binary(id), do: id

  @doc "Revokes a device, as `Famichat.Auth.Sessions.revoke_device/2` does."
  def revoke_device(device_id) do
    UserDevice
    |> Repo.get_by!(device_id: device_id)
    |> Ecto.Changeset.change(revoked_at: DateTime.utc_now())
    |> Repo.update!()
  end

  @doc "A vector with its variable-length integer length (RFC 9420, 2.1.2)."
  def vector(bytes) when byte_size(bytes) < 64,
    do: <<0::2, byte_size(bytes)::6>> <> bytes

  def vector(bytes) when byte_size(bytes) < 16_384,
    do: <<1::2, byte_size(bytes)::14>> <> bytes

  def vector(bytes), do: <<2::2, byte_size(bytes)::30>> <> bytes
end
