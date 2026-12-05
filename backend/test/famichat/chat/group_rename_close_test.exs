defmodule Famichat.Chat.GroupRenameCloseTest do
  @moduledoc """
  CNV-07 (rename a group) and CNV-11 (close a group), with their system
  rows (MEM-05). `GroupCloseConcurrencyTest` races a close against sends
  without the sandbox.
  """
  use Famichat.DataCase, async: true

  import Ecto.Query

  alias Famichat.Chat.{
    Conversation,
    ConversationService,
    Membership,
    Message,
    MessageService
  }

  alias Famichat.{ChatFixtures, MlsFixtures}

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

  defp new_events(conversation), do: Enum.drop(events(conversation), 2)

  # An encrypted message; the first one in the group also makes its first
  # commit.
  defp send_message(conversation, sender),
    do: MlsFixtures.send_encrypted(conversation.id, sender)

  defp reload(conversation), do: Repo.get!(Conversation, conversation.id)

  # Runs one statement as `actor` in a savepoint and rolls it back, so that a
  # refused statement does not end the test's transaction.
  defp in_rollback(actor, sql, params) do
    Repo.transaction(fn ->
      if actor,
        do:
          Repo.query!("SELECT set_config('famichat.actor', $1, true)", [actor])

      Repo.rollback(Repo.query(sql, params))
    end)
  end

  # The log append puts its insert in a savepoint, so a refused send leaves
  # the test's transaction open.
  defp refused_send(conversation, sender),
    do: send_message(conversation, sender)

  describe "rename (CNV-07)" do
    @tag req: ["CNV-07", "MEM-05"]
    test "an admin renames; the log gets one renamed row with no subject",
         %{ann: ann, group: group} do
      assert {:ok, renamed} =
               ConversationService.rename_group(ann.id, group.id, "Trip")

      assert renamed.metadata["name"] == "Trip"
      assert reload(group).metadata["name"] == "Trip"
      assert new_events(group) == [{:renamed, ann.id, nil}]
    end

    @tag req: ["CNV-07", "MEM-05"]
    test "the same name again writes no row", %{ann: ann, group: group} do
      {:ok, _} = ConversationService.rename_group(ann.id, group.id, "G")
      assert new_events(group) == []
    end

    @tag req: "CNV-07"
    test "a member who is not an admin, or a non-member, cannot rename",
         %{ben: ben, cat: cat, group: group} do
      assert {:error, :not_admin} =
               ConversationService.rename_group(ben.id, group.id, "X")

      assert {:error, :not_found} =
               ConversationService.rename_group(cat.id, group.id, "X")

      assert reload(group).metadata["name"] == "G"
      assert new_events(group) == []
    end

    @tag req: "CNV-07"
    test "a name is 1 to 100 code points and not only spaces",
         %{ann: ann, group: group} do
      for bad <- ["", "   ", String.duplicate("a", 101), nil, 7, %{}] do
        assert {:error, :invalid} =
                 ConversationService.rename_group(ann.id, group.id, bad)
      end

      longest = String.duplicate("é", 100)

      assert {:ok, _} =
               ConversationService.rename_group(ann.id, group.id, longest)

      assert new_events(group) == [{:renamed, ann.id, nil}]
    end

    @tag req: "CNV-07"
    test "only a group can be renamed", %{ann: ann, ben: ben} do
      {:ok, direct} =
        ConversationService.create_direct_conversation(ann.id, ben.id)

      assert {:error, :not_a_group} =
               ConversationService.rename_group(ann.id, direct.id, "X")
    end

    @tag req: ["CNV-07", "MEM-05"]
    test "the database refuses a rename with no actor and a name too long",
         %{ann: ann, group: group} do
      rename =
        "UPDATE conversations SET metadata = jsonb_set(metadata, '{name}', to_jsonb($2::text)) WHERE id = $1"

      id = Ecto.UUID.dump!(group.id)

      assert {:error, {:error, %Postgrex.Error{postgres: %{message: message}}}} =
               in_rollback(nil, rename, [id, "New"])

      assert message =~ "needs famichat.actor"

      assert {:error,
              {:error,
               %Postgrex.Error{
                 postgres: %{constraint: "conversations_group_name"}
               }}} =
               in_rollback(ann.id, rename, [id, String.duplicate("a", 101)])

      assert {:error, {:ok, _}} = in_rollback(ann.id, rename, [id, "New"])
    end
  end

  describe "close (CNV-11)" do
    @tag req: ["CNV-11", "MEM-05"]
    test "an admin closes one time; the log gets one closed row",
         %{ann: ann, group: group} do
      assert {:ok, closed} = ConversationService.close_group(ann.id, group.id)
      assert %DateTime{} = closed.closed_at
      # The two `added` rows before it are erased (tombstones).
      assert events(group) == [{:closed, ann.id, nil}]

      assert {:error, :closed} =
               ConversationService.close_group(ann.id, group.id)

      assert events(group) == [{:closed, ann.id, nil}]
    end

    @tag req: "CNV-11"
    test "a member who is not an admin cannot close",
         %{ben: ben, group: group} do
      assert {:error, :not_admin} =
               ConversationService.close_group(ben.id, group.id)

      assert reload(group).closed_at == nil
    end

    @tag req: "CNV-11"
    test "after close: no message, member change or rename",
         %{ann: ann, ben: ben, cat: cat, group: group} do
      {:ok, _} = send_message(group, ben)
      {:ok, _} = ConversationService.close_group(ann.id, group.id)

      assert {:error, :closed} = refused_send(group, ben)
      assert {:error, :closed} = refused_send(group, ann)
      assert {:error, :closed} = Membership.add(ann.id, group.id, cat.id)
      assert {:error, :closed} = Membership.remove(ann.id, group.id, ben.id)

      assert {:error, :closed} =
               Membership.set_role(ann.id, group.id, ben.id, "admin")

      assert {:error, :closed} =
               ConversationService.rename_group(ann.id, group.id, "X")

      assert List.last(events(group)) == {:closed, ann.id, nil}
    end

    @tag req: ["CNV-11", "MEM-05"]
    test "close erases every entry before the closed row; members may leave",
         %{ann: ann, ben: ben, group: group} do
      {:ok, _} = send_message(group, ben)
      {:ok, _} = ConversationService.close_group(ann.id, group.id)

      {:ok, messages} =
        MessageService.get_conversation_messages(group.id, ann.id)

      # Two `added` rows, the first commit and the message, then `closed`.
      assert [:tombstone, :tombstone, :tombstone, :tombstone, :system] ==
               Enum.map(messages, & &1.kind)

      assert Enum.map(messages, & &1.message_seq) == [1, 2, 3, 4, 5]

      for m <- Enum.take(messages, 4) do
        assert {m.ciphertext, m.sender_id, m.event, m.subject_id} ==
                 {nil, nil, nil, nil}
      end

      assert :ok = Membership.leave(ben.id, group.id)
      assert List.last(events(group)) == {:left, ben.id, ben.id}
    end

    @tag req: ["CNV-11", "MEM-05"]
    test "after close, leaving the family still removes the person",
         %{family: family, ann: ann, ben: ben, group: group} do
      {:ok, _} = ConversationService.close_group(ann.id, group.id)

      Repo.delete_all(
        from fm in "family_memberships",
          where:
            fm.family_id == type(^family.id, Ecto.UUID) and
              fm.user_id == type(^ben.id, Ecto.UUID)
      )

      assert List.last(events(group)) == {:left, ben.id, ben.id}
    end

    @tag req: "CNV-11"
    test "the database refuses a reopen, a second closed row, a new member and a close of another type",
         %{ann: ann, ben: ben, cat: cat, group: group} do
      {:ok, _} = ConversationService.close_group(ann.id, group.id)
      id = Ecto.UUID.dump!(group.id)

      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "CLS01"}}}} =
               in_rollback(
                 ann.id,
                 "UPDATE conversations SET closed_at = NULL WHERE id = $1",
                 [id]
               )

      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "CLS01"}}}} =
               in_rollback(
                 ann.id,
                 "UPDATE conversations SET closed_at = now() WHERE id = $1",
                 [id]
               )

      assert {:error,
              {:error, %Postgrex.Error{postgres: %{code: :unique_violation}}}} =
               in_rollback(
                 ann.id,
                 """
                 INSERT INTO messages (id, conversation_id, sender_id, kind, event,
                   inserted_at, updated_at)
                 VALUES (gen_random_uuid(), $1, $2, 'system', 'closed', now(), now())
                 """,
                 [id, Ecto.UUID.dump!(ann.id)]
               )

      # A member row written straight to the table, as a change that raced
      # the close would write it.
      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "CLS01"}}}} =
               in_rollback(
                 ann.id,
                 "INSERT INTO conversation_members (conversation_id, user_id, role, inserted_at, updated_at) VALUES ($1, $2, 'member', now(), now())",
                 [id, Ecto.UUID.dump!(cat.id)]
               )

      # A member row written straight to the table, as a change that raced
      # the close would write it.
      assert {:error, {:error, %Postgrex.Error{postgres: %{pg_code: "CLS01"}}}} =
               in_rollback(
                 ann.id,
                 "INSERT INTO conversation_members (conversation_id, user_id, role, inserted_at, updated_at) VALUES ($1, $2, 'member', now(), now())",
                 [id, Ecto.UUID.dump!(cat.id)]
               )

      {:ok, direct} =
        ConversationService.create_direct_conversation(ann.id, ben.id)

      assert {:error,
              {:error, %Postgrex.Error{postgres: %{code: :check_violation}}}} =
               in_rollback(
                 ann.id,
                 "UPDATE conversations SET closed_at = now() WHERE id = $1",
                 [Ecto.UUID.dump!(direct.id)]
               )
    end
  end
end
