defmodule Famichat.Chat.UnsendTest do
  @moduledoc """
  Unsend a message for everyone (MSG-09) and the database rules of erase
  (ADR 014): a log entry changes only to a tombstone, a tombstone never
  changes, and in an open conversation only the sender erases, and only a
  message. `GroupMembershipTest` runs unsends in its property.
  """
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Chat.{
    ConversationLog,
    ConversationService,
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

    %{ann: ann, ben: ben, cat: cat, group: group}
  end

  # An encrypted message; the first one in the group also makes its first
  # commit.
  defp send_message(group, sender), do: send_encrypted!(group.id, sender)

  defp entry(message), do: Repo.get!(Message, message.id)

  # Runs one statement as `actor` in a savepoint and rolls it back.
  defp in_rollback(actor, sql, params) do
    {:error, result} =
      Repo.transaction(fn ->
        if actor,
          do:
            Repo.query!("SELECT set_config('famichat.actor', $1, true)", [
              actor
            ])

        Repo.rollback(Repo.query(sql, params))
      end)

    result
  end

  defp refused?({:error, %Postgrex.Error{postgres: %{constraint: c}}}),
    do:
      c in [
        "messages_only_erase",
        "messages_kind_shape",
        "messages_no_plain_text"
      ]

  defp refused?(_result), do: false

  @tag req: "MSG-09"
  test "the sender unsends: the entry keeps its id, seq, time and client id only",
       %{ann: ann, ben: ben, group: group} do
    message = send_message(group, ben)
    later = send_message(group, ann)

    assert {:ok, %Message{kind: :tombstone, message_seq: seq}} =
             MessageService.unsend(ben.id, group.id, message.message_seq)

    assert seq == message.message_seq

    erased = entry(message)
    assert erased.kind == :tombstone
    assert erased.message_seq == message.message_seq
    assert erased.inserted_at == message.inserted_at
    assert erased.updated_at == erased.inserted_at

    assert {erased.ciphertext, erased.sender_id} == {nil, nil}
    assert erased.client_message_id == message.client_message_id

    assert entry(later).kind == :application
  end

  @tag req: "MSG-09"
  test "a repeat is a no-op for any member", %{ann: ann, ben: ben, group: group} do
    message = send_message(group, ben)

    {:ok, %{message_seq: seq}} =
      MessageService.unsend(ben.id, group.id, message.message_seq)

    assert {:ok, %{message_seq: ^seq}} =
             MessageService.unsend(ben.id, group.id, message.message_seq)

    assert {:ok, %{message_seq: ^seq}} =
             MessageService.unsend(ann.id, group.id, message.message_seq)

    assert entry(message).kind == :tombstone
  end

  @tag req: "MSG-09"
  test "only the sender, only a message, only a member",
       %{ann: ann, ben: ben, cat: cat, group: group} do
    message = send_message(group, ben)

    assert {:error, :not_sender} =
             MessageService.unsend(ann.id, group.id, message.message_seq)

    assert {:error, :not_found} =
             MessageService.unsend(cat.id, group.id, message.message_seq)

    assert {:error, :not_found} =
             MessageService.unsend(ben.id, group.id, "nope")

    assert {:error, :not_found} =
             MessageService.unsend(ben.id, group.id, 9_999)

    added =
      Repo.one!(
        from m in Message,
          where: m.conversation_id == ^group.id and m.message_seq == 1
      )

    assert {:error, :not_a_message} =
             MessageService.unsend(ann.id, group.id, added.message_seq)

    assert entry(message).kind == :application
    assert entry(added).kind == :system
  end

  @tag req: "MSG-09"
  test "an MLS message is unsent the same way" do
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

    sender = %{user_id: alice.id, device_id: device_fixture(alice)}
    {:ok, commit, :appended} = append_commit(conversation.id, sender)

    {:ok, message, :appended} =
      ConversationLog.append(conversation.id, sender, %{
        kind: :application,
        ciphertext: application_bytes(conversation.id, 1),
        client_message_id: Ecto.UUID.generate()
      })

    assert {:error, :not_a_message} =
             MessageService.unsend(
               alice.id,
               conversation.id,
               commit.message_seq
             )

    assert {:error, :not_sender} =
             MessageService.unsend(bob.id, conversation.id, message.message_seq)

    assert {:ok, _} =
             MessageService.unsend(
               alice.id,
               conversation.id,
               message.message_seq
             )

    erased = entry(message)
    assert erased.kind == :tombstone

    assert {erased.ciphertext, erased.epoch, erased.sender_device_id} ==
             {nil, nil, nil}

    # The device retries the same post: the tombstone comes back.
    assert {:ok, %Message{kind: :tombstone, id: id}, :repeated} =
             ConversationLog.append(conversation.id, sender, %{
               kind: :application,
               ciphertext: application_bytes(conversation.id, 1),
               client_message_id: message.client_message_id
             })

    assert id == message.id
  end

  @tag req: ["MSG-09", "MSG-02"]
  test "a retry of an unsent message is a repeat, not a new message",
       %{ben: ben, group: group} do
    client_message_id = Ecto.UUID.generate()

    send = fn ->
      send_encrypted(group.id, ben, client_message_id: client_message_id)
    end

    {:ok, message} = send.()
    {:ok, _} = MessageService.unsend(ben.id, group.id, message.message_seq)

    assert {:ok, repeat} = send.()
    assert repeat.id == message.id
    assert repeat.kind == :tombstone

    assert Repo.aggregate(
             from(m in Message,
               where: m.conversation_id == ^group.id and m.kind == :application
             ),
             :count
           ) == 0
  end

  describe "the database" do
    @tag req: "MSG-09"
    test "refuses an erase by anyone but the sender, and of anything but a message",
         %{ann: ann, ben: ben, group: group} do
      message = send_message(group, ben)
      id = Ecto.UUID.dump!(group.id)
      erase = "SELECT messages_erase($1, $2, $2)"

      for actor <- [ann.id, nil] do
        assert refused?(in_rollback(actor, erase, [id, message.message_seq])),
               "erased as #{inspect(actor)}"
      end

      # Seq 1 is ann's `added` row: a system row, even for its sender.
      assert refused?(in_rollback(ann.id, erase, [id, 1]))
      assert {:ok, _} = in_rollback(ben.id, erase, [id, message.message_seq])
    end

    @tag req: "MSG-09"
    test "a log entry changes only to a tombstone, and a tombstone never changes",
         %{ben: ben, group: group} do
      message = send_message(group, ben)
      id = Ecto.UUID.dump!(message.id)

      for set <- [
            "ciphertext = 'edited'",
            "inserted_at = now()",
            "message_seq = 99",
            "kind = 'tombstone'"
          ] do
        assert refused?(
                 in_rollback(
                   ben.id,
                   "UPDATE messages SET #{set} WHERE id = $1",
                   [id]
                 )
               ),
               set
      end

      {:ok, _} = MessageService.unsend(ben.id, group.id, message.message_seq)

      assert refused?(
               in_rollback(
                 ben.id,
                 "UPDATE messages SET kind = 'plain', content = 'back' WHERE id = $1",
                 [id]
               )
             )
    end

    @tag req: "CNV-11"
    test "a close erases every entry before the closed row, sent by anyone",
         %{ann: ann, ben: ben, group: group} do
      sent = for _ <- 1..3, do: send_message(group, ben)
      {:ok, _} = ConversationService.close_group(ann.id, group.id)

      assert Enum.map(sent, &entry(&1).kind) == [
               :tombstone,
               :tombstone,
               :tombstone
             ]

      kinds =
        Repo.all(
          from m in Message,
            where: m.conversation_id == ^group.id,
            order_by: m.message_seq,
            select: {m.message_seq, m.kind}
        )

      # Two `added` rows, the first commit, the three messages, then the
      # `closed` row.
      assert kinds == [
               {1, :tombstone},
               {2, :tombstone},
               {3, :tombstone},
               {4, :tombstone},
               {5, :tombstone},
               {6, :tombstone},
               {7, :system}
             ]
    end
  end
end
