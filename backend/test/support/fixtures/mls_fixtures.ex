defmodule Famichat.MlsFixtures do
  @moduledoc """
  MLS bytes and enrolled devices for tests of the MLS delivery service.

  The hand-built messages have a correct clear header (RFC 9420, section 6)
  and random bytes where the encrypted or signed parts would be. The server
  reads only the header, so they stand in for what a client sends. Real bytes
  from OpenMLS are in `test/support/fixtures/mls/golden_messages.json`
  (`golden/0`).
  """

  alias Famichat.Accounts.{User, UserDevice}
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
  A device of `user`. With `enrolled: true` (the default) it has an MLS
  credential and a signature key, as after its first KeyPackage upload.
  Returns the device id.
  """
  def device_fixture(%User{} = user, opts \\ []) do
    device_id = Ecto.UUID.generate()

    mls =
      if Keyword.get(opts, :enrolled, true) do
        %{
          mls_credential: <<1::16>> <> vector(device_id),
          mls_signature_key: signature_key()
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
