defmodule Famichat.Chat.MembershipEventsTest do
  @moduledoc """
  MEM-05: each change to a group's members is one row of the log, written by
  the database. The property in `GroupMembershipTest` checks the order and
  the count over random changes; these examples check each path one time.
  """
  use Famichat.DataCase, async: true

  import Ecto.Query

  alias Famichat.Chat.{
    ConversationMember,
    ConversationService,
    Membership,
    Message,
    MessageService
  }

  alias Famichat.ChatFixtures

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    %{family: family, ann: ann, ben: ben, cat: cat, group: group}
  end

  defp events(conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id and m.kind == :system,
        order_by: m.message_seq,
        select: {m.event, m.sender_id, m.subject_id}
    )
  end

  defp log_seqs(conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id,
        order_by: m.message_seq,
        select: m.message_seq
    )
  end

  @tag req: "MEM-05"
  test "starting a group writes one added row for each first member",
       %{ann: ann, ben: ben, group: group} do
    assert events(group) == [{:added, ann.id, ann.id}, {:added, ann.id, ben.id}]
    assert log_seqs(group) == [1, 2]
  end

  @tag req: "MEM-05"
  test "add, remove and leave each write one row, in log order",
       %{ann: ann, ben: ben, cat: cat, group: group} do
    {:ok, _} = Membership.add(ann.id, group.id, cat.id)
    :ok = Membership.remove(ann.id, group.id, ben.id)
    :ok = Membership.leave(cat.id, group.id)

    assert Enum.drop(events(group), 2) == [
             {:added, ann.id, cat.id},
             {:removed, ann.id, ben.id},
             {:left, cat.id, cat.id}
           ]

    assert log_seqs(group) == [1, 2, 3, 4, 5]
  end

  @tag req: "MEM-05"
  test "a change of role and a refused change write no row",
       %{ann: ann, ben: ben, cat: cat, group: group} do
    {:error, :not_admin} = Membership.add(ben.id, group.id, cat.id)
    {:ok, _} = Membership.set_role(ann.id, group.id, ben.id, "admin")
    {:error, :already_member} = Membership.add(ann.id, group.id, ben.id)
    {:error, :not_member} = Membership.remove(ann.id, group.id, cat.id)

    assert length(events(group)) == 2
  end

  @tag req: "MEM-05"
  test "the last admin leaving writes one left row; the new admin writes none",
       %{ann: ann, ben: ben, group: group} do
    :ok = Membership.leave(ann.id, group.id)

    assert List.last(events(group)) == {:left, ann.id, ann.id}
    assert length(events(group)) == 3

    assert Repo.get_by!(ConversationMember,
             conversation_id: group.id,
             user_id: ben.id
           ).role == :admin
  end

  @tag req: "MEM-05"
  test "leaving the family writes a left row in each of the person's groups",
       %{family: family, ben: ben, group: group} do
    Repo.delete_all(
      from fm in "family_memberships",
        where:
          fm.family_id == type(^family.id, Ecto.UUID) and
            fm.user_id == type(^ben.id, Ecto.UUID)
    )

    assert List.last(events(group)) == {:left, ben.id, ben.id}
  end

  @tag req: "MEM-05"
  test "deleting a person or a group is not blocked by the rows",
       %{ann: ann, ben: ben, group: group} do
    Repo.delete!(ben)

    assert Enum.all?(events(group), fn {_e, _s, subject} ->
             subject != ben.id
           end)

    Repo.delete!(group)
    assert log_seqs(group) == []
    assert Repo.get(Famichat.Accounts.User, ann.id)
  end

  @tag req: "MEM-05"
  test "other conversation types write no member rows",
       %{family: family, ann: ann, ben: ben} do
    {:ok, direct} =
      ConversationService.create_direct_conversation(ann.id, ben.id)

    family_conversation =
      Repo.get_by!(Famichat.Chat.Conversation,
        family_id: family.id,
        conversation_type: :family
      )

    _newcomer = ChatFixtures.user_fixture(%{family_id: family.id})

    assert events(direct) == []
    assert events(family_conversation) == []
  end

  @tag req: ["MEM-05", "MEM-06"]
  test "members read the rows; a removed person does not read their removal",
       %{ann: ann, ben: ben, group: group} do
    :ok = Membership.remove(ann.id, group.id, ben.id)

    {:ok, messages} = MessageService.get_conversation_messages(group.id, ann.id)

    assert [:added, :added, :removed] ==
             for(%{kind: :system, event: event} <- messages, do: event)

    assert {:error, :not_found} =
             MessageService.get_conversation_messages(group.id, ben.id)
  end

  @tag req: "MEM-05"
  test "the database refuses a system row without its event or subject",
       %{ann: ann, group: group} do
    insert = fn fields ->
      Repo.query(
        """
        -- lexicon:allow message_type a retired column that is still NOT NULL
        INSERT INTO messages (id, conversation_id, sender_id, kind, message_type,
          event, subject_id, inserted_at, updated_at)
        VALUES (gen_random_uuid(), $1, $2, $3, 'text', $4, $5, now(), now())
        """,
        fields
      )
    end

    group_id = Ecto.UUID.dump!(group.id)
    ann_id = Ecto.UUID.dump!(ann.id)

    for fields <- [
          [group_id, ann_id, "system", nil, ann_id],
          [group_id, ann_id, "system", "added", nil],
          [group_id, ann_id, "system", "renamed", ann_id],
          [group_id, ann_id, "plain", "added", ann_id]
        ] do
      Repo.transaction(fn ->
        assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
                 insert.(fields)

        Repo.rollback(:refused)
      end)
    end
  end
end
