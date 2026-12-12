defmodule Famichat.Chat.KeyPackagesTest do
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Accounts.UserDevice
  alias Famichat.Chat.{KeyPackage, KeyPackages, Roster}
  alias Famichat.ChatFixtures
  alias Famichat.MlsTestClient

  setup do
    family = ChatFixtures.family_fixture()
    alice = ChatFixtures.user_fixture(%{family_id: family.id})
    bob = ChatFixtures.user_fixture(%{family_id: family.id})

    conversation =
      ChatFixtures.conversation_fixture(%{
        family: family,
        conversation_type: :direct,
        user1: alice,
        user2: bob
      })

    %{
      family: family,
      conversation: conversation,
      alice: %{user_id: alice.id, device_id: device_fixture(alice)},
      bob: %{user_id: bob.id, device_id: device_fixture(bob, enrolled: false)},
      bob_user: bob
    }
  end

  @tag req: "DEV-07"
  test "another active device requires a proof for this exact key", %{
    bob_user: user,
    bob: phone,
    conversation: conversation
  } do
    {public, private} = :crypto.generate_key(:eddsa, :ed25519)
    signer = device_fixture(user)

    Repo.get_by!(UserDevice, device_id: signer)
    |> Ecto.Changeset.change(mls_signature_key: public)
    |> Repo.update!()

    package = key_package(phone.device_id)

    {:ok, %{signature_key: key}} =
      Famichat.Chat.MlsHeader.read_key_package(package)

    request = fn target_key ->
      bytes =
        IO.iodata_to_binary([
          "Famichat device approval v1",
          0,
          Ecto.UUID.dump!(user.id),
          Ecto.UUID.dump!(signer),
          public,
          Ecto.UUID.dump!(phone.device_id),
          target_key
        ])

      signature = :crypto.sign(:eddsa, :none, bytes, [private, :ed25519])
      %{"by" => signer, "signature" => Base.encode64(signature)}
    end

    assert {:error, :approval_required} = KeyPackages.publish(phone, [package])

    assert {:error, :invalid_approval} =
             KeyPackages.publish(
               phone,
               [package],
               nil,
               request.(signature_key())
             )

    refute Map.has_key?(Roster.proofs(conversation), phone.device_id)
    proof = request.(key)
    assert {:ok, _} = KeyPackages.publish(phone, [package], nil, proof)

    assert Roster.proofs(conversation)[phone.device_id] ==
             %{signature_key: Base.encode64(key), approval: proof}

    assert {:ok, _} = KeyPackages.publish(phone, [key_package(phone.device_id)])
    assert Roster.proofs(conversation)[phone.device_id].approval == proof
  end

  describe "a device uploads KeyPackages" do
    @tag req: "DEV-03"
    test "the first upload sets the credential and the signature key of the device",
         %{bob: bob} do
      assert {:ok, %{available: 2, last_resort: false}} =
               KeyPackages.publish(bob, [
                 key_package(bob.device_id),
                 key_package(bob.device_id)
               ])

      device = Repo.get_by!(UserDevice, device_id: bob.device_id)

      assert device.mls_signature_key ==
               MlsTestClient.signature_key!(client(bob.device_id))

      # A basic credential (type 1) whose identity is the 16 bytes of the
      # device id, as the client core writes it.
      assert device.mls_credential ==
               <<1::16, 16>> <> Ecto.UUID.dump!(bob.device_id)
    end

    @tag req: "DEV-03"
    test "a KeyPackage whose credential names another device is refused",
         %{bob: bob} do
      # The golden KeyPackage is real OpenMLS bytes with the identity
      # "bob-device", which is not a device id.
      golden = Base.decode64!(golden()["key_package"]["bytes"])

      assert {:error, {:invalid, :key_packages, :identity}} =
               KeyPackages.publish(bob, [golden])

      # A real client that names another device id.
      other_device = Ecto.UUID.dump!(Ecto.UUID.generate())
      other = MlsTestClient.key_package!(MlsTestClient.new!(other_device))

      assert {:error, {:invalid, :key_packages, :identity}} =
               KeyPackages.publish(bob, [other])

      # Nothing was enrolled or stored.
      device = Repo.get_by!(UserDevice, device_id: bob.device_id)
      assert device.mls_signature_key == nil
      assert Repo.all(KeyPackage) == []
    end

    test "an upload with another signature key is refused", %{bob: bob} do
      key = MlsTestClient.signature_key!(client(bob.device_id))
      {:ok, _} = KeyPackages.publish(bob, [key_package(bob.device_id)])
      # Another client of the same device id: another signature key.
      other =
        MlsTestClient.key_package!(
          MlsTestClient.new!(Ecto.UUID.dump!(bob.device_id))
        )

      assert {:error, :signature_key_mismatch} =
               KeyPackages.publish(bob, [other])

      # One upload cannot mix two clients either.
      assert {:error, :signature_key_mismatch} =
               KeyPackages.publish(bob, [key_package(bob.device_id), other])

      assert Repo.get_by!(UserDevice, device_id: bob.device_id).mls_signature_key ==
               key

      assert {:ok, %{available: 1}} = KeyPackages.supply(bob)
    end

    test "a KeyPackage of another device is refused",
         %{alice: alice, bob: bob} do
      # Bob replays a KeyPackage of Alice's device: its credential names
      # Alice's device. (The index on the signature key stays as a second
      # guard; a valid KeyPackage cannot reach it without Alice's private
      # key.)
      assert {:error, {:invalid, :key_packages, :identity}} =
               KeyPackages.publish(bob, [key_package(alice.device_id)])

      device = Repo.get_by!(UserDevice, device_id: bob.device_id)
      assert device.mls_signature_key == nil
      assert Repo.all(KeyPackage) == []
    end

    test "a KeyPackage whose signature does not hold is refused",
         %{bob: bob} do
      real = key_package(bob.device_id)
      size = byte_size(real)

      # The last byte of the KeyPackage signature.
      changed =
        binary_part(real, 0, size - 1) <>
          <<Bitwise.bxor(:binary.last(real), 1)>>

      assert {:error, {:invalid, :key_packages, :invalid}} =
               KeyPackages.publish(bob, [changed])

      # Hand-built bytes with a correct clear header and no valid signature.
      assert {:error, {:invalid, :key_packages, _code}} =
               KeyPackages.publish(bob, [key_package_bytes(signature_key())])

      assert Repo.all(KeyPackage) == []

      assert Repo.get_by!(UserDevice, device_id: bob.device_id).mls_credential ==
               nil
    end

    test "a device that enrols joins the roster",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert Enum.map(Roster.devices(conversation), & &1.device_id) ==
               [alice.device_id]

      {:ok, _} = KeyPackages.publish(bob, [key_package(bob.device_id)])

      assert conversation
             |> Roster.devices()
             |> Enum.map(& &1.device_id)
             |> Enum.sort() == Enum.sort([alice.device_id, bob.device_id])
    end

    test "the same KeyPackage is stored once", %{bob: bob} do
      key_package = key_package(bob.device_id)

      assert {:ok, %{available: 1}} =
               KeyPackages.publish(bob, [key_package, key_package])

      assert {:ok, %{available: 1}} = KeyPackages.publish(bob, [key_package])
    end

    test "a new last-resort KeyPackage replaces the old one", %{bob: bob} do
      first = key_package(bob.device_id)
      second = key_package(bob.device_id)

      assert {:ok, %{available: 0, last_resort: true}} =
               KeyPackages.publish(bob, [], first)

      assert {:ok, %{available: 0, last_resort: true}} =
               KeyPackages.publish(bob, [], second)

      assert [%KeyPackage{bytes: ^second, last_resort: true}] =
               Repo.all(KeyPackage)
    end

    test "bytes that are not a KeyPackage of cipher suite 1 in its lifetime are refused",
         %{bob: bob} do
      key = signature_key()
      past = System.os_time(:second) - 60

      <<start::binary-size(6), _suite::16, rest::binary>> =
        key_package_bytes(key)

      assert {:error, {:invalid, :key_packages, :unexpected_wire_format}} =
               KeyPackages.publish(bob, [welcome_bytes()])

      assert {:error, {:invalid, :key_packages, :truncated}} =
               KeyPackages.publish(bob, [
                 binary_part(key_package_bytes(key), 0, 40)
               ])

      # Another suite: the signature covers the suite, so the change is
      # refused. A real KeyPackage of the classical suite is refused with
      # `wrong_ciphersuite` (mls_validator/tests/check.rs, SEC-05).
      assert {:error, {:invalid, :key_packages, :invalid}} =
               KeyPackages.publish(bob, [start <> <<0x0001::16>> <> rest])

      assert {:error, {:invalid, :key_packages, :expired}} =
               KeyPackages.publish(bob, [
                 key_package_bytes(key, not_after: past)
               ])

      assert {:error, {:invalid, :last_resort, :expired}} =
               KeyPackages.publish(
                 bob,
                 [],
                 key_package_bytes(key, not_after: past)
               )

      assert {:error, {:too_large, :key_packages, _max}} =
               KeyPackages.publish(bob, [
                 :binary.copy(<<0>>, KeyPackages.max_bytes() + 1)
               ])

      assert {:error, {:invalid, :key_packages, :missing}} =
               KeyPackages.publish(bob, [])

      assert Repo.all(KeyPackage) == []

      assert Repo.get_by!(UserDevice, device_id: bob.device_id).mls_credential ==
               nil
    end

    test "a revoked device cannot upload", %{bob: bob} do
      revoke_device(bob.device_id)

      assert {:error, :device_not_active} =
               KeyPackages.publish(bob, [key_package(bob.device_id)])

      assert {:error, :device_not_active} = KeyPackages.supply(bob)
    end
  end

  describe "a KeyPackage is given once; the last-resort KeyPackage is given again" do
    setup %{bob: bob} do
      first = key_package(bob.device_id)
      second = key_package(bob.device_id)
      last_resort = key_package(bob.device_id)

      {:ok, %{available: 2, last_resort: true}} =
        KeyPackages.publish(bob, [first, second], last_resort)

      %{first: first, second: second, last_resort: last_resort}
    end

    test "each claim gives another KeyPackage, then the last-resort one every time",
         %{conversation: conversation, alice: alice, bob: bob} = context do
      claim = fn ->
        {:ok, [claimed]} =
          KeyPackages.claim(conversation.id, alice, [bob.device_id])

        claimed
      end

      first = claim.()
      assert {:ok, %{available: 1, last_resort: true}} = KeyPackages.supply(bob)

      second = claim.()
      assert {:ok, %{available: 0, last_resort: true}} = KeyPackages.supply(bob)

      assert [first.last_resort, second.last_resort] == [false, false]

      assert Enum.sort([first.key_package, second.key_package]) ==
               Enum.sort([context.first, context.second])

      for _ <- 1..3 do
        assert claim.() == %{
                 device_id: bob.device_id,
                 key_package: context.last_resort,
                 last_resort: true
               }
      end

      # The device uploads more: a claim gives a fresh one again.
      fresh = key_package(bob.device_id)

      {:ok, %{available: 1}} = KeyPackages.publish(bob, [fresh])
      assert %{key_package: ^fresh, last_resort: false} = claim.()
    end

    test "a device without a last-resort KeyPackage gives nothing when it runs out",
         %{conversation: conversation, alice: alice, bob: bob} do
      Repo.delete_all(from k in KeyPackage, where: k.last_resort)

      for _ <- 1..2 do
        assert {:ok, [%{key_package: bytes}]} =
                 KeyPackages.claim(conversation.id, alice, [bob.device_id])

        assert is_binary(bytes)
      end

      assert {:ok, [%{key_package: nil, last_resort: false}]} =
               KeyPackages.claim(conversation.id, alice, [bob.device_id])
    end

    test "an expired KeyPackage is not given and not counted",
         %{conversation: conversation, alice: alice, bob: bob} do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      Repo.update_all(KeyPackage, set: [expires_at: past])

      assert {:ok, %{available: 0, last_resort: false}} =
               KeyPackages.supply(bob)

      assert {:ok, [%{key_package: nil}]} =
               KeyPackages.claim(conversation.id, alice, [bob.device_id])
    end

    test "one claim gives one KeyPackage for each device, in the order asked",
         %{
           conversation: conversation,
           alice: alice,
           bob: bob,
           bob_user: bob_user
         } =
           context do
      # Exercise the claim path with two already enrolled devices.
      tablet = %{bob | device_id: device_fixture(bob_user)}
      tablet_key_package = key_package(tablet.device_id)
      {:ok, _} = KeyPackages.publish(tablet, [tablet_key_package])

      assert {:ok, [from_tablet, from_phone]} =
               KeyPackages.claim(conversation.id, alice, [
                 tablet.device_id,
                 bob.device_id
               ])

      assert from_tablet == %{
               device_id: tablet.device_id,
               key_package: tablet_key_package,
               last_resort: false
             }

      assert from_phone.device_id == bob.device_id
      assert from_phone.key_package in [context.first, context.second]
    end
  end

  describe "who may claim, and for which devices" do
    setup %{bob: bob} do
      {:ok, _} = KeyPackages.publish(bob, [key_package(bob.device_id)])

      :ok
    end

    test "the caller must be a member of the conversation",
         %{conversation: conversation, family: family, bob: bob} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      outsider = %{user_id: carol.id, device_id: device_fixture(carol)}

      assert {:error, :not_found} =
               KeyPackages.claim(conversation.id, outsider, [bob.device_id])

      assert {:ok, %{available: 1}} = KeyPackages.supply(bob)
    end

    test "each device must be in the roster of the conversation",
         %{conversation: conversation, family: family, alice: alice, bob: bob} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      carol_device = device_fixture(carol)

      assert {:error, {:not_in_roster, [^carol_device]}} =
               KeyPackages.claim(conversation.id, alice, [
                 bob.device_id,
                 carol_device
               ])

      # Nothing was claimed.
      assert {:ok, %{available: 1}} = KeyPackages.supply(bob)

      revoke_device(bob.device_id)

      assert {:error, {:not_in_roster, [_]}} =
               KeyPackages.claim(conversation.id, alice, [bob.device_id])
    end

    test "a revoked device cannot claim",
         %{conversation: conversation, alice: alice, bob: bob} do
      revoke_device(alice.device_id)

      assert {:error, :device_not_active} =
               KeyPackages.claim(conversation.id, alice, [bob.device_id])
    end

    test "the list of devices must be a list of different ids",
         %{conversation: conversation, alice: alice, bob: bob} do
      for device_ids <- [nil, [], "x", [1], [bob.device_id, bob.device_id]] do
        assert {:error, {:invalid, :device_ids, :format}} =
                 KeyPackages.claim(conversation.id, alice, device_ids)
      end
    end
  end

  describe "telemetry" do
    test "carries ids, sizes and counts, and no bytes",
         %{conversation: conversation, alice: alice, bob: bob} do
      handler = "key-packages-test-#{System.unique_integer()}"
      test = self()

      :telemetry.attach_many(
        handler,
        [
          [:famichat, :key_packages, :publish, :stop],
          [:famichat, :key_packages, :claim, :stop]
        ],
        fn [_, _, operation, _], _measurements, metadata, device_ids ->
          if metadata.device_id in device_ids do
            send(
              test,
              {operation, Map.delete(metadata, :telemetry_span_context)}
            )
          end
        end,
        [alice.device_id, bob.device_id]
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      key_package = key_package(bob.device_id)
      {:ok, _} = KeyPackages.publish(bob, [key_package])

      assert_receive {:publish, published}

      assert published == %{
               device_id: bob.device_id,
               count: 1,
               last_resort: false,
               size: byte_size(key_package),
               result: :ok
             }

      {:ok, _} = KeyPackages.claim(conversation.id, alice, [bob.device_id])

      assert_receive {:claim, claimed}

      assert claimed == %{
               conversation_id: conversation.id,
               device_id: alice.device_id,
               requested: 1,
               given: 1,
               last_resort: 0,
               result: :ok
             }
    end
  end
end
