defmodule Famichat.Chat.RosterVersionTest do
  @moduledoc """
  `conversations.roster_version`: a number that only goes up, raised by the
  database in the same transaction as each change to the roster.
  """
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Accounts.{HouseholdMembership, UserDevice}

  alias Famichat.Chat.{
    Conversation,
    ConversationLog,
    ConversationMember,
    ConversationService
  }

  alias Famichat.ChatFixtures

  setup do
    family = ChatFixtures.family_fixture()
    alice = ChatFixtures.user_fixture(%{family_id: family.id})
    bob = ChatFixtures.user_fixture(%{family_id: family.id})

    direct =
      ChatFixtures.conversation_fixture(%{
        family: family,
        conversation_type: :direct,
        user1: alice,
        user2: bob
      })

    family_chat =
      ChatFixtures.conversation_fixture(%{
        family: family,
        conversation_type: :family
      })

    %{
      family: family,
      alice: alice,
      bob: bob,
      direct: direct,
      family_chat: family_chat
    }
  end

  describe "the roster version goes up with each change to the roster" do
    test "a device that enrols, is revoked, or is deleted",
         %{alice: alice, direct: direct, family_chat: family_chat} do
      before = versions([direct, family_chat])

      device = device_fixture(alice)
      after_enrol = versions([direct, family_chat])
      assert gone_up?(before, after_enrol)

      revoke_device(device)
      after_revoke = versions([direct, family_chat])
      assert gone_up?(after_enrol, after_revoke)

      other = device_fixture(alice)
      after_other = versions([direct, family_chat])
      Repo.delete!(Repo.get_by!(UserDevice, device_id: other))
      assert gone_up?(after_other, versions([direct, family_chat]))
    end

    test "a device whose credential is cleared", %{alice: alice, direct: direct} do
      device = device_fixture(alice)
      before = version(direct)

      UserDevice
      |> Repo.get_by!(device_id: device)
      |> Ecto.Changeset.change(mls_credential: nil, mls_signature_key: nil)
      |> Repo.update!()

      assert version(direct) > before
    end

    @tag req: ["MEM-01", "MEM-09"]
    test "a member who joins or leaves a conversation",
         %{alice: alice, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})

      {:ok, group} =
        ConversationService.create_group_conversation(
          alice.id,
          family.id,
          "Group"
        )

      before = version(group)

      Repo.insert!(%ConversationMember{
        conversation_id: group.id,
        user_id: carol.id
      })

      after_join = version(group)
      assert after_join > before

      Repo.delete_all(
        from p in ConversationMember,
          where: p.conversation_id == ^group.id and p.user_id == ^carol.id
      )

      assert version(group) > after_join
    end

    test "a member who joins or leaves the family, for the family conversation",
         %{family: family, family_chat: family_chat, direct: direct} do
      carol = ChatFixtures.user_fixture()
      before = versions([family_chat, direct])

      Repo.insert!(%HouseholdMembership{
        family_id: family.id,
        user_id: carol.id,
        role: :member
      })

      [family_after, direct_after] = versions([family_chat, direct])
      assert family_after > hd(before)
      # Carol joined the family, not the direct conversation.
      assert direct_after == List.last(before)

      Repo.delete_all(
        from m in HouseholdMembership,
          where: m.family_id == ^family.id and m.user_id == ^carol.id
      )

      assert version(family_chat) > family_after
    end

    test "a device in the roster of several conversations raises each of them",
         %{alice: alice, direct: direct, family_chat: family_chat} do
      [direct_before, family_before] = versions([direct, family_chat])
      revoke_device(device_fixture(alice))
      [direct_after, family_after] = versions([direct, family_chat])

      assert direct_after > direct_before
      assert family_after > family_before
    end
  end

  describe "the roster version stays the same when the roster does" do
    test "a device that signs in but has not enrolled", %{
      alice: alice,
      direct: direct
    } do
      before = version(direct)
      _signed_in = device_fixture(alice, enrolled: false)
      assert version(direct) == before
    end

    test "a device that is already revoked is changed again",
         %{alice: alice, direct: direct} do
      device = device_fixture(alice)
      revoke_device(device)
      before = version(direct)

      UserDevice
      |> Repo.get_by!(device_id: device)
      |> Ecto.Changeset.change(revoked_at: DateTime.utc_now())
      |> Repo.update!()

      assert version(direct) == before
    end

    test "commits and messages", %{alice: alice, bob: bob, direct: direct} do
      alice_device = %{user_id: alice.id, device_id: device_fixture(alice)}
      bob_device = device_fixture(bob)
      before = version(direct)

      {:ok, _, :appended} =
        append_commit(direct.id, alice_device, add: [bob_device])

      assert version(direct) == before
    end
  end

  describe "the roster version only goes up" do
    test "the database refuses to lower it", %{direct: direct} do
      bump(direct)
      high = version(direct)

      error =
        assert_raise Postgrex.Error, fn ->
          Repo.update_all(
            from(c in Conversation, where: c.id == ^direct.id),
            set: [roster_version: high - 1]
          )
        end

      assert error.postgres.constraint == "conversations_roster_version_only_up"
      assert version(direct) == high
    end
  end

  describe "a roster read carries its version" do
    test "the version is the one of the roster in the same answer",
         %{alice: alice, bob: bob, direct: direct} do
      alice_device = device_fixture(alice)
      bob_device = device_fixture(bob)

      {:ok, before} = ConversationLog.state(direct.id, alice.id)
      assert before.roster_version == version(direct)
      assert length(before.roster) == 2

      revoke_device(bob_device)

      {:ok, later} = ConversationLog.state(direct.id, alice.id)
      assert later.roster_version > before.roster_version
      assert later.roster == [%{device_id: alice_device, user_id: alice.id}]
    end

    test "the stale answer carries it too", %{alice: alice, direct: direct} do
      sender = %{user_id: alice.id, device_id: device_fixture(alice)}

      assert {:error, :stale, state} =
               ConversationLog.append(direct.id, sender, %{
                 kind: :application,
                 ciphertext: application_bytes(direct.id, 0),
                 client_message_id: Ecto.UUID.generate()
               })

      assert state.roster_version == version(direct)
      assert state.group_orphaned == false
    end
  end

  defp version(conversation),
    do: Repo.get!(Conversation, conversation.id).roster_version

  defp versions(conversations), do: Enum.map(conversations, &version/1)

  defp gone_up?(before, later),
    do: Enum.zip(before, later) |> Enum.all?(fn {b, l} -> l > b end)

  defp bump(conversation),
    do:
      Repo.query!("SELECT roster_bump($1::uuid[])", [
        [Ecto.UUID.dump!(conversation.id)]
      ])
end
