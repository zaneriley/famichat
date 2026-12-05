defmodule Famichat.Chat.MembershipTest do
  use Famichat.DataCase, async: true

  alias Famichat.Chat.{ConversationService, Membership}
  alias Famichat.ChatFixtures

  setup do
    family = ChatFixtures.family_fixture()
    member = ChatFixtures.user_fixture(%{family_id: family.id})
    second_member = ChatFixtures.user_fixture(%{family_id: family.id})
    bystander = ChatFixtures.user_fixture(%{family_id: family.id})
    outsider = ChatFixtures.user_fixture()

    {:ok, direct} =
      ConversationService.create_direct_conversation(
        member.id,
        second_member.id
      )

    family_conversation =
      ChatFixtures.conversation_fixture(%{
        family_id: family.id,
        conversation_type: :family
      })

    %{
      member: member,
      bystander: bystander,
      outsider: outsider,
      direct: direct,
      family_conversation: family_conversation
    }
  end

  describe "fetch/2" do
    test "gives a member the conversation", %{member: member, direct: direct} do
      assert {:ok, conversation} = Membership.fetch(direct.id, member.id)
      assert conversation.id == direct.id
    end

    @tag req: ["MEM-07", "MSG-01"]
    test "gives everyone else the same not_found, whether or not it exists",
         %{bystander: bystander, outsider: outsider, direct: direct} do
      for user <- [bystander, outsider],
          id <- [direct.id, Ecto.UUID.generate(), "not-a-uuid", nil] do
        assert {:error, :not_found} = Membership.fetch(id, user.id)
      end
    end

    @tag req: "MEM-07"
    test "a family conversation is for its family only",
         %{
           member: member,
           outsider: outsider,
           family_conversation: family_conversation
         } do
      assert {:ok, _} = Membership.fetch(family_conversation.id, member.id)

      assert {:error, :not_found} =
               Membership.fetch(family_conversation.id, outsider.id)
    end
  end

  describe "fetch/2 in a direct conversation" do
    test "gives the conversation to a member", %{member: member, direct: direct} do
      assert {:ok, _} = Membership.fetch(direct.id, member.id)
    end

    @tag req: ["MEM-07", "MSG-01"]
    test "refuses a person in the family who is not a member",
         %{bystander: bystander, direct: direct} do
      assert {:error, :not_found} = Membership.fetch(direct.id, bystander.id)
    end
  end

  test "members/1 and for_user/1 read the same rows",
       %{
         member: member,
         direct: direct,
         family_conversation: family_conversation
       } do
    member_ids =
      direct |> Membership.members() |> Repo.all() |> Enum.map(& &1.id)

    assert member.id in member_ids

    conversation_ids =
      member.id |> Membership.for_user() |> Repo.all() |> Enum.map(& &1.id)

    assert Enum.sort(conversation_ids) ==
             Enum.sort([direct.id, family_conversation.id])
  end
end
