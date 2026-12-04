defmodule Famichat.Chat.GroupCloseConcurrencyTest do
  @moduledoc """
  CNV-11 under real concurrency: a closed group takes no entry after its
  `closed` row. Rule 5 of `messages_accept_log_entry` reads `closed_at`
  under the conversation row lock, so an entry that races the close is
  either before the `closed` row or refused.

  The racing writes run outside the Ecto sandbox (`Famichat.Racing`).
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Famichat.Racing

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Accounts.{Community, User}
  alias Famichat.Chat.{Conversation, ConversationService, Family}
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  @closed "CLS01"

  setup do
    world = Sandbox.unboxed_run(Repo, &create_world/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> delete_world(world) end) end)
    {:ok, world}
  end

  @tag req: "CNV-11"
  test "a send that waits for a close is refused after it", world do
    closer = connect()
    sender = connect()

    held = hold_open(closer, &close(&1, world))

    racing = Task.async(fn -> send_plain(sender, world, world.ben_id) end)
    refute Task.yield(racing, 300), "the send did not wait for the row lock"

    release(held, :commit)
    assert {:error, @closed} = Task.await(racing)
    assert last_event(world) == "closed"
  end

  @tag req: "CNV-11"
  test "a close that waits for a send writes its row after the send", world do
    closer = connect()
    sender = connect()

    held = hold_open(sender, &send_plain(&1, world, world.ben_id))
    assert {:ok, message_seq} = held.result

    racing = Task.async(fn -> close(closer, world) end)
    refute Task.yield(racing, 300), "the close did not wait for the row lock"

    release(held, :commit)
    assert {:ok, _} = Task.await(racing)
    assert closed_seq(world) > message_seq
  end

  @tag req: "CNV-11"
  test "of many sends racing one close, none is after the closed row", world do
    for round <- 1..5 do
      connections = for _ <- 1..6, do: connect()

      results =
        race(connections, fn connection, index ->
          if index == 3 + rem(round, 3),
            do: {:close, close(connection, world)},
            else: {:send, send_plain(connection, world, world.ann_id)}
        end)

      assert [{:close, {:ok, _}}] =
               Enum.filter(results, &match?({:close, _}, &1))

      for {:send, result} <- results do
        assert match?({:ok, _}, result) or result == {:error, @closed}
      end

      closed = closed_seq(world)

      assert Enum.all?(entry_seqs(world), &(&1 < closed)),
             "an entry is after the closed row"

      reopen(world)
    end
  end

  # -- Writes on one connection ----------------------------------------------

  defp close(connection, world) do
    Postgrex.transaction(connection, fn transaction ->
      Postgrex.query!(
        transaction,
        "SELECT set_config('famichat.actor', $1, true)",
        [world.ann_id]
      )

      case Postgrex.query(
             transaction,
             "UPDATE conversations SET closed_at = now() WHERE id = $1",
             [Ecto.UUID.dump!(world.group_id)]
           ) do
        {:ok, _} -> :closed
        {:error, error} -> Postgrex.rollback(transaction, error)
      end
    end)
  end

  @send_plain """
  -- lexicon:allow message_type a retired column that is still NOT NULL
  INSERT INTO messages (id, conversation_id, sender_id, message_type, kind,
    content, inserted_at, updated_at)
  VALUES ($1, $2, $3, 'text', 'plain', 'hi', now(), now())
  RETURNING message_seq
  """

  defp send_plain(connection, world, sender_id) do
    case Postgrex.query(connection, @send_plain, [
           Ecto.UUID.bingenerate(),
           Ecto.UUID.dump!(world.group_id),
           Ecto.UUID.dump!(sender_id)
         ]) do
      {:ok, %Postgrex.Result{rows: [[seq]]}} -> {:ok, seq}
      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> {:error, code}
    end
  end

  # -- Reads ------------------------------------------------------------------

  defp last_event(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.one(
        from m in "messages",
          where: m.conversation_id == type(^world.group_id, Ecto.UUID),
          order_by: [desc: m.message_seq],
          limit: 1,
          select: m.event
      )
    end)
  end

  defp closed_seq(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.one!(
        from m in "messages",
          where:
            m.conversation_id == type(^world.group_id, Ecto.UUID) and
              m.event == "closed",
          select: m.message_seq
      )
    end)
  end

  # Every entry that is not a system row.
  defp entry_seqs(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.all(
        from m in "messages",
          where:
            m.conversation_id == type(^world.group_id, Ecto.UUID) and
              m.kind != "system",
          select: m.message_seq
      )
    end)
  end

  # The next round starts from an open group: the test drops the closed row
  # and the close with the triggers off for this one statement pair.
  defp reopen(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.transaction(fn ->
        Repo.query!("SET LOCAL session_replication_role = replica")
        id = Ecto.UUID.dump!(world.group_id)
        Repo.query!("DELETE FROM messages WHERE conversation_id = $1", [id])

        Repo.query!("UPDATE conversations SET closed_at = NULL WHERE id = $1", [
          id
        ])
      end)
    end)
  end

  # -- The committed rows of one test ----------------------------------------

  defp create_world do
    community_existed? = Repo.exists?(Community)
    family = ChatFixtures.family_fixture()
    ann = ChatFixtures.user_fixture(%{family_id: family.id})
    ben = ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    %{
      community_existed?: community_existed?,
      family_id: family.id,
      group_id: group.id,
      ann_id: ann.id,
      ben_id: ben.id
    }
  end

  defp delete_world(world) do
    Repo.delete_all(from c in Conversation, where: c.id == ^world.group_id)

    Repo.delete_all(
      from u in User, where: u.id in ^[world.ann_id, world.ben_id]
    )

    Repo.delete_all(from f in Family, where: f.id == ^world.family_id)

    unless world.community_existed? do
      Repo.delete_all(Community)
    end
  end
end
