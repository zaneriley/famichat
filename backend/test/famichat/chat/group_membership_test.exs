defmodule Famichat.Chat.GroupMembershipTest do
  @moduledoc """
  Changes to a group: add, remove, leave and role (MEM-01 to MEM-04),
  rename (CNV-07) and close (CNV-11), sends and unsends (MSG-09). The
  property runs random operations by random actors against a model of the
  rules and compares the
  answer and the members after each. It also compares the group's log with
  the model's list of entries (MEM-05): one system row for each change that
  happened, in order, none for a refusal or a change of role, and nothing
  after the close but a person leaving. A close erases every entry before
  it.
  """
  use Famichat.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Famichat.Chat.{
    ConversationMember,
    ConversationService,
    Membership,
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

  defp roles(group) do
    Repo.all(
      from m in ConversationMember,
        where: m.conversation_id == ^group.id,
        select: {m.user_id, m.role}
    )
    |> Map.new()
  end

  @tag req: "CNV-02"
  test "a new group has its creator as admin and the others as members",
       %{ann: ann, ben: ben, group: group} do
    assert roles(group) == %{ann.id => :admin, ben.id => :member}
    assert group.metadata["name"] == "G"
  end

  @tag req: "CNV-02"
  test "a group cannot start with a person outside the family",
       %{family: family, ann: ann} do
    stranger = ChatFixtures.user_fixture()

    assert {:error, :not_in_family} =
             ConversationService.create_group(ann.id, family.id, "G", [
               stranger.id
             ])
  end

  @tag req: "MEM-01"
  test "an admin adds a family member; a member cannot",
       %{ann: ann, ben: ben, cat: cat, group: group} do
    assert {:error, :not_admin} = Membership.add(ben.id, group.id, cat.id)
    assert {:ok, _} = Membership.add(ann.id, group.id, cat.id)
    assert {:error, :already_member} = Membership.add(ann.id, group.id, cat.id)
    assert roles(group)[cat.id] == :member
  end

  @tag req: "MEM-02"
  test "an admin removes a member; a member cannot",
       %{ann: ann, ben: ben, group: group} do
    assert {:error, :not_admin} = Membership.remove(ben.id, group.id, ann.id)
    assert :ok = Membership.remove(ann.id, group.id, ben.id)
    assert {:error, :not_member} = Membership.remove(ann.id, group.id, ben.id)
  end

  @tag req: "MEM-03"
  test "when the last admin leaves, the first joiner becomes admin",
       %{ann: ann, ben: ben, group: group} do
    assert :ok = Membership.leave(ann.id, group.id)
    assert roles(group) == %{ben.id => :admin}
  end

  @tag req: "MEM-04"
  test "an admin promotes; the last admin cannot step down",
       %{ann: ann, ben: ben, group: group} do
    assert {:error, :last_admin} =
             Membership.set_role(ann.id, group.id, ann.id, "member")

    assert {:ok, %{role: :admin}} =
             Membership.set_role(ann.id, group.id, ben.id, "admin")

    assert {:ok, %{role: :member}} =
             Membership.set_role(ben.id, group.id, ann.id, "member")
  end

  @tag req: "MEM-04"
  test "the last-admin refusal is an answer, also when the rule waits for commit",
       %{ann: ann, group: group} do
    # In production the shape rule is deferred to commit. The test setup
    # makes every rule immediate; put it back as production has it.
    Repo.query!("SET CONSTRAINTS ALL DEFERRED")

    assert {:error, :last_admin} =
             Membership.set_role(ann.id, group.id, ann.id, "member")
  end

  @tag req: ["MEM-01", "MEM-07"]
  test "a person who is not a member gets not_found, whatever the change",
       %{cat: cat, ann: ann, group: group} do
    assert {:error, :not_found} = Membership.add(cat.id, group.id, cat.id)
    assert {:error, :not_found} = Membership.remove(cat.id, group.id, ann.id)
    assert {:error, :not_found} = Membership.leave(cat.id, group.id)

    assert {:error, :not_found} =
             Membership.set_role(cat.id, group.id, cat.id, "admin")
  end

  test "only a group's members change this way", %{ann: ann, ben: ben} do
    {:ok, direct} =
      ConversationService.create_direct_conversation(ann.id, ben.id)

    assert {:error, :not_a_group} = Membership.leave(ann.id, direct.id)
  end

  # --- random changes by random actors -----------------------------------

  @tombstone {:tombstone, nil, nil, nil}

  # People 0..2 are in the family; 3 is not.
  @people 0..3

  defp operation do
    p = member_of(@people)

    one_of([
      tuple({constant(:add), p, p}),
      tuple({constant(:remove), p, p}),
      tuple({constant(:leave), p}),
      tuple({constant(:role), p, p, member_of([:admin, :member])}),
      tuple({constant(:rename), p, member_of(["G", "H"])}),
      tuple({constant(:close), p}),
      tuple({constant(:send), p}),
      tuple({constant(:unsend), p, integer(0..40)})
    ])
  end

  defp run(world, {:add, a, t}),
    do: Membership.add(id(world, a), world.group.id, id(world, t))

  defp run(world, {:remove, a, t}),
    do: Membership.remove(id(world, a), world.group.id, id(world, t))

  defp run(world, {:leave, p}),
    do: Membership.leave(id(world, p), world.group.id)

  defp run(world, {:role, a, t, role}),
    do: Membership.set_role(id(world, a), world.group.id, id(world, t), role)

  defp run(world, {:rename, a, name}),
    do: ConversationService.rename_group(id(world, a), world.group.id, name)

  defp run(world, {:close, a}),
    do: ConversationService.close_group(id(world, a), world.group.id)

  defp run(world, {:unsend, a, k}) do
    seq = rem(k, length(log(world.group))) + 1

    message_id =
      Repo.one!(
        from m in Famichat.Chat.Message,
          where: m.conversation_id == ^world.group.id and m.message_seq == ^seq,
          select: m.id
      )

    MessageService.unsend(id(world, a), world.group.id, message_id)
  end

  # A refused insert ends the statement with an error; a savepoint keeps
  # the test's transaction.
  defp run(world, {:send, p}) do
    Repo.transaction(fn ->
      case MessageService.send_message(%{
             conversation_id: world.group.id,
             sender_id: id(world, p),
             content: "hi"
           }) do
        {:ok, message} -> message
        refused -> Repo.rollback(refused)
      end
    end)
    |> case do
      {:ok, message} -> {:ok, message}
      {:error, refused} -> refused
    end
  end

  defp id(_world, nil), do: nil
  defp id(world, p), do: elem(world.people, p).id

  # The model: members maps a person to {role, join order}.
  defp expect(model, op) do
    actor = elem(op, 1)

    cond do
      elem(op, 0) == :send -> expect_send(model, actor)
      not Map.has_key?(model.members, actor) -> {{:error, :not_found}, model}
      elem(op, 0) == :unsend -> expect_unsend(model, op)
      elem(op, 0) == :leave -> {:ok, drop(model, actor)}
      role(model, actor) != :admin -> {{:error, :not_admin}, model}
      model.closed -> {{:error, :closed}, model}
      true -> expect_as_admin(model, op)
    end
  end

  defp expect_send(model, p) do
    cond do
      not Map.has_key?(model.members, p) -> {{:error, :not_member}, model}
      model.closed -> {{:error, :closed}, model}
      true -> {:ok, model}
    end
  end

  # MSG-09: the sender erases their own message; a tombstone is a no-op;
  # a member does not see entries from before they joined (MEM-06).
  defp expect_unsend(model, {:unsend, a, k}) do
    seq = rem(k, length(model.entries)) + 1

    if seq < model.joined[a],
      do: {{:error, :not_found}, model},
      else: unsend_entry(model, a, seq)
  end

  defp unsend_entry(model, a, seq) do
    case Enum.at(model.entries, seq - 1) do
      {:tombstone, _, _, _} ->
        {:ok, model}

      {:plain, _, ^a, _} ->
        {:ok,
         %{model | entries: List.replace_at(model.entries, seq - 1, @tombstone)}}

      {:plain, _, _, _} ->
        {{:error, :not_sender}, model}

      _ ->
        {{:error, :not_a_message}, model}
    end
  end

  defp expect_as_admin(model, {:rename, _a, name}),
    do: {:ok, %{model | name: name}}

  defp expect_as_admin(model, {:close, _a}), do: {:ok, %{model | closed: true}}

  defp expect_as_admin(model, {:add, _a, t}) do
    cond do
      t == 3 -> {{:error, :not_in_family}, model}
      Map.has_key?(model.members, t) -> {{:error, :already_member}, model}
      true -> {:ok, join(model, t)}
    end
  end

  defp expect_as_admin(model, {:remove, _a, t}) do
    if Map.has_key?(model.members, t),
      do: {:ok, drop(model, t)},
      else: {{:error, :not_member}, model}
  end

  defp expect_as_admin(model, {:role, _a, t, role}) do
    cond do
      not Map.has_key?(model.members, t) ->
        {{:error, :not_member}, model}

      role == :member and admins(model) == [t] ->
        {{:error, :last_admin}, model}

      true ->
        {:ok, put_in(model.members[t], {role, order(model, t)})}
    end
  end

  # A person joins at the seq of their `added` row, the next entry.
  defp join(model, p),
    do: %{
      model
      | members: Map.put(model.members, p, {:member, model.next}),
        joined: Map.put(model.joined, p, length(model.entries) + 1),
        next: model.next + 1
    }

  defp drop(model, p) do
    model = %{model | members: Map.delete(model.members, p)}

    if admins(model) == [] and model.members != %{} do
      {first, _} = Enum.min_by(model.members, fn {_p, {_role, n}} -> n end)
      put_in(model.members[first], {:admin, order(model, first)})
    else
      model
    end
  end

  defp role(model, p), do: model.members |> Map.fetch!(p) |> elem(0)
  defp order(model, p), do: model.members |> Map.fetch!(p) |> elem(1)

  defp admins(model),
    do: for({p, {:admin, _}} <- model.members, do: p)

  # The entry that a change writes to the log, as {kind, event, actor,
  # subject}, for a model whose name was `name` before the change.
  defp entry(op, name) do
    case op do
      {:send, p} -> {:plain, nil, p, nil}
      {:unsend, _a, _k} -> nil
      {:rename, _a, ^name} -> nil
      {:rename, a, _new} -> {:system, :renamed, a, nil}
      {:close, a} -> {:system, :closed, a, nil}
      op -> with {e, a, t} <- event(op), do: {:system, e, a, t}
    end
  end

  defp event({:add, a, t}), do: {:added, a, t}
  defp event({:remove, a, a}), do: {:left, a, a}
  defp event({:remove, a, t}), do: {:removed, a, t}
  defp event({:leave, p}), do: {:left, p, p}
  defp event({:role, _a, _t, _role}), do: nil

  defp record(model, :ok, op, name_before) do
    case entry(op, name_before) do
      nil -> model
      {_, :closed, _, _} = entry -> %{model | entries: erased(model) ++ [entry]}
      entry -> %{model | entries: model.entries ++ [entry]}
    end
  end

  # A close erases every entry before it (CNV-11): each keeps its seq only.
  defp erased(model), do: Enum.map(model.entries, fn _ -> @tombstone end)

  defp record(model, _refused, _op, _name_before), do: model

  defp log(group) do
    Repo.all(
      from m in Famichat.Chat.Message,
        where: m.conversation_id == ^group.id,
        order_by: m.message_seq,
        select: {m.message_seq, m.kind, m.event, m.sender_id, m.subject_id}
    )
  end

  defp answer(:ok), do: :ok
  defp answer({:ok, _}), do: :ok
  defp answer(error), do: error

  @tag req: [
         "MEM-01",
         "MEM-02",
         "MEM-03",
         "MEM-04",
         "MEM-05",
         "CNV-07",
         "CNV-11",
         "MSG-09"
       ]
  property "changes to a group follow the rules, whoever makes them" do
    check all(ops <- list_of(operation(), max_length: 30), max_runs: 50) do
      family = ChatFixtures.family_fixture()

      people =
        (for(_ <- 0..2, do: ChatFixtures.user_fixture(%{family_id: family.id})) ++
           [ChatFixtures.user_fixture()])
        |> List.to_tuple()

      {:ok, group} =
        ConversationService.create_group(
          elem(people, 0).id,
          family.id,
          "G",
          [elem(people, 1).id]
        )

      world = %{people: people, group: group}

      model = %{
        members: %{0 => {:admin, 0}, 1 => {:member, 1}},
        next: 2,
        name: "G",
        closed: false,
        joined: %{0 => 1, 1 => 2},
        entries: [{:system, :added, 0, 0}, {:system, :added, 0, 1}]
      }

      Enum.reduce(ops, model, fn op, before ->
        {expected, model} = expect(before, op)
        assert answer(run(world, op)) == expected, "#{inspect(op)}"
        model = record(model, expected, op, before.name)

        assert roles(group) ==
                 Map.new(model.members, fn {p, {role, _}} ->
                   {id(world, p), role}
                 end)

        # MEM-05: exactly one row for each change, in seq order.
        assert log(group) ==
                 model.entries
                 |> Enum.with_index(1)
                 |> Enum.map(fn {{kind, event, a, t}, seq} ->
                   {seq, kind, event, id(world, a), id(world, t)}
                 end)

        assert Repo.get!(Famichat.Chat.Conversation, group.id).metadata["name"] ==
                 model.name

        model
      end)
    end
  end
end
