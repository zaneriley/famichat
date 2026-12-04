defmodule Famichat.Chat.ConversationMemberTest do
  @moduledoc """
  The rules the database keeps for `conversation_members` (migrations
  20261204110000 and 20261205100000). Each test breaks one rule and expects the database to
  refuse, or shows the rule the database applies by itself. The property at
  the end runs random member changes and checks every rule after each one,
  with its own queries, so it does not trust the triggers it is checking.
  """
  use Famichat.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  # lexicon:allow HouseholdMembership the schema's name today
  alias Famichat.Accounts.HouseholdMembership, as: FamilyMember
  alias Famichat.Chat.{Conversation, ConversationMember, ConversationService}
  alias Famichat.Chat.MessageService
  alias Famichat.ChatFixtures

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group_conversation(ann.id, family.id, "G")

    %{family: family, ann: ann, ben: ben, cat: cat, group: group}
  end

  defp add(conversation, user, role \\ :member) do
    %ConversationMember{}
    |> ConversationMember.changeset(%{
      conversation_id: conversation.id,
      user_id: user.id,
      role: role
    })
    |> Repo.insert()
  end

  defp member(conversation, user) do
    Repo.get_by(ConversationMember,
      conversation_id: conversation.id,
      user_id: user.id
    )
  end

  defp set_role(conversation, user, role) do
    Repo.update_all(
      from(m in ConversationMember,
        where: m.conversation_id == ^conversation.id and m.user_id == ^user.id
      ),
      set: [role: role]
    )
  end

  defp leave_family(family, user) do
    Repo.delete_all(
      from(m in FamilyMember,
        where: m.family_id == ^family.id and m.user_id == ^user.id
      )
    )
  end

  defp error_constraint(changeset, field) do
    {_message, opts} = Keyword.fetch!(changeset.errors, field)
    Keyword.fetch!(opts, :constraint_name)
  end

  @tag req: "MEM-06"
  test "joined_seq is the seq of the next log entry when the person joined",
       %{ann: ann, ben: ben, group: group} do
    for text <- ["one", "two"] do
      {:ok, _} =
        MessageService.send_message(%{
          conversation_id: group.id,
          sender_id: ann.id,
          content: text
        })
    end

    # 1: Ann joined (MEM-05 row). 2, 3: the messages. Ben's join row is 4.
    assert {:ok, _} = add(group, ben)
    assert member(group, ben).joined_seq == 4
    assert member(group, ann).joined_seq == 1
  end

  test "only the role can change after a member joins", %{
    ann: ann,
    group: group
  } do
    assert_raise Postgrex.Error,
                 ~r/only a conversation member's role can change/,
                 fn ->
                   Repo.update_all(
                     from(m in ConversationMember,
                       where: m.conversation_id == ^group.id
                     ),
                     set: [joined_seq: 99]
                   )
                 end

    assert member(group, ann).joined_seq == 1
  end

  @tag req: "MEM-04"
  test "only a group has admins", %{family: family, ann: ann, ben: ben} do
    direct =
      ChatFixtures.conversation_fixture(%{
        family: family,
        conversation_type: :direct,
        user1: ann,
        user2: ben
      })

    Repo.delete_all(
      from(m in ConversationMember, where: m.conversation_id == ^direct.id)
    )

    assert {:error, changeset} = add(direct, ann, :admin)

    assert error_constraint(changeset, :role) ==
             "conversation_members_admin_only_in_group"
  end

  @tag req: "MEM-08"
  test "a member must be in the conversation's family", %{group: group} do
    stranger = ChatFixtures.user_fixture()

    assert {:error, changeset} = add(group, stranger)

    assert error_constraint(changeset, :user_id) ==
             "conversation_members_family_member_fkey"
  end

  test "a direct conversation has at most 2 members",
       %{family: family, ann: ann, ben: ben, cat: cat} do
    direct =
      ChatFixtures.conversation_fixture(%{
        family: family,
        conversation_type: :direct,
        user1: ann,
        user2: ben
      })

    assert {:error, changeset} = add(direct, cat)

    assert error_constraint(changeset, :conversation_id) ==
             "conversation_members_shape"
  end

  @tag req: "MEM-04"
  test "a group with members keeps an admin: the last admin cannot step down",
       %{ann: ann, group: group} do
    assert_raise Postgrex.Error, ~r/a group with members has an admin/, fn ->
      set_role(group, ann, :member)
    end
  end

  @tag req: "MEM-04"
  test "when the last admin leaves, the member who joined first becomes admin",
       %{ann: ann, ben: ben, cat: cat, group: group} do
    {:ok, _} = add(group, ben)
    {:ok, _} = add(group, cat)

    Repo.delete!(member(group, ann))

    assert member(group, ben).role == :admin
    assert member(group, cat).role == :member
  end

  @tag req: "MEM-08"
  test "leaving the family removes the person from its conversations",
       %{family: family, ann: ann, ben: ben, group: group} do
    {:ok, _} = add(group, ben)

    leave_family(family, ann)

    assert member(group, ann) == nil
    assert member(group, ben).role == :admin
  end

  test "a conversation with members cannot change type or family", %{
    group: group
  } do
    assert_raise Postgrex.Error,
                 ~r/conversation_members_conversation_fkey/,
                 fn ->
                   Repo.update_all(
                     from(c in Conversation, where: c.id == ^group.id),
                     set: [conversation_type: :direct]
                   )
                 end
  end

  defp family_conversation(family) do
    Repo.get_by!(Conversation, family_id: family.id, conversation_type: :family)
  end

  @tag req: "CNV-03"
  test "a new family has one family conversation, with its members",
       %{family: family, ann: ann, ben: ben, cat: cat} do
    family_conversation = family_conversation(family)

    assert Enum.sort(Enum.map(rows(family_conversation), &elem(&1, 0))) ==
             Enum.sort([ann.id, ben.id, cat.id])

    assert Enum.all?(rows(family_conversation), &(elem(&1, 1) == :member))
  end

  @tag req: "CNV-03"
  test "leaving the family leaves the family conversation",
       %{family: family, ann: ann} do
    leave_family(family, ann)
    assert member(family_conversation(family), ann) == nil
  end

  @tag req: "CNV-03"
  test "a family has at most one family conversation", %{family: family} do
    assert_raise Ecto.ConstraintError, ~r/one_family_conversation/, fn ->
      %Conversation{}
      |> Conversation.create_changeset(%{
        family_id: family.id,
        conversation_type: :family
      })
      |> Repo.insert()
    end
  end

  @tag req: "CNV-03"
  test "a family member stays in the family conversation",
       %{family: family, ann: ann} do
    assert_raise Ecto.ConstraintError,
                 ~r/family_conversation_matches_family/,
                 fn ->
                   Repo.delete!(member(family_conversation(family), ann))
                 end
  end

  @tag req: "CNV-03"
  test "the family conversation stays while the family does",
       %{family: family} do
    assert_raise Ecto.ConstraintError,
                 ~r/family_conversation_matches_family/,
                 fn -> Repo.delete!(family_conversation(family)) end
  end

  @tag req: "CNV-03"
  test "a family with no members keeps its family conversation" do
    family = ChatFixtures.family_fixture()

    assert_raise Ecto.ConstraintError,
                 ~r/family_conversation_matches_family/,
                 fn -> Repo.delete!(family_conversation(family)) end
  end

  test "deleting the family deletes its conversations",
       %{family: family, group: group} do
    Repo.delete!(family)
    assert Repo.get(Conversation, group.id) == nil
  end

  # --- random member changes ----------------------------------------------

  @people 0..3

  defp operation do
    one_of([
      tuple({constant(:add), member_of(@people), member_of([:group, :direct])}),
      tuple(
        {constant(:remove), member_of(@people), member_of([:group, :direct])}
      ),
      tuple(
        {constant(:role), member_of(@people), member_of([:admin, :member])}
      ),
      tuple({constant(:leave_family), member_of(@people)}),
      tuple({constant(:join_family), member_of(@people)})
    ])
  end

  # Each change runs in a savepoint; a refused change leaves no trace.
  defp apply_op(world, {:add, p, c}),
    do: try_op(fn -> add(world[c], person(world, p)) end)

  defp apply_op(world, {:remove, p, c}) do
    try_op(fn ->
      Repo.delete_all(
        from(m in ConversationMember,
          where:
            m.conversation_id == ^world[c].id and
              m.user_id == ^person(world, p).id
        )
      )
    end)
  end

  defp apply_op(world, {:role, p, role}),
    do: try_op(fn -> set_role(world.group, person(world, p), role) end)

  defp apply_op(world, {:leave_family, p}),
    do: try_op(fn -> leave_family(world.family, person(world, p)) end)

  defp apply_op(world, {:join_family, p}) do
    try_op(fn ->
      %FamilyMember{}
      |> FamilyMember.changeset(%{
        family_id: world.family.id,
        user_id: person(world, p).id,
        role: :member
      })
      |> Repo.insert()
    end)
  end

  defp try_op(fun) do
    Repo.transaction(fn ->
      case fun.() do
        {:error, _} -> Repo.rollback(:refused)
        other -> other
      end
    end)
  rescue
    e in [Postgrex.Error, Ecto.ConstraintError] -> {:error, e}
  end

  defp person(world, p), do: elem(world.people, p)

  defp rows(conversation) do
    Repo.all(
      from(m in ConversationMember,
        where: m.conversation_id == ^conversation.id,
        select: {m.user_id, m.role, m.joined_seq}
      )
    )
  end

  defp family_ids(family) do
    Repo.all(
      from(m in FamilyMember,
        where: m.family_id == ^family.id,
        select: m.user_id
      )
    )
  end

  defp check_rules!(world, before) do
    group = rows(world.group)
    direct = rows(world.direct)
    check_family!(world.family, group ++ direct)
    check_family_conversation!(world.family)
    check_shape!(group, direct)
    check_joined_seq!(before, seqs(group, direct))
  end

  defp check_family!(family, members) do
    family = MapSet.new(family_ids(family))

    for {user_id, _role, _seq} <- members do
      assert user_id in family, "MEM-08: a member who is not in the family"
    end
  end

  defp check_family_conversation!(family) do
    members = family |> family_conversation() |> rows()

    assert Enum.sort(Enum.map(members, &elem(&1, 0))) ==
             Enum.sort(family_ids(family)),
           "CNV-03: family conversation members are not the family"
  end

  defp check_shape!(group, direct) do
    assert group == [] or
             Enum.any?(group, fn {_, role, _} -> role == :admin end),
           "a group with members has no admin"

    assert length(direct) <= 2,
           "a direct conversation with #{length(direct)} members"

    assert Enum.all?(direct, fn {_, role, _} -> role == :member end),
           "an admin outside a group"
  end

  defp check_joined_seq!(before, now) do
    for {key, seq} <- before, {^key, seq_now} <- now do
      assert seq == seq_now, "joined_seq changed for a member who stayed"
    end
  end

  defp seqs(group, direct) do
    for({u, _, s} <- group, do: {{:group, u}, s}) ++
      for({u, _, s} <- direct, do: {{:direct, u}, s})
  end

  @tag req: ["MEM-04", "MEM-08", "CNV-03"]
  property "member rules hold after any order of changes" do
    check all(ops <- list_of(operation(), max_length: 30), max_runs: 50) do
      family = ChatFixtures.family_fixture()

      people =
        for _ <- @people, do: ChatFixtures.user_fixture(%{family_id: family.id})

      [a, b | _] = people

      {:ok, group} =
        ConversationService.create_group_conversation(a.id, family.id, "G")

      direct =
        ChatFixtures.conversation_fixture(%{
          family: family,
          conversation_type: :direct,
          user1: a,
          user2: b
        })

      world = %{
        family: family,
        people: List.to_tuple(people),
        group: group,
        direct: direct
      }

      Enum.reduce(ops, seqs(rows(group), rows(direct)), fn op, before ->
        apply_op(world, op)
        check_rules!(world, before)
        seqs(rows(group), rows(direct))
      end)
    end
  end
end
