defmodule Famichat.Chat.JoinCutoffTest do
  @moduledoc """
  MEM-06: a person reads only the messages from when they joined. The
  property keeps its own model of the seqs and of when each person joined,
  so it does not trust the `joined_seq` the database stores.
  """
  use Famichat.DataCase, async: true
  use ExUnitProperties

  import Ecto.Query

  alias Famichat.Chat.{ConversationMember, ConversationService, MessageService}
  alias Famichat.ChatFixtures

  defp send!(conversation, user, text) do
    {:ok, message} =
      MessageService.send_message(%{
        conversation_id: conversation.id,
        sender_id: user.id,
        content: text
      })

    message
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
      ConversationService.create_group_conversation(ann.id, family.id, "G")

    %{ann: ann, ben: ben, group: group}
  end

  @tag req: "MEM-06"
  test "a person who joins later reads from their join on",
       %{ann: ann, ben: ben, group: group} do
    send!(group, ann, "before")
    {:ok, _} = add(group, ben)
    send!(group, ann, "after")

    assert seqs(group, ann) == [1, 2]
    assert seqs(group, ben) == [2]
  end

  @tag req: "MEM-06"
  test "a person who leaves and comes back reads from the second join on",
       %{ann: ann, ben: ben, group: group} do
    {:ok, _} = add(group, ben)
    send!(group, ann, "one")

    Repo.delete_all(
      from(m in ConversationMember,
        where: m.conversation_id == ^group.id and m.user_id == ^ben.id
      )
    )

    send!(group, ann, "two")
    {:ok, _} = add(group, ben)
    send!(group, ann, "three")

    assert seqs(group, ben) == [3]
  end

  @tag req: "MEM-06"
  test "messages from before the join are not unread",
       %{ann: ann, ben: ben, group: group} do
    for text <- ["one", "two"], do: send!(group, ann, text)
    {:ok, _} = add(group, ben)

    # Ben's read position starts at the message before he joined.
    # lexicon:allow read_cursor the function's name today
    cursor = Famichat.Chat.read_cursors(ben.id, [group.id])[group.id]
    # lexicon:allow last_acked_seq the column's name today
    assert cursor.last_acked_seq == 2
  end

  @tag req: ["MEM-06", "MEM-07"]
  test "a person who is not a member reads nothing", %{
    ann: ann,
    ben: ben,
    group: group
  } do
    send!(group, ann, "hello")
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

  # The model: `sent` is the number of messages so far; `joined` maps each
  # member to the seq of the first message they may read.
  defp step({:send, p}, people, group, model) do
    if Map.has_key?(model.joined, p) do
      send!(group, elem(people, p), "m")
      %{model | sent: model.sent + 1}
    else
      model
    end
  end

  defp step({:join, p}, people, group, model) do
    role = if model.joined == %{}, do: :admin, else: :member

    case add(group, elem(people, p), role) do
      {:ok, _} -> put_in(model.joined[p], model.sent + 1)
      {:error, _} -> model
    end
  end

  defp step({:leave, p}, people, group, model) do
    Repo.delete_all(
      from(m in ConversationMember,
        where:
          m.conversation_id == ^group.id and
            m.user_id == ^elem(people, p).id
      )
    )

    %{model | joined: Map.delete(model.joined, p)}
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
        ConversationService.create_group_conversation(
          elem(people, 0).id,
          family.id,
          "G"
        )

      Enum.reduce(ops, %{sent: 0, joined: %{0 => 1}}, fn op, model ->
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
