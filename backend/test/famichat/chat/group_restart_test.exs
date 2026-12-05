defmodule Famichat.Chat.GroupRestartTest do
  @moduledoc """
  An orphaned MLS group (no device of it is in the roster) can start again
  with a new first commit. A group with a device in the roster cannot.
  """
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Chat.{
    Conversation,
    ConversationLog,
    ConversationMember,
    Message,
    MlsValidator
  }

  alias Famichat.ChatFixtures
  alias Famichat.MlsTestClient, as: Client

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

    alice_phone = %{user_id: alice.id, device_id: device_fixture(alice)}
    bob_phone = %{user_id: bob.id, device_id: device_fixture(bob)}

    # Alice starts the group, adds Bob's phone and renews her leaf (epoch 2);
    # both send a message.
    {:ok, _, :appended} =
      append_commit(conversation.id, alice_phone, add: [bob_phone.device_id])

    {:ok, _, :appended} = append_commit(conversation.id, alice_phone)

    {:ok, _, :appended} = send_message(conversation, alice_phone)
    {:ok, _, :appended} = send_message(conversation, bob_phone)

    %{
      conversation: conversation,
      alice: alice,
      bob: bob,
      alice_phone: alice_phone,
      bob_phone: bob_phone
    }
  end

  describe "a group whose devices are all revoked" do
    test "is orphaned, and a new device of a member starts it again",
         %{conversation: c, alice: alice, bob: bob} = ctx do
      revoke_device(ctx.alice_phone.device_id)
      revoke_device(ctx.bob_phone.device_id)

      {:ok, state} = ConversationLog.state(c.id, bob.id)
      assert state.group_orphaned
      old_epoch = state.security_epoch

      # The end of the old group's rows, so that a device that starts the
      # group again moves past them.
      assert state.latest_message_seq ==
               Repo.one(
                 from m in Message,
                   where: m.conversation_id == ^c.id,
                   select: max(m.message_seq)
               )

      bob_laptop = %{user_id: bob.id, device_id: device_fixture(bob)}
      alice_laptop = %{user_id: alice.id, device_id: device_fixture(alice)}

      assert {:ok, %Message{epoch: 0}, :appended} =
               append_commit(c.id, bob_laptop, add: [alice_laptop.device_id])

      assert security_epoch(c) == 1
      assert old_epoch == 2

      {:ok, state} = ConversationLog.state(c.id, bob.id)
      refute state.group_orphaned

      # The revoked devices of the old group do not block the new group.
      assert {:ok, row, :appended} = send_message(c, bob_laptop, "hello again")
      assert row.epoch == 1

      assert {:application, "hello again"} =
               Client.process!(
                 client(alice_laptop.device_id),
                 c.id,
                 row.ciphertext
               )

      # The server's group is the new one: Bob's and Alice's laptops.
      assert members(c) ==
               Enum.sort(
                 Enum.map([bob_laptop, alice_laptop], &key(&1.device_id))
               )
    end
  end

  describe "a group whose last device belongs to someone who left" do
    test "is orphaned too", %{conversation: c, alice: alice, bob: bob} = ctx do
      revoke_device(ctx.bob_phone.device_id)

      Repo.delete_all(
        from p in ConversationMember,
          where: p.conversation_id == ^c.id and p.user_id == ^alice.id
      )

      {:ok, state} = ConversationLog.state(c.id, bob.id)
      assert state.group_orphaned

      bob_laptop = %{user_id: bob.id, device_id: device_fixture(bob)}

      assert {:ok, %Message{epoch: 0}, :appended} =
               append_commit(c.id, bob_laptop)
    end
  end

  describe "a group with a device in the roster" do
    test "is not orphaned, and a new first commit is stale",
         %{conversation: c, bob: bob} = ctx do
      # Alice's phone is revoked, Bob's phone is still active.
      revoke_device(ctx.alice_phone.device_id)

      {:ok, state} = ConversationLog.state(c.id, bob.id)
      refute state.group_orphaned
      before = Repo.get!(Conversation, c.id)

      bob_laptop = %{user_id: bob.id, device_id: device_fixture(bob)}

      assert {:error, :stale, %{group_orphaned: false}} =
               append_commit(c.id, bob_laptop)

      after_refusal = Repo.get!(Conversation, c.id)
      assert after_refusal.security_epoch == before.security_epoch
      assert after_refusal.mls_public_group == before.mls_public_group
    end

    test "an orphaned group needs the GroupInfo of the new group",
         %{conversation: c, bob: bob} = ctx do
      revoke_device(ctx.alice_phone.device_id)
      revoke_device(ctx.bob_phone.device_id)
      bob_laptop = %{user_id: bob.id, device_id: device_fixture(bob)}

      assert {:error, :stale, %{group_orphaned: true}} =
               append_commit(c.id, bob_laptop, [], group_info: nil)

      # A GroupInfo with another member than the sender is refused.
      bob_tablet = device_fixture(bob)
      others = Client.create_group!(client(bob_tablet), c.id)

      assert {:error, {:invalid, :group_info, :members}} =
               append_commit(c.id, bob_laptop, [], group_info: others)
    end
  end

  describe "two devices start an orphaned group at once" do
    test "one wins, the other is stale",
         %{conversation: c, alice: alice, bob: bob} = ctx do
      revoke_device(ctx.alice_phone.device_id)
      revoke_device(ctx.bob_phone.device_id)

      bob_laptop = %{user_id: bob.id, device_id: device_fixture(bob)}
      alice_laptop = %{user_id: alice.id, device_id: device_fixture(alice)}

      from_bob = commit_entry(c.id, bob_laptop.device_id)
      from_alice = commit_entry(c.id, alice_laptop.device_id)

      assert {:ok, _, :appended} =
               ConversationLog.append(c.id, bob_laptop, from_bob)

      assert {:error, :stale, %{security_epoch: 1, group_orphaned: false}} =
               ConversationLog.append(c.id, alice_laptop, from_alice)

      assert members(c) == [key(bob_laptop.device_id)]
    end
  end

  defp send_message(conversation, sender, text \\ "hello") do
    ConversationLog.append(conversation.id, sender, %{
      kind: :application,
      ciphertext: message_bytes(conversation.id, sender.device_id, text),
      client_message_id: Ecto.UUID.generate()
    })
  end

  defp security_epoch(conversation),
    do: Repo.get!(Conversation, conversation.id).security_epoch

  defp members(conversation) do
    {:ok, summary} =
      MlsValidator.group_summary(
        Repo.get!(Conversation, conversation.id).mls_public_group
      )

    Enum.sort(summary.members)
  end

  defp key(device_id), do: Client.signature_key!(client(device_id))
end
