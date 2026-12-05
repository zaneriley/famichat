defmodule Famichat.Chat.JoinCutoffTest do
  @moduledoc """
  MEM-06: a person reads only the messages from when they joined. The
  property keeps its own model of the seqs and of when each person joined,
  so it does not trust the `joined_seq` the database stores.

  Each join and each leave of a group is a log row too (MEM-05), so it takes
  a seq. A person reads the row of their own join.
  """
  use Famichat.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Famichat.Chat.{ConversationMember, ConversationService, MessageService}
  alias Famichat.{ChatFixtures, MlsFixtures}

  # An encrypted message. The first one in a group also makes its first
  # commit, so it takes two seqs.
  defp send!(conversation, user),
    do: MlsFixtures.send_encrypted!(conversation.id, user)

  defp add(conversation, user, role \\ :member) do
    %ConversationMember{}
    |> ConversationMember.changeset(%{
      conversation_id: conversation.id,
      user_id: user.id,
      role: role
    })
    |> Repo.insert()
  end

  defp seqs(conversation, user) do
    case MessageService.get_conversation_messages(conversation.id, user.id,
           limit: 100
         ) do
      {:ok, messages} -> Enum.map(messages, & &1.message_seq)
      {:error, reason} -> reason
    end
  end

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben] =
      for _ <- 1..2, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [])

    %{ann: ann, ben: ben, group: group}
  end

  @tag req: "MEM-06"
  test "a person who joins later reads from their join on",
       %{ann: ann, ben: ben, group: group} do
    # 1: Ann joined (she made the group). 2: the first commit. 3: before.
    # 4: Ben joined. 5: after.
    send!(group, ann)
    {:ok, _} = add(group, ben)
    send!(group, ann)

    assert seqs(group, ann) == [1, 2, 3, 4, 5]
    assert seqs(group, ben) == [4, 5]
  end

  @tag req: "MEM-06"
  test "a person who leaves and comes back reads from the second join on",
       %{ann: ann, ben: ben, group: group} do
    {:ok, _} = add(group, ben)
    send!(group, ann)

    Repo.delete_all(
      from(m in ConversationMember,
        where: m.conversation_id == ^group.id and m.user_id == ^ben.id
      )
    )

    send!(group, ann)
    {:ok, _} = add(group, ben)
    send!(group, ann)

    # 1 Ann joined, 2 Ben joined, 3 the first commit, 4 one, 5 Ben left,
    # 6 two, 7 Ben joined, 8 three.
    assert seqs(group, ben) == [7, 8]
  end

  @tag req: "MEM-06"
  test "messages from before the join are not unread",
       %{ann: ann, ben: ben, group: group} do
    for _ <- 1..2, do: send!(group, ann)
    {:ok, _} = add(group, ben)

    # 1 Ann joined, 2 the first commit, 3 and 4 the messages, 5 Ben joined.
    # Ben's read position starts at the row before his join.
    # lexicon:allow read_cursor the function's name today
    cursor = Famichat.Chat.read_cursors(ben.id, [group.id])[group.id]
    # lexicon:allow last_acked_seq the column's name today
    assert cursor.last_acked_seq == 4
  end

  @tag req: ["MEM-06", "MEM-07"]
  test "a person who is not a member reads nothing", %{
    ann: ann,
    ben: ben,
    group: group
  } do
    send!(group, ann)
    assert seqs(group, ben) == :not_found
  end

  # --- random joins, leaves and sends ------------------------------------

  @people 0..2

  defp operation do
    one_of([
      tuple({constant(:send), member_of(@people)}),
      tuple({constant(:join), member_of(@people)}),
      tuple({constant(:leave), member_of(@people)})
    ])
  end

  # The model: `sent` is the number of log rows so far (messages, the first
  # commit, joins and leaves); `joined` maps each member to the seq of the
  # first row they may read, which is the row of their join. `started` says
  # the group has had its first commit, which the first send makes.
  defp step({:send, p}, people, group, model) do
    if Map.has_key?(model.joined, p) do
      send!(group, elem(people, p))
      rows = if model.started, do: 1, else: 2
      %{model | sent: model.sent + rows, started: true}
    else
      model
    end
  end

  defp step({:join, p}, people, group, model) do
    role = if model.joined == %{}, do: :admin, else: :member

    case add(group, elem(people, p), role) do
      {:ok, _} ->
        %{
          model
          | sent: model.sent + 1,
            joined: Map.put(model.joined, p, model.sent + 1)
        }

      {:error, _} ->
        model
    end
  end

  defp step({:leave, p}, people, group, model) do
    {left, _} =
      Repo.delete_all(
        from(m in ConversationMember,
          where:
            m.conversation_id == ^group.id and
              m.user_id == ^elem(people, p).id
        )
      )

    %{model | sent: model.sent + left, joined: Map.delete(model.joined, p)}
  end

  @tag req: "MEM-06"
  property "each member reads exactly the messages from their join on" do
    check all(ops <- list_of(operation(), max_length: 25), max_runs: 50) do
      family = ChatFixtures.family_fixture()

      people =
        for(
          _ <- @people,
          do: ChatFixtures.user_fixture(%{family_id: family.id})
        )
        |> List.to_tuple()

      {:ok, group} =
        ConversationService.create_group(elem(people, 0).id, family.id, "G", [])

      # Seq 1 is the row of person 0 joining: they made the group.
      Enum.reduce(ops, %{sent: 1, joined: %{0 => 1}, started: false}, fn op,
                                                                         model ->
        model = step(op, people, group, model)

        for p <- @people do
          expected =
            case model.joined do
              %{^p => from} when from <= model.sent ->
                Enum.to_list(from..model.sent)

              %{^p => _} ->
                []

              _ ->
                :not_found
            end

          assert seqs(group, elem(people, p)) == expected
        end

        model
      end)
    end
  end
end
