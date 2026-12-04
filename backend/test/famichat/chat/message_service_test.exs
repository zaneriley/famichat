defmodule Famichat.Chat.MessageServiceTest do
  use Famichat.DataCase, async: false

  alias Famichat.Chat.{
    ConversationService,
    MessageService,
    Message
  }

  alias Famichat.Repo
  import Famichat.ChatFixtures

  describe "get_conversation_messages/2" do
    setup do
      conversation = conversation_fixture(%{conversation_type: :direct})
      [user | _] = ConversationService.list_members(conversation)

      {:ok, conversation: conversation, user: user}
    end

    test "returns messages in chronological order", %{
      conversation: conv,
      user: user
    } do
      params1 = valid_message_params(user, conv, "First", 1)
      params2 = valid_message_params(user, conv, "Second", 2)
      {:ok, m1} = MessageService.send_message(params1)
      {:ok, m2} = MessageService.send_message(params2)

      assert {:ok, [%{id: id1}, %{id: id2}]} =
               MessageService.get_conversation_messages(conv.id, user.id)

      assert id1 == m1.id
      assert id2 == m2.id
    end

    test "handles pagination parameters", %{conversation: conv, user: user} do
      create_messages(conv, user, 5)

      assert {:ok, [_, _]} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2
               )

      assert {:ok, messages} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2,
                 offset: 1
               )

      assert length(messages) == 2
    end

    test "supports catch-up cursor via after message_seq (exclusive)", %{
      conversation: conv,
      user: user
    } do
      {:ok, m1} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-1", 1)
        )

      {:ok, m2} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-2", 2)
        )

      {:ok, m3} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-3", 3)
        )

      {:ok, m4} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-4", 4)
        )

      assert {:ok, [msg2, msg3]} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2,
                 after: m1.message_seq
               )

      assert msg2.id == m2.id
      assert msg3.id == m3.id

      assert {:ok, [msg4]} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2,
                 after: m3.message_seq
               )

      assert msg4.id == m4.id
    end

    test "returns invalid pagination when after cursor is not a positive integer",
         %{conversation: conv, user: user} do
      assert {:error, {:invalid_pagination, changeset}} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 after: "not-a-uuid"
               )

      assert {"is invalid", _} = Keyword.fetch!(changeset.errors, :after)
    end

    test "after cursor with message_seq beyond conversation range returns empty",
         %{
           conversation: conv,
           user: user
         } do
      # With integer message_seq cursors, there is no cross-conversation
      # validation. A message_seq value that exceeds the conversation's range
      # simply returns no results (the WHERE clause filters everything out).
      {:ok, _m1} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-1", 1)
        )

      # Use a message_seq far beyond what exists in this conversation
      assert {:ok, []} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 after: 999_999
               )
    end

    test "returns invalid pagination when after and offset are combined", %{
      conversation: conv,
      user: user
    } do
      {:ok, m1} =
        MessageService.send_message(
          valid_message_params(user, conv, "msg-1", 1)
        )

      assert {:error, {:invalid_pagination, changeset}} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 after: m1.message_seq,
                 offset: 1
               )

      assert {"must be empty when after is provided", _} =
               Keyword.fetch!(changeset.errors, :offset)
    end

    @tag req: "MSG-03"
    test "uses message_seq ordering for stable cursor paging", %{
      conversation: conv,
      user: user
    } do
      timestamp = ~U[2026-01-01 00:00:00.000000Z]
      m1 = create_message_at!(user, conv, "same-ts-a", timestamp)
      m2 = create_message_at!(user, conv, "same-ts-b", timestamp)

      m3 =
        create_message_at!(
          user,
          conv,
          "next-ts",
          DateTime.add(timestamp, 1, :second)
        )

      # message_seq is assigned by the DB trigger in insertion order,
      # so m1 gets seq 1, m2 gets seq 2, m3 gets seq 3 regardless of timestamps.
      assert {:ok, first_page} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2
               )

      assert length(first_page) == 2
      first_page_ids = Enum.map(first_page, & &1.id)
      last_msg = List.last(first_page)

      assert {:ok, [next_message]} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 2,
                 after: last_msg.message_seq
               )

      assert next_message.id == m3.id
    end

    test "a bad or missing conversation id is not_found", %{user: user} do
      assert {:error, :not_found} =
               MessageService.get_conversation_messages(nil, user.id)

      assert {:error, :not_found} =
               MessageService.get_conversation_messages(
                 Ecto.UUID.generate(),
                 user.id
               )
    end

    test "preloads associations when requested", %{
      conversation: conv,
      user: user
    } do
      create_message(user, conv, "Test")

      assert {:ok, [msg]} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 preload: [:sender]
               )

      assert %{sender: %Famichat.Accounts.User{}} = msg
    end

    test "returns error for invalid pagination options", %{
      conversation: conversation,
      user: user
    } do
      assert {:error, {:invalid_pagination, changeset}} =
               MessageService.get_conversation_messages(
                 conversation.id,
                 user.id,
                 limit: "ten",
                 offset: -1
               )

      assert {"is invalid", _} = Keyword.fetch!(changeset.errors, :limit)

      assert {"must be greater than or equal to %{number}", _} =
               Keyword.fetch!(changeset.errors, :offset)
    end

    test "telemetry emits telemetry event" do
      conv = conversation_fixture(%{conversation_type: :direct})
      [user | _] = ConversationService.list_members(conv)

      user_id = user.id
      conv_id = conv.id
      params = valid_message_params(user, conv, "Telemetry test message")

      # Attach temporary handler for test environment
      :telemetry.attach_many(
        "test-handler-#{inspect(self())}",
        [[:famichat, :message, :sent]],
        fn event, measurements, metadata, _ ->
          send(self(), {event, measurements, metadata})
        end,
        nil
      )

      {:ok, _msg} = MessageService.send_message(params)

      assert_receive {
                       [:famichat, :message, :sent],
                       %{count: 1},
                       %{sender_id: ^user_id, conversation_id: ^conv_id}
                     },
                     5000

      # Cleanup handler
      :telemetry.detach("test-handler-#{inspect(self())}")
    end
  end

  describe "multi-message pages" do
    setup do
      conversation = conversation_fixture(%{conversation_type: :direct})
      [user | _] = ConversationService.list_members(conversation)

      {:ok, conversation: conversation, user: user}
    end

    test "returns a multi-message page in order with contents intact", %{
      conversation: conv,
      user: user
    } do
      params1 = valid_message_params(user, conv, "Message 1", 1)
      params2 = valid_message_params(user, conv, "Message 2", 2)
      params3 = valid_message_params(user, conv, "Message 3", 3)
      params4 = valid_message_params(user, conv, "Message 4", 4)
      params5 = valid_message_params(user, conv, "Message 5", 5)

      {:ok, m1} = MessageService.send_message(params1)
      {:ok, m2} = MessageService.send_message(params2)
      {:ok, m3} = MessageService.send_message(params3)
      {:ok, m4} = MessageService.send_message(params4)
      {:ok, m5} = MessageService.send_message(params5)

      assert {:ok, retrieved} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 5
               )

      # Verify all messages are returned and in correct order
      assert length(retrieved) == 5
      assert Enum.map(retrieved, & &1.id) == [m1.id, m2.id, m3.id, m4.id, m5.id]

      # Verify message contents are intact
      assert Enum.map(retrieved, & &1.content) == [
               "Message 1",
               "Message 2",
               "Message 3",
               "Message 4",
               "Message 5"
             ]
    end

    test "repeated retrieval returns identical messages",
         %{conversation: conv, user: user} do
      params = valid_message_params(user, conv, "Test message")
      {:ok, message} = MessageService.send_message(params)

      assert {:ok, [retrieved1]} =
               MessageService.get_conversation_messages(conv.id, user.id)

      assert retrieved1.id == message.id
      assert retrieved1.content == "Test message"

      assert {:ok, [retrieved2]} =
               MessageService.get_conversation_messages(conv.id, user.id)

      assert retrieved2.id == message.id
      assert retrieved2.content == "Test message"

      # Verify the message content and metadata remain unchanged across retrievals
      assert retrieved1 == retrieved2
    end
  end

  describe "send_message/1" do
    setup do
      conv = conversation_fixture(%{conversation_type: :direct})
      [participant | _] = ConversationService.list_members(conv)

      {:ok, user: participant, conv: conv}
    end

    test "creates valid message", %{user: user, conv: conv} do
      params = valid_message_params(user, conv)
      assert {:ok, %Message{}} = MessageService.send_message(params)
    end

    test "validates required fields", %{user: user, conv: conv} do
      assert {:error, {:missing_fields, [:content]}} =
               MessageService.send_message(%{
                 sender_id: user.id,
                 conversation_id: conv.id
               })
    end

    test "verifies sender existence", %{conv: conv} do
      params = valid_message_params(%{id: Ecto.UUID.generate()}, conv)
      assert {:error, :sender_not_found} = MessageService.send_message(params)
    end

    test "verifies conversation existence", %{user: user} do
      params = valid_message_params(user, %{id: Ecto.UUID.generate()})

      assert {:error, :conversation_not_found} =
               MessageService.send_message(params)
    end

    test "rejects messages from non-participants", %{conv: conv} do
      outsider = user_fixture(%{family_id: conv.family_id})
      params = valid_message_params(outsider, conv)

      assert {:error, :not_member} = MessageService.send_message(params)
    end

    test "rejects cross-family messages in family conversation", %{user: user} do
      family = family_fixture()
      _member = membership_fixture(user, family)

      family_conversation =
        conversation_fixture(%{
          conversation_type: :family,
          family_id: family.id,
          user1: user
        })

      outsider = user_fixture()
      params = valid_message_params(outsider, family_conversation)

      assert {:error, :not_member} = MessageService.send_message(params)
    end

    test "emits telemetry on authorization failure", %{conv: conv} do
      outsider = user_fixture(%{family_id: conv.family_id})

      :telemetry.attach_many(
        "auth-denied-#{inspect(self())}",
        [[:famichat, :conversation, :authorization_denied]],
        fn event, measurements, metadata, _ ->
          send(self(), {event, measurements, metadata})
        end,
        nil
      )

      params = valid_message_params(outsider, conv)
      assert {:error, :not_member} = MessageService.send_message(params)

      assert_receive {
                       [:famichat, :conversation, :authorization_denied],
                       %{count: 1},
                       %{reason: :not_member}
                     },
                     5_000

      :telemetry.detach("auth-denied-#{inspect(self())}")
    end
  end

  defp create_messages(conv, user, count) do
    for i <- 1..count do
      create_message(user, conv, "Msg #{i}", i)
    end
  end

  defp create_message(user, conv, content, delay_sec \\ 0) do
    message = %Message{
      sender_id: user.id,
      conversation_id: conv.id,
      content: content,
      inserted_at: DateTime.add(DateTime.utc_now(), delay_sec, :second)
    }

    Repo.insert(message)
  end

  defp create_message_at!(user, conv, content, inserted_at) do
    %Message{
      sender_id: user.id,
      conversation_id: conv.id,
      content: content,
      inserted_at: inserted_at,
      updated_at: inserted_at
    }
    |> Repo.insert!()
  end

  defp valid_message_params(
         user,
         conv,
         content \\ "Valid message",
         delay_sec \\ 0
       ) do
    %{
      sender_id: user.id,
      conversation_id: conv.id,
      content: content,
      inserted_at: DateTime.add(DateTime.utc_now(), delay_sec, :second)
    }
  end
end
