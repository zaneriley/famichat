defmodule Famichat.Chat.MessageServiceTest do
  use Famichat.DataCase, async: false

  alias Famichat.Chat.{Membership, MessageService}
  alias Famichat.{MlsFixtures, Repo}
  import Famichat.ChatFixtures

  describe "get_conversation_messages/2" do
    setup do
      conversation = conversation_fixture(%{conversation_type: :direct})
      [user | _] = conversation |> Membership.members() |> Repo.all()

      {:ok, conversation: conversation, user: user}
    end

    test "returns messages in chronological order", %{
      conversation: conv,
      user: user
    } do
      m1 = send!(user, conv)
      m2 = send!(user, conv)

      assert {:ok, [%{id: id1}, %{id: id2}]} = read(conv, user)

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
      m1 = send!(user, conv)

      m2 = send!(user, conv)

      m3 = send!(user, conv)

      m4 = send!(user, conv)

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
      _m1 = send!(user, conv)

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
      m1 = send!(user, conv)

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
      # message_seq, set by the database in insert order, is the order; a
      # log entry never changes, so no time can move it (the first send also
      # starts the group).
      m1 = send!(user, conv)
      m2 = send!(user, conv)
      m3 = send!(user, conv)

      assert {:ok, first_page} =
               MessageService.get_conversation_messages(conv.id, user.id,
                 limit: 3
               )

      assert Enum.map(first_page, & &1.id) |> Enum.drop(1) == [m1.id, m2.id]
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
      send!(user, conv)

      assert {:ok, [msg]} = read(conv, user, preload: [:sender])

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
  end

  describe "multi-message pages" do
    setup do
      conversation = conversation_fixture(%{conversation_type: :direct})
      [user | _] = conversation |> Membership.members() |> Repo.all()

      {:ok, conversation: conversation, user: user}
    end

    test "returns a multi-message page in order with contents intact", %{
      conversation: conv,
      user: user
    } do
      sent = create_messages(conv, user, 5)

      assert {:ok, retrieved} = read(conv, user, limit: 6)

      # Every message, in order, with the bytes the device sent.
      assert Enum.map(retrieved, & &1.id) == Enum.map(sent, & &1.id)

      assert Enum.map(retrieved, & &1.ciphertext) ==
               Enum.map(sent, & &1.ciphertext)
    end

    test "repeated retrieval returns identical messages",
         %{conversation: conv, user: user} do
      message = send!(user, conv)

      assert {:ok, [retrieved1]} = read(conv, user)
      assert retrieved1.id == message.id
      assert retrieved1.ciphertext == message.ciphertext

      assert {:ok, [retrieved2]} = read(conv, user)
      assert retrieved2.id == message.id

      # Verify the message content and metadata remain unchanged across retrievals
      assert retrieved1 == retrieved2
    end
  end

  # One encrypted message from the person. The first one also starts the
  # group: a commit row comes before it in the log.
  defp send!(user, conv), do: MlsFixtures.send_encrypted!(conv.id, user)

  defp create_messages(conv, user, count) do
    for _ <- 1..count, do: send!(user, conv)
  end

  # The log of the conversation without the commit that started the group.
  defp read(conv, user, opts \\ []) do
    with {:ok, rows} <-
           MessageService.get_conversation_messages(conv.id, user.id, opts) do
      {:ok, Enum.reject(rows, &(&1.kind == :commit))}
    end
  end
end
