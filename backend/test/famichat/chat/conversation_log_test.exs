defmodule Famichat.Chat.ConversationLogTest do
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Chat.{
    Conversation,
    ConversationLog,
    Message,
    MessageService,
    MlsValidator
  }

  alias Famichat.ChatFixtures
  alias Famichat.MlsTestClient

  setup do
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

    alice_device = device_fixture(alice)
    bob_device = device_fixture(bob)

    %{
      family: family,
      conversation: conversation,
      alice: %{user_id: alice.id, device_id: alice_device},
      bob: %{user_id: bob.id, device_id: bob_device},
      alice_user: alice,
      bob_user: bob
    }
  end

  describe "a conversation accepts one commit for each epoch" do
    test "the first commit is for epoch 0 and moves the conversation to epoch 1",
         %{conversation: conversation, alice: alice} do
      assert {:ok, %Message{} = row, :appended} =
               append_commit(conversation.id, alice)

      assert row.kind == :commit
      assert row.epoch == 0
      assert row.sender_device_id == alice.device_id
      assert row.content == nil
      assert security_epoch(conversation) == 1
    end

    test "a second commit for the same epoch is stale",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      # Both members commit at epoch 1. The server takes the first one.
      from_alice = commit_entry(conversation.id, alice.device_id)
      from_bob = commit_entry(conversation.id, bob.device_id)

      assert {:ok, _row, :appended} =
               ConversationLog.append(conversation.id, alice, from_alice)

      assert {:error, :stale, state} =
               ConversationLog.append(conversation.id, bob, from_bob)

      assert state.security_epoch == 2
      assert security_epoch(conversation) == 2
      assert [%Message{epoch: 0}, %Message{epoch: 1}] = log(conversation)
    end

    test "a commit for a later epoch is stale too",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      # Alice's client moves to epoch 2 without the server.
      client = client(alice.device_id)
      _commit = MlsTestClient.update!(client, conversation.id)
      2 = MlsTestClient.merge!(client, conversation.id)

      assert {:error, :stale, %{security_epoch: 1}} =
               append_commit(conversation.id, alice)

      assert length(log(conversation)) == 1
    end

    test "each accepted commit moves the conversation one epoch on",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      for epoch <- 1..4 do
        sender = if rem(epoch, 2) == 0, do: alice, else: bob

        assert {:ok, %Message{epoch: ^epoch}, :appended} =
                 append_commit(conversation.id, sender)

        assert security_epoch(conversation) == epoch + 1
      end
    end
  end

  describe "the server checks each commit with OpenMLS" do
    test "the first commit must bring the GroupInfo of epoch 0",
         %{conversation: conversation, alice: alice} do
      assert {:error, {:invalid, :group_info, :missing}} =
               append_commit(conversation.id, alice, [], group_info: nil)

      assert security_epoch(conversation) == nil
    end

    test "the GroupInfo must be of this conversation, with the sender as its one member",
         %{conversation: conversation, alice: alice, bob: bob} do
      other = Ecto.UUID.generate()
      wrong_group = MlsTestClient.create_group!(client(alice.device_id), other)

      assert {:error, {:invalid, :group_info, :wrong_group}} =
               append_commit(conversation.id, alice, [],
                 group_info: wrong_group
               )

      bobs_group =
        MlsTestClient.create_group!(client(bob.device_id), conversation.id)

      assert {:error, {:invalid, :group_info, :members}} =
               append_commit(conversation.id, alice, [], group_info: bobs_group)

      assert {:error, {:invalid, :group_info, :malformed}} =
               append_commit(conversation.id, alice, [], group_info: "not mls")

      assert log(conversation) == []
    end

    test "a first commit that loses the race is stale, and its GroupInfo is not read",
         %{conversation: conversation, alice: alice, bob: bob} do
      # Alice and Bob each make a group and send its first commit.
      from_alice = commit_entry(conversation.id, alice.device_id)
      from_bob = commit_entry(conversation.id, bob.device_id)

      assert {:ok, _row, :appended} =
               ConversationLog.append(conversation.id, alice, from_alice)

      assert {:error, :stale, %{security_epoch: 1}} =
               ConversationLog.append(conversation.id, bob, from_bob)

      {:ok, summary} =
        MlsValidator.group_summary(
          Repo.get!(Conversation, conversation.id).mls_public_group
        )

      assert summary.members == [
               MlsTestClient.signature_key!(client(alice.device_id))
             ]
    end

    test "a commit that the GroupInfo does not lead to is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      # Alice sends her GroupInfo with a commit of Bob's own group: the commit
      # is not a step of Alice's group, and Alice did not sign it.
      alice_info =
        MlsTestClient.create_group!(client(alice.device_id), conversation.id)

      entry =
        conversation.id
        |> commit_entry(bob.device_id)
        |> Map.put(:group_info, alice_info)

      assert {:error, {:invalid, :ciphertext, :invalid}} =
               ConversationLog.append(conversation.id, alice, entry)

      assert log(conversation) == []
    end

    test "a commit with a changed byte is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      entry = commit_entry(conversation.id, bob.device_id)
      # A byte of the signed content: the last byte of the leaf node's
      # encryption key is about 100 bytes after the start.
      <<head::binary-size(100), byte, tail::binary>> = entry.ciphertext
      changed = %{entry | ciphertext: head <> <<Bitwise.bxor(byte, 1)>> <> tail}

      assert {:error, {:invalid, :ciphertext, _code}} =
               ConversationLog.append(conversation.id, bob, changed)

      assert {:ok, _, :appended} =
               ConversationLog.append(conversation.id, bob, entry)
    end

    test "a commit signed by another member is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      # Alice's valid commit, sent from Bob's device.
      entry = commit_entry(conversation.id, alice.device_id)

      assert {:error, {:invalid, :ciphertext, :wrong_sender}} =
               ConversationLog.append(conversation.id, bob, entry)

      assert security_epoch(conversation) == 1
    end

    test "the stated devices must be the ones that the commit adds and removes",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:error, {:invalid, :welcome_device_ids, :not_in_commit}} =
               append_commit(conversation.id, alice, [add: [bob.device_id]],
                 welcome_device_ids: [alice.device_id]
               )

      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      assert {:error, {:invalid, :removed_device_ids, :not_in_commit}} =
               append_commit(conversation.id, alice, [],
                 removed_device_ids: [bob.device_id]
               )

      assert {:error, {:invalid, :removed_device_ids, :not_in_commit}} =
               append_commit(conversation.id, alice, [remove: [bob.device_id]],
                 removed_device_ids: []
               )
    end

    test "a device that is added must be in the roster",
         %{conversation: conversation, alice: alice, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      carol_device = device_fixture(carol)

      assert {:error, {:invalid, :ciphertext, :added_device_not_in_roster}} =
               append_commit(conversation.id, alice, add: [carol_device])

      assert log(conversation) == []
    end

    test "a revoked device cannot be added",
         %{conversation: conversation, alice: alice, bob: bob} do
      revoke_device(bob.device_id)

      assert {:error, {:invalid, :ciphertext, :added_device_not_in_roster}} =
               append_commit(conversation.id, alice, add: [bob.device_id])
    end

    @tag req: "MEM-09"
    test "the members of the server's group are the members of the clients' group",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      {:ok, summary} =
        MlsValidator.group_summary(
          Repo.get!(Conversation, conversation.id).mls_public_group
        )

      keys =
        Enum.map(
          [alice, bob],
          &MlsTestClient.signature_key!(client(&1.device_id))
        )

      assert Enum.sort(summary.members) == Enum.sort(keys)
      assert summary.epoch == 1

      assert summary.epoch ==
               MlsTestClient.epoch!(client(bob.device_id), conversation.id)
    end
  end

  describe "a message for an old epoch is stale" do
    test "a message for the current epoch is accepted",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, commit, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      assert {:ok, %Message{} = row, :appended} =
               append_application(conversation, bob, 1)

      assert row.kind == :application
      assert row.epoch == 1
      assert row.message_seq == commit.message_seq + 1
    end

    test "a message for an old or a future epoch is stale",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:error, :stale, %{security_epoch: 2}} =
               append_application(conversation, bob, 1)

      assert {:error, :stale, %{security_epoch: 2}} =
               append_application(conversation, bob, 3)
    end

    test "a conversation without a group accepts no message",
         %{conversation: conversation, alice: alice} do
      assert {:error, :stale, %{security_epoch: nil}} =
               append_application(conversation, alice, 0)
    end

    test "the stale answer carries the current epoch and the roster",
         %{
           conversation: conversation,
           alice: alice,
           bob: bob,
           bob_user: bob_user
         } do
      _not_enrolled = device_fixture(bob_user, enrolled: false)
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:error, :stale, state} = append_application(conversation, bob, 0)

      assert state.security_epoch == 1

      assert Enum.sort_by(state.roster, & &1.device_id) ==
               Enum.sort_by(
                 [
                   %{device_id: alice.device_id, user_id: alice.user_id},
                   %{device_id: bob.device_id, user_id: bob.user_id}
                 ],
                 & &1.device_id
               )
    end
  end

  describe "a message is stale while a removed device is still in the group" do
    test "and a commit that removes it reopens the conversation",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      assert {:ok, _, :appended} = append_application(conversation, alice, 1)

      revoke_device(bob.device_id)

      assert {:error, :stale, state} =
               append_application(conversation, alice, 1)

      # The roster no longer has the revoked device: that is the gap to close.
      assert state.security_epoch == 1
      assert Enum.map(state.roster, & &1.device_id) == [alice.device_id]

      assert {:ok, %Message{removed_device_ids: [removed]}, :appended} =
               append_commit(conversation.id, alice, remove: [bob.device_id])

      assert removed == bob.device_id
      assert {:ok, _, :appended} = append_application(conversation, alice, 2)
    end
  end

  describe "a repeated send makes no second row" do
    @tag req: "MSG-02"
    test "a repeated message returns the stored row",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      entry = %{
        kind: :application,
        ciphertext: application_bytes(conversation.id, 1),
        client_message_id: "ef1b65ac-1e8a-5f67-8763-16540e6a6405"
      }

      assert {:ok, first, :appended} =
               ConversationLog.append(conversation.id, alice, entry)

      assert {:ok, again, :repeated} =
               ConversationLog.append(conversation.id, alice, entry)

      assert again.id == first.id
      assert again.message_seq == first.message_seq
      assert length(log(conversation)) == 2
    end

    test "a repeated commit returns the stored row and is not stale",
         %{conversation: conversation, alice: alice} do
      entry = commit_entry(conversation.id, alice.device_id)

      assert {:ok, first, :appended} =
               ConversationLog.append(conversation.id, alice, entry)

      assert {:ok, again, :repeated} =
               ConversationLog.append(conversation.id, alice, entry)

      assert again.id == first.id
      assert security_epoch(conversation) == 1
      assert length(log(conversation)) == 1
    end

    @tag req: ["MSG-02", "DEV-04"]
    # The id stays on the tombstone of an erased entry, so it is unique per
    # conversation, not per sender (migration 20261212100000).
    test "a client message id is used once in a conversation, by one device",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      entry = fn ->
        %{
          kind: :application,
          ciphertext: application_bytes(conversation.id, 1),
          client_message_id: "0e585f0f-95ca-51d7-b526-7f210fbfe1fc"
        }
      end

      assert {:ok, row, :appended} =
               ConversationLog.append(conversation.id, alice, entry.())

      assert {:error, _} =
               ConversationLog.append(conversation.id, bob, entry.())

      assert [_commit, ^row] = log(conversation)
    end

    test "a send without a UUID as client message id is refused",
         %{conversation: conversation, alice: alice} do
      for id <- [nil, "", "not-a-uuid", String.duplicate("x", 65)] do
        assert {:error, {:invalid, :client_message_id, :format}} =
                 ConversationLog.append(conversation.id, alice, %{
                   kind: :commit,
                   ciphertext: commit_bytes(conversation.id, 0),
                   client_message_id: id
                 })
      end
    end
  end

  describe "the server reads the clear MLS header" do
    test "the epoch of a row is the epoch in the header",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:ok, %Message{epoch: 2}, :appended} =
               append_application(conversation, alice, 2)
    end

    test "the group id in the header must be the conversation id",
         %{conversation: conversation, alice: alice} do
      other = Ecto.UUID.generate()

      assert {:error, {:invalid, :ciphertext, :wrong_group}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :commit,
                 ciphertext: commit_bytes(other, 0),
                 client_message_id: "26d77cab-7b35-5bf8-90ce-4cc856adb9ee"
               })
    end

    test "a commit must be a PublicMessage that holds a commit",
         %{conversation: conversation, alice: alice} do
      assert {:error, {:invalid, :ciphertext, :wrong_kind}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :commit,
                 ciphertext: application_bytes(conversation.id, 0),
                 client_message_id: "26d77cab-7b35-5bf8-90ce-4cc856adb9ee"
               })
    end

    test "a message must be a PrivateMessage that holds an application message",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:error, {:invalid, :ciphertext, :wrong_kind}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :application,
                 ciphertext: commit_bytes(conversation.id, 1),
                 client_message_id: "efde2fa8-0f5b-5255-9235-3a08e6dcaec2"
               })
    end

    test "a standalone proposal and an external commit are refused",
         %{conversation: conversation, alice: alice} do
      group_id = vector(Ecto.UUID.dump!(conversation.id))
      proposal = <<1::16, 1::16>> <> group_id <> <<0::64, 1, 0::32, 0, 2, "p">>
      external = <<1::16, 1::16>> <> group_id <> <<0::64, 4, 0, 3, "c">>

      for bytes <- [proposal, external] do
        assert {:error, {:invalid, :ciphertext, :wrong_kind}} =
                 ConversationLog.append(conversation.id, alice, %{
                   kind: :commit,
                   ciphertext: bytes,
                   client_message_id: Ecto.UUID.generate()
                 })
      end
    end

    test "bytes that are not an MLS message are refused",
         %{conversation: conversation, alice: alice} do
      assert {:error, {:invalid, :ciphertext, _reason}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :application,
                 ciphertext: "hello, this is plain text",
                 client_message_id: "efde2fa8-0f5b-5255-9235-3a08e6dcaec2"
               })

      assert log(conversation) == []
    end
  end

  describe "who may send" do
    test "a device of another user is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      sender = %{user_id: alice.user_id, device_id: bob.device_id}

      assert {:error, :device_not_active} =
               append_commit(conversation.id, sender)
    end

    test "a revoked device is refused",
         %{conversation: conversation, alice: alice} do
      revoke_device(alice.device_id)

      assert {:error, :device_not_active} =
               append_commit(conversation.id, alice)
    end

    test "a device that has not uploaded a KeyPackage is refused",
         %{conversation: conversation, alice: alice, alice_user: alice_user} do
      device_id = device_fixture(alice_user, enrolled: false)
      sender = %{alice | device_id: device_id}
      entry = commit_entry(conversation.id, alice.device_id)

      assert {:error, :device_not_enrolled} =
               ConversationLog.append(conversation.id, sender, entry)
    end

    test "a user who is not a member of the conversation is refused",
         %{conversation: conversation, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      sender = %{user_id: carol.id, device_id: device_fixture(carol)}

      assert {:error, :not_found} = append_commit(conversation.id, sender)

      assert {:error, :not_found} =
               ConversationLog.state(conversation.id, carol.id)
    end

    test "an unknown conversation is not found", %{alice: alice} do
      unknown = %Conversation{id: Ecto.UUID.generate()}

      assert {:error, :not_found} = append_commit(unknown.id, alice)
    end
  end

  describe "size limits" do
    test "a message over the limit is refused",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)
      limit = ConversationLog.max_bytes(:application)

      assert {:error, {:too_large, :ciphertext, ^limit}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :application,
                 ciphertext: :binary.copy(<<0>>, limit + 1),
                 client_message_id: "efde2fa8-0f5b-5255-9235-3a08e6dcaec2"
               })
    end
  end

  describe "a commit and its Welcome" do
    test "a commit that adds devices carries a Welcome for them",
         %{conversation: conversation, alice: alice, bob: bob} do
      entry =
        commit_entry(conversation.id, alice.device_id, add: [bob.device_id])

      assert {:ok, row, :appended} =
               ConversationLog.append(conversation.id, alice, entry)

      assert row.welcome == entry.welcome
      assert row.welcome_device_ids == [bob.device_id]
      assert row.removed_device_ids == []
    end

    test "a Welcome without devices, or devices without a Welcome, is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:error, {:invalid, :welcome_device_ids, :missing}} =
               append_commit(conversation.id, alice, [add: [bob.device_id]],
                 welcome_device_ids: []
               )

      assert {:error, {:invalid, :welcome, :missing}} =
               append_commit(conversation.id, alice, [add: [bob.device_id]],
                 welcome: nil
               )
    end

    test "a Welcome must be an MLS Welcome",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:error, {:invalid, :welcome, :wrong_kind}} =
               append_commit(conversation.id, alice, [add: [bob.device_id]],
                 welcome: commit_bytes(conversation.id, 0)
               )
    end

    test "a message cannot carry a Welcome or a GroupInfo",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      message = %{
        kind: :application,
        ciphertext: application_bytes(conversation.id, 1),
        client_message_id: "efde2fa8-0f5b-5255-9235-3a08e6dcaec2"
      }

      assert {:error, {:invalid, :welcome, :only_for_commit}} =
               ConversationLog.append(
                 conversation.id,
                 alice,
                 Map.merge(message, %{
                   welcome: welcome_bytes(),
                   welcome_device_ids: [bob.device_id]
                 })
               )

      assert {:error, {:invalid, :welcome, :only_for_commit}} =
               ConversationLog.append(
                 conversation.id,
                 alice,
                 Map.put(message, :group_info, "group info")
               )
    end

    @tag req: "DEV-03"
    test "a device reads its Welcomes from a position in the log",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, first, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      {:ok, _, :appended} =
        append_commit(conversation.id, alice, remove: [bob.device_id])

      {:ok, second, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      assert {:ok, [one, two]} = ConversationLog.welcomes(conversation.id, bob)

      assert {one.welcome, one.message_seq} ==
               {first.welcome, first.message_seq}

      assert {two.welcome, two.message_seq} ==
               {second.welcome, second.message_seq}

      assert {:ok, [only]} =
               ConversationLog.welcomes(conversation.id, bob,
                 after: first.message_seq
               )

      assert only.id == second.id

      # A Welcome is only for the devices it names.
      assert {:ok, []} = ConversationLog.welcomes(conversation.id, alice)
    end
  end

  describe "the server orders real OpenMLS messages" do
    test "members read each other's messages, and the server holds no plain text",
         %{conversation: conversation, alice: alice, bob: bob} do
      marker = "famichat-plain-text-marker-" <> Ecto.UUID.generate()

      {:ok, _, :appended} =
        append_commit(conversation.id, alice, add: [bob.device_id])

      ciphertext = message_bytes(conversation.id, alice.device_id, marker)

      {:ok, _, :appended} =
        ConversationLog.append(conversation.id, alice, %{
          kind: :application,
          ciphertext: ciphertext,
          client_message_id: Ecto.UUID.generate()
        })

      assert {:application, ^marker} =
               MlsTestClient.process!(
                 client(bob.device_id),
                 conversation.id,
                 ciphertext
               )

      %Postgrex.Result{rows: rows} =
        Repo.query!(
          "SELECT row_to_json(m)::text FROM messages m WHERE conversation_id = $1",
          [Ecto.UUID.dump!(conversation.id)]
        )

      assert length(rows) == 2

      for [row] <- rows do
        refute row =~ marker
        refute row =~ Base.encode16(marker, case: :lower)
        refute row =~ Base.encode64(marker)
      end
    end
  end

  describe "the server takes no text" do
    @plain """
    INSERT INTO messages (id, conversation_id, sender_id, kind, content,
      inserted_at, updated_at)
    VALUES ($1, $2, $3, 'plain', 'hello', now(), now())
    """

    defp insert_plain(conversation, user_id) do
      Repo.query(@plain, [
        Ecto.UUID.bingenerate(),
        Ecto.UUID.dump!(conversation.id),
        Ecto.UUID.dump!(user_id)
      ])
    end

    @tag req: "SEC-07"
    test "the database refuses a plain row, with or without a group",
         %{conversation: conversation, alice: alice} do
      assert {:error, %Postgrex.Error{postgres: no_group}} =
               insert_plain(conversation, alice.user_id)

      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:error, %Postgrex.Error{postgres: in_group}} =
               insert_plain(conversation, alice.user_id)

      assert no_group.code == :check_violation
      assert no_group.constraint == "messages_no_plain_text"

      # In a group, rule 4 of `messages_accept_log_entry` (a trigger, which
      # runs before the check) refuses it first.
      assert in_group.pg_code == "MLS01"
      assert in_group.detail == "plain_text_in_mls_conversation"
    end

    @tag req: "SEC-07"
    test "the log append takes no plain kind and no text field",
         %{conversation: conversation, alice: alice} do
      assert {:error, {:invalid, :kind, _}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :plain,
                 content: "hello",
                 client_message_id: Ecto.UUID.generate()
               })

      {:ok, _, :appended} = append_commit(conversation.id, alice)

      # A `content` field next to real bytes is not stored.
      {:ok, row, :appended} =
        ConversationLog.append(conversation.id, alice, %{
          kind: :application,
          ciphertext: application_bytes(conversation.id, 1),
          client_message_id: Ecto.UUID.generate(),
          content: "hello"
        })

      assert Repo.get!(Message, row.id).content == nil
    end

    # A row written before the constraint (migration 20261213100000) stays:
    # the constraint is NOT VALID, so it binds new rows only. This test puts
    # such a row in by taking the constraint off inside its own transaction.
    @tag req: "SEC-07"
    test "a plain row from before stays readable and can be erased",
         %{conversation: conversation, alice: alice} do
      Repo.query!("ALTER TABLE messages DROP CONSTRAINT messages_no_plain_text")
      {:ok, _} = insert_plain(conversation, alice.user_id)

      Repo.query!("""
      ALTER TABLE messages
        ADD CONSTRAINT messages_no_plain_text CHECK (kind <> 'plain') NOT VALID
      """)

      assert [%Message{kind: :plain, content: "hello"} = old] =
               log(conversation)

      assert {:ok, %Message{kind: :tombstone}} =
               MessageService.unsend(
                 alice.user_id,
                 conversation.id,
                 old.message_seq
               )

      assert [%Message{kind: :tombstone, content: nil}] = log(conversation)
    end
  end

  describe "telemetry" do
    test "carries ids, sizes and epochs, and no bytes",
         %{conversation: conversation, alice: alice, bob: bob} do
      handler = "conversation-log-test-#{System.unique_integer()}"
      test = self()

      :telemetry.attach(
        handler,
        [:famichat, :conversation_log, :append, :stop],
        fn _event, _measurements, metadata, conversation_id ->
          if metadata.conversation_id == conversation_id do
            send(test, {:append, metadata})
          end
        end,
        conversation.id
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      entry =
        commit_entry(conversation.id, alice.device_id, add: [bob.device_id])

      %{ciphertext: ciphertext, welcome: welcome} = entry

      {:ok, row, :appended} =
        settle(
          conversation.id,
          alice.device_id,
          entry,
          ConversationLog.append(conversation.id, alice, entry)
        )

      assert_receive {:append, metadata}

      assert metadata.conversation_id == conversation.id
      assert metadata.sender_device_id == alice.device_id
      assert metadata.kind == :commit
      assert metadata.size == byte_size(ciphertext)
      assert metadata.welcome_size == byte_size(welcome)
      assert metadata.epoch == 0
      assert metadata.message_seq == row.message_seq
      assert metadata.result == :appended

      refute Enum.any?(Map.values(metadata), &(&1 in [ciphertext, welcome]))

      # Bob's commit at epoch 1, after Alice's commit at epoch 1.
      from_bob = commit_entry(conversation.id, bob.device_id)
      {:ok, _, :appended} = append_commit(conversation.id, alice)

      assert {:error, :stale, _} =
               ConversationLog.append(conversation.id, bob, from_bob)

      assert_receive {:append, %{result: :stale, security_epoch: 2}}
    end
  end

  # -- Helpers ----------------------------------------------------------------

  defp append_application(conversation, sender, epoch) do
    ConversationLog.append(conversation.id, sender, %{
      kind: :application,
      ciphertext: application_bytes(conversation.id, epoch),
      client_message_id: Ecto.UUID.generate()
    })
  end

  defp security_epoch(conversation),
    do: Repo.get!(Conversation, conversation.id).security_epoch

  defp log(conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id,
        order_by: m.message_seq
    )
  end
end
