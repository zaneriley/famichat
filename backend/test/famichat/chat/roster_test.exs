defmodule Famichat.Chat.RosterTest do
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Chat.{ConversationParticipant, Roster}
  alias Famichat.ChatFixtures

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

    %{family: family, conversation: conversation, alice: alice, bob: bob}
  end

  describe "the roster of a conversation" do
    @tag req: "MEM-09"
    test "is every enrolled, active device of every member",
         %{conversation: conversation, alice: alice, bob: bob} do
      alice_phone = device_fixture(alice)
      alice_laptop = device_fixture(alice)
      bob_phone = device_fixture(bob)

      assert Enum.sort(Roster.devices(conversation)) ==
               Enum.sort([
                 %{device_id: alice_phone, user_id: alice.id},
                 %{device_id: alice_laptop, user_id: alice.id},
                 %{device_id: bob_phone, user_id: bob.id}
               ])
    end

    @tag req: ["MEM-09", "DEV-02"]
    test "has no device that is revoked",
         %{conversation: conversation, alice: alice, bob: bob} do
      alice_phone = device_fixture(alice)
      bob_phone = device_fixture(bob)

      revoke_device(bob_phone)

      assert Roster.devices(conversation) ==
               [%{device_id: alice_phone, user_id: alice.id}]
    end

    test "has no device that has not uploaded a credential",
         %{conversation: conversation, alice: alice, bob: bob} do
      alice_phone = device_fixture(alice)
      _signed_in_only = device_fixture(bob, enrolled: false)

      assert Roster.devices(conversation) ==
               [%{device_id: alice_phone, user_id: alice.id}]
    end

    test "has no device of a person who is not a member",
         %{conversation: conversation, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      _carol_phone = device_fixture(carol)

      assert Roster.devices(conversation) == []
    end

    test "loses the devices of a member who leaves",
         %{conversation: conversation, alice: alice, bob: bob} do
      alice_phone = device_fixture(alice)
      _bob_phone = device_fixture(bob)

      Repo.delete_all(
        from p in ConversationParticipant,
          where: p.conversation_id == ^conversation.id and p.user_id == ^bob.id
      )

      assert Roster.devices(conversation) ==
               [%{device_id: alice_phone, user_id: alice.id}]
    end

    test "of a family conversation follows the members of the family",
         %{family: family, alice: alice, bob: bob} do
      conversation =
        ChatFixtures.conversation_fixture(%{
          family: family,
          conversation_type: :family
        })

      alice_phone = device_fixture(alice)
      bob_phone = device_fixture(bob)

      other_family = ChatFixtures.family_fixture()
      stranger = ChatFixtures.user_fixture(%{family_id: other_family.id})
      _stranger_phone = device_fixture(stranger)

      assert conversation
             |> Roster.devices()
             |> Enum.map(& &1.device_id)
             |> Enum.sort() == Enum.sort([alice_phone, bob_phone])
    end
  end

  describe "a device that may act as a client" do
    test "belongs to the user and is not revoked", %{alice: alice, bob: bob} do
      device_id = device_fixture(alice)

      assert {:ok, device} = Roster.active_device(alice.id, device_id)
      assert Roster.enrolled?(device)

      assert {:error, :device_not_active} =
               Roster.active_device(bob.id, device_id)

      assert {:error, :device_not_active} =
               Roster.active_device(alice.id, "no-such-device")

      revoke_device(device_id)

      assert {:error, :device_not_active} =
               Roster.active_device(alice.id, device_id)
    end
  end
end
