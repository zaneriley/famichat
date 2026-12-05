defmodule Famichat.Racing do
  @moduledoc """
  Helpers for tests that race writes on real PostgreSQL connections, outside
  the Ecto sandbox. The sandbox gives every process of a test one connection
  and one transaction, so it can prove nothing about row locks. Here each
  racer is its own connection and its rows really commit; the test deletes
  them at the end.
  """
  import Ecto.Query
  import ExUnit.Assertions

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Accounts.{Community, User}
  alias Famichat.Chat.{Conversation, ConversationService, Family}
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias Famichat.Repo

  @doc """
  Commits a family with two people, Ann (admin) and Ben, each with one
  enrolled device, and a group of both whose MLS group Ann's device started
  (one commit, epoch 1). Deletes them when the test ends. Call it from
  `setup`.
  """
  def group_world do
    world = Sandbox.unboxed_run(Repo, &create_world/0)

    ExUnit.Callbacks.on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> delete_world(world) end)
    end)

    world
  end

  defp create_world do
    community_existed? = Repo.exists?(Community)
    family = ChatFixtures.family_fixture()
    ann = ChatFixtures.user_fixture(%{family_id: family.id})
    ben = ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    ann_device = MlsFixtures.device_fixture(ann)
    ben_device = MlsFixtures.device_fixture(ben)

    {:ok, _commit, :appended} =
      MlsFixtures.append_commit(group.id, %{
        user_id: ann.id,
        device_id: ann_device
      })

    %{
      community_existed?: community_existed?,
      family_id: family.id,
      group_id: group.id,
      ann_id: ann.id,
      ben_id: ben.id,
      devices: %{ann.id => ann_device, ben.id => ben_device}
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

  @doc """
  Sends an encrypted message to the world's group on `connection`, as the
  person's device: an application row at the group's epoch, with bytes the
  server does not read. Gives `{:ok, message_seq}` or `{:error, sqlstate}`.
  """
  def send_message(connection, world, sender_id) do
    case Postgrex.query(
           connection,
           """
           INSERT INTO messages (id, conversation_id, sender_id, kind,
             ciphertext, epoch, sender_device_id, client_message_id,
             inserted_at, updated_at)
           SELECT $1, c.id, $3, 'application', $4, c.security_epoch, $5, $6,
             now(), now()
             FROM conversations c
             WHERE c.id = $2
           RETURNING message_seq
           """,
           [
             Ecto.UUID.bingenerate(),
             Ecto.UUID.dump!(world.group_id),
             Ecto.UUID.dump!(sender_id),
             :crypto.strong_rand_bytes(64),
             Map.fetch!(world.devices, sender_id),
             Ecto.UUID.bingenerate()
           ]
         ) do
      {:ok, %Postgrex.Result{rows: [[seq]]}} -> {:ok, seq}
      {:error, %Postgrex.Error{postgres: %{pg_code: code}}} -> {:error, code}
    end
  end

  @doc "A new connection of its own to the test database."
  def connect do
    options =
      Repo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :database])
      |> Keyword.put(:pool_size, 1)

    {:ok, connection} = Postgrex.start_link(options)
    connection
  end

  @doc """
  Runs `write` on `connection` in a transaction and keeps the transaction
  open until `release/2`. `result` holds what `write` gave.
  """
  def hold_open(connection, write) do
    test = self()

    task =
      Task.async(fn ->
        Postgrex.transaction(connection, fn transaction ->
          send(test, {:written, self(), write.(transaction)})

          receive do
            :commit -> :committed
            :rollback -> Postgrex.rollback(transaction, :rolled_back)
          end
        end)
      end)

    pid = task.pid
    assert_receive {:written, ^pid, result}, 5_000
    %{task: task, result: result}
  end

  @doc "Ends a transaction of `hold_open/2` with `:commit` or `:rollback`."
  def release(%{task: task}, :commit) do
    send(task.pid, :commit)
    assert {:ok, :committed} = Task.await(task)
  end

  def release(%{task: task}, :rollback) do
    send(task.pid, :rollback)
    assert {:error, :rolled_back} = Task.await(task)
  end

  @doc "Runs `fun.(connection, index)` on every connection at the same moment."
  def race(connections, fun) do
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
end
