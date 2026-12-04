defmodule Famichat.Chat.ConversationServiceTest do
  use Famichat.DataCase

  alias Famichat.Chat.{
    Conversation,
    ConversationParticipant,
    ConversationService,
    GroupConversationPrivileges
  }

  alias Famichat.Accounts.HouseholdMembership
  alias Famichat.Repo
  import Famichat.ChatFixtures
  import Ecto.Query

  describe "create_direct_conversation/2 self conversations" do
    test "creates a self conversation if not exists" do
      user = user_fixture()

      # Create a self conversation
      {:ok, conversation} =
        ConversationService.create_direct_conversation(user.id, user.id)

      # Implementation uses direct instead of self
      assert conversation.conversation_type == :direct
      membership = Repo.get_by!(HouseholdMembership, user_id: user.id)
      assert conversation.family_id == membership.family_id
      assert Enum.any?(conversation.explicit_users, fn u -> u.id == user.id end)
    end

    test "returns existing self conversation when already created" do
      user = user_fixture()

      {:ok, conv1} =
        ConversationService.create_direct_conversation(user.id, user.id)

      {:ok, conv2} =
        ConversationService.create_direct_conversation(user.id, user.id)

      assert conv1.id == conv2.id

      # Optionally, you can check a log or telemetry event to know it was re-used.
    end

    test "same-user direct conversation remains :direct with one participant row" do
      user = user_fixture()

      {:ok, conversation} =
        ConversationService.create_direct_conversation(user.id, user.id)

      assert conversation.conversation_type == :direct

      assert conversation.direct_key ==
               Conversation.compute_direct_key(
                 user.id,
                 user.id,
                 conversation.family_id
               )

      participant_ids =
        from(p in ConversationParticipant,
          where: p.conversation_id == ^conversation.id,
          select: p.user_id
        )
        |> Repo.all()

      assert participant_ids == [user.id]

      member_ids =
        conversation
        |> ConversationService.list_members()
        |> Enum.map(& &1.id)

      assert member_ids == [user.id]
    end
  end

  describe "create_direct_conversation/2 distinct conversations" do
    setup do
      family = family_fixture()
      user1 = user_fixture(%{family_id: family.id})
      user2 = user_fixture(%{family_id: family.id})

      # Set up telemetry handler for the span
      ref = make_ref()
      parent = self()

      # Create a unique handler name
      handler_id = System.unique_integer([:positive])
      handler_name = "test-telemetry-handler-#{handler_id}"

      :ok =
        :telemetry.attach_many(
          handler_name,
          [
            [
              :famichat,
              :conversation_service,
              :create_direct_conversation,
              :start
            ],
            [
              :famichat,
              :conversation_service,
              :create_direct_conversation,
              :stop
            ],
            [
              :famichat,
              :conversation_service,
              :create_direct_conversation,
              :exception
            ]
          ],
          fn event_name, measurements, metadata, _ ->
            send(
              parent,
              {:telemetry_event, ref, event_name, measurements, metadata}
            )
          end,
          nil
        )

      on_exit(fn ->
        :telemetry.detach(handler_name)
      end)

      {:ok, family: family, user1: user1, user2: user2, ref: ref}
    end

    @tag req: "CNV-01"
    test "creates a direct conversation for users in the same family", %{
      family: family,
      user1: user1,
      user2: user2
    } do
      {:ok, conversation} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      assert conversation.conversation_type == :direct
      assert conversation.family_id == family.id

      user_ids = Enum.map(conversation.explicit_users, & &1.id)
      assert user1.id in user_ids
      assert user2.id in user_ids
    end

    test "returns existing direct conversation when already created", %{
      user1: user1,
      user2: user2
    } do
      {:ok, conv1} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      {:ok, conv2} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      assert conv1.id == conv2.id
    end

    @tag req: "CNV-01"
    test "fails when users are not in the same family", %{ref: ref} do
      family1 = family_fixture()
      family2 = family_fixture()

      user1 = user_fixture(%{family_id: family1.id})
      user2 = user_fixture(%{family_id: family2.id})

      {:error, reason} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      assert reason == :different_families

      # Assert telemetry stop event is received
      assert_receive {:telemetry_event, ^ref,
                      [
                        :famichat,
                        :conversation_service,
                        :create_direct_conversation,
                        :stop
                      ], _measurements, metadata},
                     500

      assert metadata.result == "error"
    end

    test "fails when one user does not exist", %{ref: ref} do
      family = family_fixture()
      user = user_fixture(%{family_id: family.id})

      {:error, reason} =
        ConversationService.create_direct_conversation(
          user.id,
          Ecto.UUID.generate()
        )

      assert reason == :user_not_found

      # Assert telemetry stop event is received
      assert_receive {:telemetry_event, ^ref,
                      [
                        :famichat,
                        :conversation_service,
                        :create_direct_conversation,
                        :stop
                      ], _measurements, metadata},
                     500

      assert metadata.result == "error"
    end

    @tag req: "CNV-01"
    test "create_direct_conversation/2 does not allow duplicate records", %{
      user1: user1,
      user2: user2
    } do
      {:ok, conversation} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      # Try to create the same conversation again
      {:ok, conversation2} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      # Assert that we got the same conversation back
      assert conversation.id == conversation2.id

      # Query for direct conversations with the given direct_key
      direct_key =
        Conversation.compute_direct_key(
          user1.id,
          user2.id,
          conversation.family_id
        )

      query =
        from c in Conversation,
          where: c.direct_key == ^direct_key and c.conversation_type == :direct

      # Count the conversations
      conversations = Repo.all(query)

      # Assert there's only one conversation with this direct_key
      assert length(conversations) == 1

      # Verify user associations
      assert length(conversation.explicit_users) == 2
      user_ids = Enum.map(conversation.explicit_users, & &1.id)
      assert user1.id in user_ids
      assert user2.id in user_ids
    end

    test "users shared across two families get distinct direct conversations",
         %{
           family: primary_family,
           user1: user1,
           user2: user2
         } do
      {:ok, conversation_one} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      assert conversation_one.family_id == primary_family.id

      other_family = family_fixture()
      membership_fixture(user1, other_family)
      membership_fixture(user2, other_family)

      primary_membership_user1 =
        Repo.get_by!(
          HouseholdMembership,
          user_id: user1.id,
          family_id: primary_family.id
        )

      primary_membership_user2 =
        Repo.get_by!(
          HouseholdMembership,
          user_id: user2.id,
          family_id: primary_family.id
        )

      Repo.delete!(primary_membership_user1)
      Repo.delete!(primary_membership_user2)

      {:ok, conversation_two} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      assert conversation_two.family_id == other_family.id
      refute conversation_two.id == conversation_one.id
      refute conversation_two.direct_key == conversation_one.direct_key
    end

    test "fails closed when users share multiple households", %{
      user1: user1,
      user2: user2
    } do
      other_family = family_fixture()
      membership_fixture(user1, other_family)
      membership_fixture(user2, other_family)

      assert {:error, :ambiguous_household} =
               ConversationService.create_direct_conversation(
                 user1.id,
                 user2.id
               )
    end

    test "create_direct_conversation/2 emits telemetry events for success case",
         %{user1: user1, user2: user2, ref: ref} do
      {:ok, _conversation} =
        ConversationService.create_direct_conversation(user1.id, user2.id)

      # Assert telemetry stop event is received
      assert_receive {:telemetry_event, ^ref,
                      [
                        :famichat,
                        :conversation_service,
                        :create_direct_conversation,
                        :stop
                      ], measurements, metadata},
                     500

      # Verify measurements contain execution time
      assert is_map(measurements)
      assert is_map(metadata)

      # Verify execution time stays within performance budget
      assert is_number(measurements.duration)
      # 500ms in nanoseconds
      assert measurements.duration < 500_000_000

      # Ensure user IDs are included in metadata
      assert metadata.user1_id
      assert metadata.user2_id

      # Ensure the result is captured in metadata
      assert metadata.result == "created"
    end

    test "create_direct_conversation/2 emits telemetry events for error case",
         %{user1: user1, ref: ref} do
      # Try to create a conversation with a non-existent user
      {:error, _reason} =
        ConversationService.create_direct_conversation(
          user1.id,
          Ecto.UUID.generate()
        )

      # Assert telemetry stop event is received
      assert_receive {:telemetry_event, ^ref,
                      [
                        :famichat,
                        :conversation_service,
                        :create_direct_conversation,
                        :stop
                      ], measurements, metadata},
                     500

      # Verify measurements and metadata
      assert is_map(measurements)
      assert is_map(metadata)

      # Ensure the error result is captured in metadata
      assert metadata.result == "error"
    end
  end

  describe "membership helpers" do
    test "list_conversations includes family conversations via implicit membership" do
      family = family_fixture()
      user = user_fixture(%{family_id: family.id})
      _other = user_fixture(%{family_id: family.id})
      conversation_fixture(%{conversation_type: :family, family_id: family.id})

      conversations = Famichat.Chat.list_conversations(user.id)

      assert Enum.any?(conversations, &(&1.conversation_type == :family))
    end

    test "list_members includes explicit participants for direct conversations" do
      conv = conversation_fixture(%{conversation_type: :direct})
      members = ConversationService.list_members(conv)

      assert Enum.count(members) == 2
      assert Enum.all?(members, &match?(%Famichat.Accounts.User{}, &1))
    end

    test "list_members includes implicit family members for family conversations" do
      family = family_fixture()
      member = user_fixture(%{family_id: family.id})
      _other = user_fixture(%{family_id: family.id})

      conv =
        conversation_fixture(%{
          conversation_type: :family,
          family_id: family.id
        })

      member_ids =
        conv
        |> ConversationService.list_members()
        |> Enum.map(& &1.id)

      assert member.id in member_ids
    end
  end

  describe "create_group_conversation/4" do
    @tag req: "CNV-02"
    test "makes the creator an admin of the new group" do
      family = family_fixture()
      creator = user_fixture(%{family_id: family.id})

      {:ok, group} =
        ConversationService.create_group_conversation(
          creator.id,
          family.id,
          "Test Group"
        )

      assert %GroupConversationPrivileges{role: :admin} =
               Repo.get_by(GroupConversationPrivileges,
                 conversation_id: group.id,
                 user_id: creator.id
               )
    end
  end
end
