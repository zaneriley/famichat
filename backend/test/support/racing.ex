defmodule Famichat.Racing do
  @moduledoc """
  Helpers for tests that race writes on real PostgreSQL connections, outside
  the Ecto sandbox. The sandbox gives every process of a test one connection
  and one transaction, so it can prove nothing about row locks. Here each
  racer is its own connection and its rows really commit; the test deletes
  them at the end.
  """
  import ExUnit.Assertions

  alias Famichat.Repo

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
