defmodule Famichat.Chat.KeyPackagesConcurrencyTest do
  @moduledoc """
  A KeyPackage is given once, also when many claims run at the same moment.

  Like `Famichat.Chat.ConversationLogConcurrencyTest`, this test does not use
  the shared sandbox connection. Every claim runs on its own connection of the
  pool, and the rows are really committed and deleted at the end.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Famichat.MlsFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Accounts.{Community, User}
  alias Famichat.Chat.{Conversation, Family, KeyPackages}
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  @key_packages 5
  @claims 10

  setup do
    world = Sandbox.unboxed_run(Repo, &create_world/0)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> delete_world(world) end) end)
    {:ok, world}
  end

  @tag req: "DEV-07"
  test "simultaneous first uploads enroll just one device", world do
    test = self()

    clients =
      Sandbox.unboxed_run(Repo, fn ->
        user = Repo.get!(User, world.alice.user_id)
        revoke_device(world.alice.device_id)

        for _ <- 1..2 do
          id = device_fixture(user, enrolled: false)
          {%{device_id: id, user_id: user.id}, key_package(id)}
        end
      end)

    tasks =
      for {sender, package} <- clients do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(test, {:ready, self()})

            receive do
              :go -> KeyPackages.publish(sender, [package])
            end
          end)
        end)
      end

    for %{pid: pid} <- tasks, do: assert_receive({:ready, ^pid}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))

    assert [{:error, :approval_required}, {:ok, _}] =
             Enum.sort(Task.await_many(tasks, 15_000))
  end

  test "claims that race never get the same KeyPackage; the rest get the last-resort one",
       world do
    test = self()

    tasks =
      for _ <- 1..@claims do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(test, {:ready, self()})

            receive do
              :go ->
                KeyPackages.claim(world.conversation_id, world.alice, [
                  world.bob.device_id
                ])
            end
          end)
        end)
      end

    for task <- tasks do
      pid = task.pid
      assert_receive {:ready, ^pid}, 5_000
    end

    Enum.each(tasks, &send(&1.pid, :go))

    claimed =
      for {:ok, [claimed]} <- Task.await_many(tasks, 15_000), do: claimed

    assert length(claimed) == @claims

    {last_resort, single_use} = Enum.split_with(claimed, & &1.last_resort)

    assert single_use |> Enum.map(& &1.key_package) |> Enum.sort() ==
             Enum.sort(world.key_packages)

    assert length(last_resort) == @claims - @key_packages
    assert Enum.all?(last_resort, &(&1.key_package == world.last_resort))

    assert {:ok, %{available: 0, last_resort: true}} =
             Sandbox.unboxed_run(Repo, fn -> KeyPackages.supply(world.bob) end)
  end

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

    alice_client = %{user_id: alice.id, device_id: device_fixture(alice)}

    bob_client = %{
      user_id: bob.id,
      device_id: device_fixture(bob, enrolled: false)
    }

    key_packages =
      for _ <- 1..@key_packages, do: key_package(bob_client.device_id)

    last_resort = key_package(bob_client.device_id)
    {:ok, _supply} = KeyPackages.publish(bob_client, key_packages, last_resort)

    %{
      community_existed?: community_existed?,
      family_id: family.id,
      conversation_id: conversation.id,
      alice: alice_client,
      bob: bob_client,
      key_packages: key_packages,
      last_resort: last_resort
    }
  end

  defp delete_world(world) do
    Repo.delete_all(
      from c in Conversation, where: c.id == ^world.conversation_id
    )

    Repo.delete_all(
      from u in User, where: u.id in ^[world.alice.user_id, world.bob.user_id]
    )

    Repo.delete_all(from f in Family, where: f.id == ^world.family_id)

    unless world.community_existed? do
      Repo.delete_all(Community)
    end
  end
end
