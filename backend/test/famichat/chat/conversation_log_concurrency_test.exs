defmodule Famichat.Chat.ConversationLogConcurrencyTest do
  @moduledoc """
  The rules of the conversation log, under real concurrency.

  These tests do not use the Ecto sandbox for the racing writes. The sandbox
  gives every process of a test the same connection and the same transaction,
  so it can prove nothing about row locks. Here each racer is its own
  PostgreSQL connection, the rows are really committed, and the test deletes
  them at the end.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Accounts.{Community, User, UserDevice}
  alias Famichat.Chat.{Conversation, Family}
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  @stale "MLS01"

  setup do
    world = Sandbox.unboxed_run(Repo, &create_world/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> delete_world(world) end) end)
    {:ok, world}
  end

  describe "a conversation accepts one commit for each epoch" do
    test "the second of two commits for one epoch waits for the first, then is stale",
         world do
      first = connect()
      second = connect()

      held = hold_open(first, commit(world, world.alice_device, 0))
      assert {:ok, _} = held.inserted

      racing =
        Task.async(fn -> insert(second, commit(world, world.bob_device, 0)) end)

      refute Task.yield(racing, 300),
             "the second commit did not wait for the row lock"

      release(held, :commit)
      assert {:error, @stale, "commit_epoch_mismatch"} = Task.await(racing)

      assert security_epoch(world) == 1
      assert [{"commit", 0, 1}] = log(world)
    end

    test "a commit that is rolled back leaves the epoch open for the next one",
         world do
      first = connect()
      second = connect()

      held = hold_open(first, commit(world, world.alice_device, 0))

      racing =
        Task.async(fn -> insert(second, commit(world, world.bob_device, 0)) end)

      refute Task.yield(racing, 300)

      release(held, :rollback)
      assert {:ok, _} = Task.await(racing)

      assert security_epoch(world) == 1
      assert [{"commit", 0, _seq}] = log(world)
    end

    @tag req: ["MSG-03", "MEM-09"]
    test "of many commits racing for each epoch, exactly one wins each time",
         world do
      racers = for _ <- 1..8, do: connect()

      for epoch <- 0..5 do
        results =
          race(racers, fn connection, index ->
            device =
              Enum.at([world.alice_device, world.bob_device], rem(index, 2))

            insert(connection, commit(world, device, epoch))
          end)

        assert Enum.count(results, &match?({:ok, _}, &1)) == 1

        assert Enum.count(results, &match?({:error, @stale, _}, &1)) ==
                 length(racers) - 1

        assert security_epoch(world) == epoch + 1
      end

      assert log(world) == for(epoch <- 0..5, do: {"commit", epoch, epoch + 1})
    end
  end

  describe "a message for an old epoch is stale" do
    test "a message that races a commit and loses is stale", world do
      committer = connect()
      sender = connect()
      assert {:ok, _} = insert(committer, commit(world, world.alice_device, 0))

      held = hold_open(committer, commit(world, world.alice_device, 1))
      assert {:ok, _} = held.inserted

      racing =
        Task.async(fn ->
          insert(sender, application(world, world.bob_device, 1))
        end)

      refute Task.yield(racing, 300),
             "the message did not wait for the row lock"

      release(held, :commit)
      assert {:error, @stale, "application_epoch_mismatch"} = Task.await(racing)

      assert [{"commit", 0, 1}, {"commit", 1, 2}] = log(world)
    end

    @tag req: "MSG-03"
    test "a message that races a commit and wins is before it in the log",
         world do
      committer = connect()
      sender = connect()
      assert {:ok, _} = insert(committer, commit(world, world.alice_device, 0))

      held = hold_open(sender, application(world, world.bob_device, 1))
      assert {:ok, _} = held.inserted

      racing =
        Task.async(fn ->
          insert(committer, commit(world, world.alice_device, 1))
        end)

      refute Task.yield(racing, 300), "the commit did not wait for the row lock"

      release(held, :commit)
      assert {:ok, _} = Task.await(racing)

      assert [{"commit", 0, 1}, {"application", 1, 2}, {"commit", 1, 3}] =
               log(world)
    end

    test "no accepted message of an epoch is after the commit of that epoch",
         world do
      racers = for _ <- 1..10, do: connect()
      assert {:ok, _} = insert(hd(racers), commit(world, world.alice_device, 0))

      for epoch <- 1..4 do
        results =
          race(racers, fn connection, index ->
            if index < 3 do
              {:commit,
               insert(connection, commit(world, world.alice_device, epoch))}
            else
              {:application,
               insert(connection, application(world, world.bob_device, epoch))}
            end
          end)

        commits = for {:commit, result} <- results, do: result
        assert Enum.count(commits, &match?({:ok, _}, &1)) == 1

        for {:application, result} <- results do
          assert match?({:ok, _}, result) or
                   match?(
                     {:error, @stale, "application_epoch_mismatch"},
                     result
                   )
        end
      end

      entries = log(world)

      commit_seq =
        for {"commit", epoch, seq} <- entries, into: %{}, do: {epoch, seq}

      for {"application", epoch, seq} <- entries do
        assert seq < Map.fetch!(commit_seq, epoch),
               "a message for epoch #{epoch} is after the commit of epoch #{epoch}"

        assert seq > Map.fetch!(commit_seq, epoch - 1)
      end

      # The log has no hole and no repeated position.
      assert Enum.map(entries, &elem(&1, 2)) == Enum.to_list(1..length(entries))
    end
  end

  describe "a message is stale while a removed device is still in the group" do
    test "a commit that removes the device reopens the conversation", world do
      connection = connect()

      assert {:ok, _} =
               insert(
                 connection,
                 commit(world, world.alice_device, 0,
                   welcome: <<1>>,
                   welcome_device_ids: [world.bob_device]
                 )
               )

      assert {:ok, _} =
               insert(connection, application(world, world.alice_device, 1))

      revoke(connection, world.bob_device)

      assert {:error, @stale, "removal_open"} =
               insert(connection, application(world, world.alice_device, 1))

      # A commit that does not remove the device is accepted, and the
      # conversation stays closed.
      assert {:ok, _} = insert(connection, commit(world, world.alice_device, 1))

      assert {:error, @stale, "removal_open"} =
               insert(connection, application(world, world.alice_device, 2))

      assert {:ok, _} =
               insert(
                 connection,
                 commit(world, world.alice_device, 2,
                   removed_device_ids: [world.bob_device]
                 )
               )

      assert {:ok, _} =
               insert(connection, application(world, world.alice_device, 3))
    end

    test "the device that made the group counts as in the group", world do
      connection = connect()
      assert {:ok, _} = insert(connection, commit(world, world.alice_device, 0))

      revoke(connection, world.alice_device)

      assert {:error, @stale, "removal_open"} =
               insert(connection, application(world, world.bob_device, 1))
    end

    test "a device that is removed and added again is in the group again",
         world do
      connection = connect()

      assert {:ok, _} =
               insert(
                 connection,
                 commit(world, world.alice_device, 0,
                   welcome: <<1>>,
                   welcome_device_ids: [world.bob_device]
                 )
               )

      assert {:ok, _} =
               insert(
                 connection,
                 commit(world, world.alice_device, 1,
                   removed_device_ids: [world.bob_device]
                 )
               )

      assert {:ok, _} =
               insert(
                 connection,
                 commit(world, world.alice_device, 2,
                   welcome: <<1>>,
                   welcome_device_ids: [world.bob_device]
                 )
               )

      revoke(connection, world.bob_device)

      assert {:error, @stale, "removal_open"} =
               insert(connection, application(world, world.alice_device, 3))
    end

    test "a revoked device that the log never added closes nothing", world do
      connection = connect()
      assert {:ok, _} = insert(connection, commit(world, world.alice_device, 0))

      revoke(connection, world.bob_device)

      assert {:ok, _} =
               insert(connection, application(world, world.alice_device, 1))
    end
  end

  describe "plain text and the conversation log" do
    test "a conversation without a group accepts plain text and no message",
         world do
      connection = connect()

      assert {:ok, _} = insert(connection, plain(world, "hello"))

      assert {:error, @stale, "application_epoch_mismatch"} =
               insert(connection, application(world, world.alice_device, 0))

      assert security_epoch(world) == nil
    end

    test "a conversation with a group rejects plain text", world do
      connection = connect()
      assert {:ok, _} = insert(connection, commit(world, world.alice_device, 0))

      assert {:error, @stale, "plain_text_in_mls_conversation"} =
               insert(connection, plain(world, "hello"))
    end

    test "plain text that races the first commit and loses is rejected",
         world do
      committer = connect()
      sender = connect()

      held = hold_open(committer, commit(world, world.alice_device, 0))
      racing = Task.async(fn -> insert(sender, plain(world, "hello")) end)
      refute Task.yield(racing, 300)

      release(held, :commit)

      assert {:error, @stale, "plain_text_in_mls_conversation"} =
               Task.await(racing)
    end
  end

  describe "the shape of a row" do
    test "a plain row cannot carry bytes and a message cannot carry plain text",
         world do
      connection = connect()

      assert {:error, "23514", _} =
               insert(connection, %{plain(world, "hello") | ciphertext: <<1>>})

      assert {:error, "23514", _} =
               insert(connection, %{
                 commit(world, world.alice_device, 0)
                 | content: "hello"
               })

      assert {:ok, _} = insert(connection, commit(world, world.alice_device, 0))

      assert {:error, "23514", _} =
               insert(connection, %{
                 application(world, world.alice_device, 1)
                 | welcome_device_ids: [world.bob_device]
               })
    end

    test "one device cannot use a client message id twice in a conversation",
         world do
      connection = connect()
      entry = commit(world, world.alice_device, 0)
      assert {:ok, _} = insert(connection, entry)

      repeat = %{
        application(world, world.alice_device, 1)
        | client_message_id: entry.client_message_id
      }

      assert {:error, "23505", _} = insert(connection, repeat)
    end
  end

  # -- The committed rows of one test ----------------------------------------

  defp create_world do
    community_existed? = Repo.exists?(Community)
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

    %{
      community_existed?: community_existed?,
      family_id: family.id,
      conversation_id: conversation.id,
      alice_id: alice.id,
      bob_id: bob.id,
      alice_device: device_fixture(alice),
      bob_device: device_fixture(bob)
    }
  end

  defp device_fixture(%User{} = user) do
    device_id = Ecto.UUID.generate()

    %UserDevice{}
    |> UserDevice.changeset(%{user_id: user.id, device_id: device_id})
    |> Repo.insert!()

    device_id
  end

  defp delete_world(world) do
    Repo.delete_all(
      from c in Conversation, where: c.id == ^world.conversation_id
    )

    Repo.delete_all(
      from u in User, where: u.id in ^[world.alice_id, world.bob_id]
    )

    Repo.delete_all(from f in Family, where: f.id == ^world.family_id)

    unless world.community_existed? do
      Repo.delete_all(Community)
    end
  end

  # -- Rows -------------------------------------------------------------------

  defp commit(world, device_id, epoch, fields \\ []) do
    world
    |> row(device_id)
    |> Map.merge(%{kind: "commit", ciphertext: <<epoch>>, epoch: epoch})
    |> Map.merge(Map.new(fields))
  end

  defp application(world, device_id, epoch) do
    world
    |> row(device_id)
    |> Map.merge(%{kind: "application", ciphertext: <<epoch>>, epoch: epoch})
  end

  defp plain(world, content) do
    %{
      row(world, nil)
      | kind: "plain",
        content: content,
        sender_device_id: nil,
        client_message_id: nil
    }
  end

  defp row(world, device_id) do
    sender_id =
      if device_id == world.bob_device, do: world.bob_id, else: world.alice_id

    %{
      conversation_id: world.conversation_id,
      sender_id: sender_id,
      sender_device_id: device_id,
      client_message_id: Ecto.UUID.generate(),
      kind: nil,
      content: nil,
      ciphertext: nil,
      epoch: nil,
      welcome: nil,
      welcome_device_ids: [],
      removed_device_ids: []
    }
  end

  # -- Connections ------------------------------------------------------------

  defp connect do
    options =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :database])
      |> Keyword.put(:pool_size, 1)

    {:ok, connection} = Postgrex.start_link(options)
    connection
  end

  @insert """
  INSERT INTO messages (
    id, conversation_id, sender_id, message_type, status, kind, content,
    ciphertext, epoch, sender_device_id, client_message_id, welcome,
    welcome_device_ids, removed_device_ids, inserted_at, updated_at
  )
  VALUES ($1, $2, $3, 'text', 'sent', $4, $5, $6, $7, $8, $9, $10, $11, $12, now(), now())
  RETURNING message_seq
  """

  defp insert(connection, row) do
    parameters = [
      Ecto.UUID.bingenerate(),
      Ecto.UUID.dump!(row.conversation_id),
      Ecto.UUID.dump!(row.sender_id),
      row.kind,
      row.content,
      row.ciphertext,
      row.epoch,
      row.sender_device_id,
      row.client_message_id && Ecto.UUID.dump!(row.client_message_id),
      row.welcome,
      row.welcome_device_ids,
      row.removed_device_ids
    ]

    case Postgrex.query(connection, @insert, parameters) do
      {:ok, %Postgrex.Result{rows: [[message_seq]]}} ->
        {:ok, message_seq}

      {:error, %Postgrex.Error{postgres: %{pg_code: code} = postgres}} ->
        {:error, code, Map.get(postgres, :detail)}
    end
  end

  # Inserts a row in a transaction and keeps the transaction open until
  # `release/2`.
  defp hold_open(connection, row) do
    test = self()

    task =
      Task.async(fn ->
        Postgrex.transaction(connection, fn transaction ->
          send(test, {:inserted, self(), insert(transaction, row)})

          receive do
            :commit -> :committed
            :rollback -> Postgrex.rollback(transaction, :rolled_back)
          end
        end)
      end)

    pid = task.pid
    assert_receive {:inserted, ^pid, inserted}, 5_000
    %{task: task, inserted: inserted}
  end

  defp release(%{task: task}, :commit) do
    send(task.pid, :commit)
    assert {:ok, :committed} = Task.await(task)
  end

  defp release(%{task: task}, :rollback) do
    send(task.pid, :rollback)
    assert {:error, :rolled_back} = Task.await(task)
  end

  # Runs `fun` on every connection at the same moment.
  defp race(connections, fun) do
    test = self()

    tasks =
      connections
      |> Enum.with_index()
      |> Enum.map(fn {connection, index} ->
        Task.async(fn ->
          send(test, {:ready, self()})

          receive do
            :go -> fun.(connection, index)
          end
        end)
      end)

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 15_000)
  end

  defp revoke(connection, device_id) do
    Postgrex.query!(
      connection,
      "UPDATE user_devices SET revoked_at = now() WHERE device_id = $1",
      [device_id]
    )
  end

  # -- Reads ------------------------------------------------------------------

  defp security_epoch(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.one!(
        from c in Conversation,
          where: c.id == ^world.conversation_id,
          select: c.security_epoch
      )
    end)
  end

  # The log as `{kind, epoch, message_seq}`, without plain rows.
  defp log(world) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.all(
        from m in "messages",
          where:
            m.conversation_id == type(^world.conversation_id, :binary_id) and
              m.kind != "plain",
          order_by: m.message_seq,
          select: {m.kind, m.epoch, m.message_seq}
      )
    end)
  end
end
