defmodule Famichat.NotificationsTest do
  @moduledoc """
  NTF-02. Refine the Dispatch step of Attention.tla on PostgreSQL.

  One eligible append to one subscribed, offline device. Only this test
  owns a pending row. No subscription, delivery history or provider is
  added to the application. Workers use separate, committing connections.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Accounts.UserDevice
  alias Famichat.Chat.Membership
  alias Famichat.Chat.MessageService
  alias Famichat.Notifications
  alias Famichat.Racing
  alias Famichat.Repo

  @moduletag req: "NTF-02"

  setup do
    world = Racing.group_world()
    device = Map.fetch!(world.devices, world.ben_id)
    {:ok, seq} = Racing.send_message(Racing.connect(), world, world.ann_id)

    target = %{
      chat: world.group_id,
      person: world.ben_id,
      device: device,
      seq: seq,
      opted_in: true,
      online_here: false,
      expires_at: DateTime.add(DateTime.utc_now(), 600)
    }

    # A temporary table would be invisible to the other connections.
    outside(fn ->
      Repo.query!("""
      CREATE UNLOGGED TABLE test_pending_alerts (
        chat uuid, seq bigint, person uuid, device text,
        PRIMARY KEY (chat, seq, person, device)
      )
      """)
    end)

    on_exit(fn ->
      outside(fn -> Repo.query!("DROP TABLE test_pending_alerts") end)
    end)

    outside(fn ->
      {1, _} =
        Repo.update_all(from(d in UserDevice, where: d.device_id == ^device),
          set: [refresh_token_hash: :crypto.strong_rand_bytes(32)]
        )

      {1, _} = Repo.insert_all("test_pending_alerts", [key(target)])
    end)

    %{target: target, admin: world.ann_id}
  end

  test "one worker can dispatch, even when four take the same job", %{
    target: target
  } do
    results =
      1..4 |> Task.async_stream(fn _ -> claim(target) end) |> Enum.to_list()

    device = target.device

    assert Enum.frequencies(results) == %{
             {:ok, {:handoff, device}} => 1,
             {:ok, :silent} => 3
           }

    assert :silent = claim(target)
  end

  test "a rollback before handoff leaves the claim available", %{target: target} do
    assert {:error, :interrupted} =
             outside(fn ->
               Notifications.claim(fn ->
                 ^target = take(target)
                 Repo.rollback(:interrupted)
               end)
             end)

    assert {:handoff, device} = claim(target)
    assert device == target.device
  end

  test "a nested transaction cannot authorize an uncommitted handoff", %{
    target: t
  } do
    assert {:ok, {:error, :nested_transaction}} =
             outside(fn ->
               Repo.transaction(fn ->
                 Notifications.claim(fn -> take(t) end)
               end)
             end)

    assert {:handoff, _} = claim(t)
  end

  for change <- [:opt_out, :online, :expired] do
    test "a pending alert is consumed on #{change}", %{target: t} do
      changed =
        case unquote(change) do
          :opt_out -> %{t | opted_in: false}
          :online -> %{t | online_here: true}
          :expired -> %{t | expires_at: DateTime.add(DateTime.utc_now(), -1)}
        end

      assert :silent = claim(changed)
      assert :silent = claim(t)
    end
  end

  test "changing the device or person cannot take the claim", %{
    target: target,
    admin: admin
  } do
    assert :silent = claim(%{target | device: Ecto.UUID.generate()})
    assert :silent = claim(%{target | person: admin})
    assert {:handoff, _} = claim(target)
  end

  @tag req: ["NTF-02", "NTF-03"]
  test "a mute committed while taking the row cancels the attempt permanently",
       %{target: t} do
    parent = self()

    worker =
      Task.async(fn ->
        outside(fn ->
          Notifications.claim(fn ->
            ^t = take(t)
            send(parent, :taken)

            receive do
              :continue -> t
            after
              5_000 -> Repo.rollback(:timeout)
            end
          end)
        end)
      end)

    assert_receive :taken, 5_000
    assert {:ok, _} = settings(t, DateTime.add(DateTime.utc_now(), 600))
    send(worker.pid, :continue)
    assert {:ok, :silent} = Task.await(worker)
    assert {:ok, _} = settings(t, nil)
    assert :silent = claim(t)
  end

  test "trust expires while a pending alert waits for an unmute", %{target: t} do
    assert {:ok, _} = settings(t, DateTime.add(DateTime.utc_now(), 600))

    {:ok, worker} =
      outside(fn ->
        until = DateTime.add(DateTime.utc_now(), 1)

        {1, _} =
          Repo.update_all(
            from(d in UserDevice, where: d.device_id == ^t.device),
            set: [trusted_until: until]
          )

        Repo.transaction(fn ->
          assert {:ok, _} =
                   Membership.update_settings(t.person, t.chat, %{
                     muted_until: nil
                   })

          worker = Task.async(fn -> claim(t) end)
          wait_for_claim_lock(until)
          delay = DateTime.diff(until, DateTime.utc_now(), :millisecond)
          assert delay > 0
          Process.send_after(self(), :expired, delay + 1)
          assert_receive :expired, 2_000
          worker
        end)
      end)

    assert :silent = Task.await(worker)
    assert :silent = claim(t)
  end

  defp wait_for_claim_lock(until) do
    sql = """
    SELECT EXISTS (
      SELECT FROM pg_stat_activity
      WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid))
    )
    """

    if Repo.query!(sql).rows == [[false]] do
      assert DateTime.before?(DateTime.utc_now(), until)
      wait_for_claim_lock(until)
    end
  end

  test "unsend before dispatch cancels the pending alert", %{
    target: t,
    admin: admin
  } do
    assert {:ok, _} =
             outside(fn -> MessageService.unsend(admin, t.chat, t.seq) end)

    assert :silent = claim(t)
  end

  test "a device never gets an alert for its person's own message", %{target: t} do
    world = %{group_id: t.chat, devices: %{t.person => t.device}}
    {:ok, seq} = Racing.send_message(Racing.connect(), world, t.person)
    own = %{t | seq: seq}
    outside(fn -> Repo.insert_all("test_pending_alerts", [key(own)]) end)
    assert :silent = claim(own)
  end

  test "leaving and rejoining cannot reopen an old entry", %{
    target: t,
    admin: admin
  } do
    outside(fn ->
      assert :ok = Membership.remove(admin, t.chat, t.person)
      assert {:ok, _} = Membership.add(admin, t.chat, t.person)
    end)

    assert :silent = claim(t)
  end

  test "a revoked device loses its pending alert", %{target: t} do
    outside(fn ->
      {1, _} =
        Repo.update_all(from(d in UserDevice, where: d.device_id == ^t.device),
          set: [revoked_at: DateTime.utc_now()]
        )
    end)

    assert :silent = claim(t)
  end

  defp outside(fun), do: Sandbox.unboxed_run(Repo, fun)

  defp settings(t, until) do
    outside(fn ->
      Membership.update_settings(t.person, t.chat, %{muted_until: until})
    end)
  end

  defp key(t) do
    %{
      chat: Ecto.UUID.dump!(t.chat),
      seq: t.seq,
      person: Ecto.UUID.dump!(t.person),
      device: t.device
    }
  end

  defp claim(t) do
    {:ok, decision} = outside(fn -> Notifications.claim(fn -> take(t) end) end)
    decision
  end

  defp take(t) do
    pending = from(p in "test_pending_alerts", where: ^Map.to_list(key(t)))

    case Repo.delete_all(pending) do
      {1, _} -> t
      {0, _} -> nil
    end
  end
end
