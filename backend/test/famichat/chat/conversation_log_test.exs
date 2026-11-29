defmodule Famichat.Chat.ConversationLogTest do
  use Famichat.DataCase, async: true

  import Famichat.MlsFixtures

  alias Famichat.Chat.{
    Conversation,
    ConversationLog,
    ConversationParticipant,
    Message,
    MessageService
  }

  alias Famichat.ChatFixtures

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
               append_commit(conversation, alice, 0)

      assert row.kind == :commit
      assert row.epoch == 0
      assert row.sender_device_id == alice.device_id
      assert row.content == nil
      assert security_epoch(conversation) == 1
    end

    test "a second commit for the same epoch is stale",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:ok, _row, :appended} = append_commit(conversation, alice, 0)
      assert {:error, :stale, state} = append_commit(conversation, bob, 0)

      assert state.security_epoch == 1
      assert security_epoch(conversation) == 1
      assert [%Message{kind: :commit}] = log(conversation)
    end

    test "a commit for a later epoch is stale too",
         %{conversation: conversation, alice: alice} do
      assert {:error, :stale, %{security_epoch: nil}} =
               append_commit(conversation, alice, 1)

      assert log(conversation) == []
    end

    test "each accepted commit moves the conversation one epoch on",
         %{conversation: conversation, alice: alice, bob: bob} do
      for epoch <- 0..3 do
        sender = if rem(epoch, 2) == 0, do: alice, else: bob

        assert {:ok, _row, :appended} =
                 append_commit(conversation, sender, epoch)

        assert security_epoch(conversation) == epoch + 1
      end
    end
  end

  describe "a message for an old epoch is stale" do
    test "a message for the current epoch is accepted",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, commit, :appended} = append_commit(conversation, alice, 0)

      assert {:ok, %Message{} = row, :appended} =
               append_application(conversation, bob, 1)

      assert row.kind == :application
      assert row.epoch == 1
      assert row.message_seq == commit.message_seq + 1
    end

    test "a message for an old or a future epoch is stale",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)
      {:ok, _, :appended} = append_commit(conversation, alice, 1)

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
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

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
        append_commit(conversation, alice, 0,
          welcome: welcome_bytes(),
          welcome_device_ids: [bob.device_id]
        )

      assert {:ok, _, :appended} = append_application(conversation, alice, 1)

      revoke_device(bob.device_id)

      assert {:error, :stale, state} =
               append_application(conversation, alice, 1)

      # The roster no longer has the revoked device: that is the gap to close.
      assert state.security_epoch == 1
      assert Enum.map(state.roster, & &1.device_id) == [alice.device_id]

      assert {:ok, _, :appended} =
               append_commit(conversation, alice, 1,
                 removed_device_ids: [bob.device_id]
               )

      assert {:ok, _, :appended} = append_application(conversation, alice, 2)
    end
  end

  describe "a repeated send makes no second row" do
    test "a repeated message returns the stored row",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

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
      entry = %{
        kind: :commit,
        ciphertext: commit_bytes(conversation.id, 0),
        client_message_id: "b1bd5603-53c0-5bfd-805d-aa1838961fa1"
      }

      assert {:ok, first, :appended} =
               ConversationLog.append(conversation.id, alice, entry)

      assert {:ok, again, :repeated} =
               ConversationLog.append(conversation.id, alice, entry)

      assert again.id == first.id
      assert security_epoch(conversation) == 1
      assert length(log(conversation)) == 1
    end

    test "two devices may use the same client message id",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

      for sender <- [alice, bob] do
        assert {:ok, _, :appended} =
                 ConversationLog.append(conversation.id, sender, %{
                   kind: :application,
                   ciphertext: application_bytes(conversation.id, 1),
                   client_message_id: "0e585f0f-95ca-51d7-b526-7f210fbfe1fc"
                 })
      end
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
      {:ok, _, :appended} = append_commit(conversation, alice, 0)
      {:ok, _, :appended} = append_commit(conversation, alice, 1)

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
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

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
               append_commit(conversation, sender, 0)
    end

    test "a revoked device is refused",
         %{conversation: conversation, alice: alice} do
      revoke_device(alice.device_id)

      assert {:error, :device_not_active} =
               append_commit(conversation, alice, 0)
    end

    test "a device that has not uploaded a KeyPackage is refused",
         %{conversation: conversation, alice: alice, alice_user: alice_user} do
      device_id = device_fixture(alice_user, enrolled: false)
      sender = %{alice | device_id: device_id}

      assert {:error, :device_not_enrolled} =
               append_commit(conversation, sender, 0)
    end

    test "a user who is not a member of the conversation is refused",
         %{conversation: conversation, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      sender = %{user_id: carol.id, device_id: device_fixture(carol)}

      assert {:error, :not_found} = append_commit(conversation, sender, 0)

      assert {:error, :not_found} =
               ConversationLog.state(conversation.id, carol.id)
    end

    test "an unknown conversation is not found", %{alice: alice} do
      unknown = %Conversation{id: Ecto.UUID.generate()}

      assert {:error, :not_found} = append_commit(unknown, alice, 0)
    end
  end

  describe "size limits" do
    test "a message over the limit is refused",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)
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
      welcome = welcome_bytes()

      assert {:ok, row, :appended} =
               append_commit(conversation, alice, 0,
                 welcome: welcome,
                 welcome_device_ids: [bob.device_id]
               )

      assert row.welcome == welcome
      assert row.welcome_device_ids == [bob.device_id]
      assert row.removed_device_ids == []
    end

    test "a Welcome without devices, or devices without a Welcome, is refused",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:error, {:invalid, :welcome_device_ids, :missing}} =
               append_commit(conversation, alice, 0, welcome: welcome_bytes())

      assert {:error, {:invalid, :welcome, :missing}} =
               append_commit(conversation, alice, 0,
                 welcome_device_ids: [bob.device_id]
               )
    end

    test "a Welcome must be an MLS Welcome",
         %{conversation: conversation, alice: alice, bob: bob} do
      assert {:error, {:invalid, :welcome, :wrong_kind}} =
               append_commit(conversation, alice, 0,
                 welcome: commit_bytes(conversation.id, 0),
                 welcome_device_ids: [bob.device_id]
               )
    end

    test "a device id that the server does not know is refused",
         %{conversation: conversation, alice: alice} do
      assert {:error, {:invalid, :welcome_device_ids, :unknown_device}} =
               append_commit(conversation, alice, 0,
                 welcome: welcome_bytes(),
                 welcome_device_ids: ["no-such-device"]
               )

      assert {:error, {:invalid, :removed_device_ids, :unknown_device}} =
               append_commit(conversation, alice, 0,
                 removed_device_ids: ["no-such-device"]
               )
    end

    test "a message cannot carry a Welcome",
         %{conversation: conversation, alice: alice, bob: bob} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

      assert {:error, {:invalid, :welcome, :only_for_commit}} =
               ConversationLog.append(conversation.id, alice, %{
                 kind: :application,
                 ciphertext: application_bytes(conversation.id, 1),
                 client_message_id: "efde2fa8-0f5b-5255-9235-3a08e6dcaec2",
                 welcome: welcome_bytes(),
                 welcome_device_ids: [bob.device_id]
               })
    end

    test "a device reads its Welcomes from a position in the log",
         %{conversation: conversation, alice: alice, bob: bob} do
      first_welcome = welcome_bytes()
      second_welcome = welcome_bytes()

      {:ok, first, :appended} =
        append_commit(conversation, alice, 0,
          welcome: first_welcome,
          welcome_device_ids: [bob.device_id]
        )

      {:ok, _, :appended} =
        append_commit(conversation, alice, 1,
          removed_device_ids: [bob.device_id]
        )

      {:ok, second, :appended} =
        append_commit(conversation, alice, 2,
          welcome: second_welcome,
          welcome_device_ids: [bob.device_id]
        )

      assert {:ok, [one, two]} = ConversationLog.welcomes(conversation.id, bob)

      assert {one.welcome, one.message_seq} ==
               {first_welcome, first.message_seq}

      assert {two.welcome, two.message_seq} ==
               {second_welcome, second.message_seq}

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
    setup %{family: family, alice_user: alice_user, bob_user: bob_user} do
      conversation =
        %Conversation{id: golden()["conversation_id"]}
        |> Conversation.create_changeset(%{
          family_id: family.id,
          conversation_type: :group,
          metadata: %{"name" => "golden"}
        })
        |> Repo.insert!()

      for user <- [alice_user, bob_user] do
        %ConversationParticipant{}
        |> ConversationParticipant.changeset(%{
          conversation_id: conversation.id,
          user_id: user.id
        })
        |> Repo.insert!()
      end

      %{golden_conversation: conversation}
    end

    test "commits and messages are accepted in the order of their epochs, and none out of it",
         %{golden_conversation: conversation, alice: alice, bob: bob} do
      welcome = Base.decode64!(golden()["welcome"]["bytes"])

      append = fn name, kind, fields ->
        ConversationLog.append(
          conversation.id,
          alice,
          Map.merge(
            %{
              kind: kind,
              ciphertext: golden_bytes(name),
              client_message_id: Ecto.UUID.generate()
            },
            fields
          )
        )
      end

      # A message of epoch 1 before the first commit.
      assert {:error, :stale, _} =
               append.("application message", :application, %{})

      assert {:ok, %Message{epoch: 0}, :appended} =
               append.("commit that adds a device", :commit, %{
                 welcome: welcome,
                 welcome_device_ids: [bob.device_id]
               })

      assert {:ok, %Message{epoch: 1}, :appended} =
               append.("application message", :application, %{})

      assert {:ok, %Message{epoch: 1}, :appended} =
               append.(
                 "application message with long authenticated data",
                 :application,
                 %{}
               )

      # The commit of epoch 0 again, as a new send.
      assert {:error, :stale, %{security_epoch: 1}} =
               append.("commit that adds a device", :commit, %{
                 welcome: welcome,
                 welcome_device_ids: [bob.device_id]
               })

      assert {:ok, %Message{epoch: 1}, :appended} =
               append.(
                 "commit that removes a device, with long authenticated data",
                 :commit,
                 %{removed_device_ids: [bob.device_id]}
               )

      assert {:error, :stale, %{security_epoch: 2}} =
               append.("application message", :application, %{})

      assert {:ok, %Message{epoch: 2}, :appended} =
               append.("application message after a removal", :application, %{})

      assert Enum.map(log(conversation), &{&1.kind, &1.epoch}) == [
               {:commit, 0},
               {:application, 1},
               {:application, 1},
               {:commit, 1},
               {:application, 2}
             ]
    end

    test "a marker search finds no plain text in the database",
         %{golden_conversation: conversation, alice: alice, bob: bob} do
      marker = golden()["plain_text_marker"]

      {:ok, _, :appended} =
        ConversationLog.append(conversation.id, alice, %{
          kind: :commit,
          ciphertext: golden_bytes("commit that adds a device"),
          client_message_id: "a8226e42-2825-5254-9a11-52c99228fc2a",
          welcome: Base.decode64!(golden()["welcome"]["bytes"]),
          welcome_device_ids: [bob.device_id]
        })

      {:ok, _, :appended} =
        ConversationLog.append(conversation.id, alice, %{
          kind: :application,
          ciphertext: golden_bytes("application message"),
          client_message_id: "55596544-4ac1-5840-9b16-0405c38f96a0"
        })

      %Postgrex.Result{rows: rows} =
        Repo.query!(
          "SELECT row_to_json(m)::text FROM messages m WHERE conversation_id = $1",
          [Ecto.UUID.dump!(conversation.id)]
        )

      assert length(rows) == 2

      for [row] <- rows do
        refute row =~ marker
        refute row =~ Base.encode16(marker, case: :lower)
      end
    end
  end

  describe "plain text messaging is unchanged" do
    test "a conversation without a group takes plain text as before",
         %{conversation: conversation, alice: alice} do
      assert {:ok, %Message{} = message} =
               MessageService.send_message(%{
                 conversation_id: conversation.id,
                 sender_id: alice.user_id,
                 content: "hello"
               })

      assert message.kind == :plain
      assert message.content == "hello"
      assert message.ciphertext == nil
      assert message.epoch == nil
      assert message.sender_device_id == nil
      assert message.client_message_id == nil
      assert message.welcome_device_ids == []
      assert security_epoch(conversation) == nil
    end

    test "a conversation with a group takes no plain text",
         %{conversation: conversation, alice: alice} do
      {:ok, _, :appended} = append_commit(conversation, alice, 0)

      assert {:error, :stale} =
               MessageService.send_message(%{
                 conversation_id: conversation.id,
                 sender_id: alice.user_id,
                 content: "hello"
               })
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

      ciphertext = commit_bytes(conversation.id, 0)
      welcome = welcome_bytes()

      {:ok, row, :appended} =
        ConversationLog.append(conversation.id, alice, %{
          kind: :commit,
          ciphertext: ciphertext,
          client_message_id: "26d77cab-7b35-5bf8-90ce-4cc856adb9ee",
          welcome: welcome,
          welcome_device_ids: [bob.device_id]
        })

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

      assert {:error, :stale, _} = append_commit(conversation, bob, 0)
      assert_receive {:append, %{result: :stale, security_epoch: 1}}
    end
  end

  # -- Helpers ----------------------------------------------------------------

  defp append_commit(conversation, sender, epoch, fields \\ []) do
    ConversationLog.append(
      conversation.id,
      sender,
      Map.merge(
        %{
          kind: :commit,
          ciphertext: commit_bytes(conversation.id, epoch),
          client_message_id: Ecto.UUID.generate()
        },
        Map.new(fields)
      )
    )
  end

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
