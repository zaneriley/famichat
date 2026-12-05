defmodule Famichat.Chat.SelfTest do
  use Famichat.DataCase, async: true

  import Ecto.Query

  alias Famichat.Accounts.FamilyMember
  alias Famichat.Chat.{Conversation, ConversationMember, Self}
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  describe "get_or_create/1" do
    @tag req: "CNV-04"
    test "creates a self conversation with one participant when missing" do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})

      assert {:ok, conversation} = Self.get_or_create(user.id)
      assert conversation.conversation_type == :self
      assert conversation.family_id == family.id
      assert Enum.map(conversation.members, & &1.id) == [user.id]

      participant_ids =
        from(cp in ConversationMember,
          where: cp.conversation_id == ^conversation.id,
          select: cp.user_id
        )
        |> Repo.all()

      assert participant_ids == [user.id]
    end

    @tag req: "CNV-04"
    test "returns existing self conversation without creating duplicates" do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})

      assert {:ok, first} = Self.get_or_create(user.id)
      assert {:ok, second} = Self.get_or_create(user.id)
      assert first.id == second.id

      self_conversation_ids =
        from(c in Conversation,
          join: cp in ConversationMember,
          on: cp.conversation_id == c.id,
          where:
            c.conversation_type == :self and c.family_id == ^family.id and
              cp.user_id == ^user.id,
          select: c.id
        )
        |> Repo.all()
        |> Enum.uniq()

      assert self_conversation_ids == [first.id]
    end

    @tag req: "CNV-04"
    test "the database refuses a second member in a self conversation" do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})
      intruder = ChatFixtures.user_fixture(%{family_id: family.id})

      conversation =
        ChatFixtures.conversation_fixture(%{
          family_id: family.id,
          conversation_type: :self,
          user1: user
        })

      assert {:error, changeset} =
               %ConversationMember{}
               |> ConversationMember.changeset(%{
                 conversation_id: conversation.id,
                 user_id: intruder.id
               })
               |> Repo.insert()

      assert {_,
              [
                constraint: :check,
                constraint_name: "conversation_members_shape"
              ]} =
               changeset.errors[:conversation_id]
    end

    @tag req: "CNV-04"
    test "the database refuses a second self conversation for the same person" do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})

      ChatFixtures.conversation_fixture(%{
        family_id: family.id,
        conversation_type: :self,
        user1: user
      })

      assert_raise Ecto.InvalidChangesetError, ~r/one_self_per_person/, fn ->
        ChatFixtures.conversation_fixture(%{
          family_id: family.id,
          conversation_type: :self,
          user1: user
        })
      end
    end

    test "returns not_in_family when user has no family membership" do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})

      from(m in FamilyMember, where: m.user_id == ^user.id)
      |> Repo.delete_all()

      assert {:error, :not_in_family} = Self.get_or_create(user.id)
    end

    test "a person in two families gets it in their last-used family, once" do
      family_one = ChatFixtures.family_fixture()
      family_two = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family_one.id})

      ChatFixtures.membership_fixture(user, family_two, :member)

      user
      |> Ecto.Changeset.change(last_active_family_id: family_two.id)
      |> Repo.update!()

      assert {:ok, conversation} = Self.get_or_create(user.id)
      assert conversation.family_id == family_two.id

      # A later switch of family keeps the one self conversation.
      user
      |> Ecto.Changeset.change(last_active_family_id: family_one.id)
      |> Repo.update!()

      assert {:ok, again} = Self.get_or_create(user.id)
      assert again.id == conversation.id
    end

    test "returns user_not_found for unknown user id" do
      assert {:error, :user_not_found} =
               Self.get_or_create(Ecto.UUID.generate())
    end
  end
end
