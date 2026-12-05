defmodule Famichat.Chat.SettingsConcurrencyTest do
  @moduledoc """
  My settings (CNV-06) under real concurrency, outside the Ecto sandbox
  (`Famichat.Racing`).

    * A settings change does not take the conversation row lock, so it does
      not wait for a send in progress.
    * A mute and a send that race end as one order or the other: the send
      unarchives only a member whose mute was not committed before it.
  """
  use ExUnit.Case, async: false

  import Ecto.Query
  import Famichat.Racing

  alias Ecto.Adapters.SQL.Sandbox
  alias Famichat.Repo

  setup do
    {:ok, group_world()}
  end

  @tag req: "CNV-06"
  test "a settings change does not wait for a send in progress", world do
    sender = connect()
    setter = connect()

    held = hold_open(sender, &send_message(&1, world, world.ann_id))
    assert {:ok, _} = held.result

    racing =
      Task.async(fn ->
        change(setter, world.ben_id, world, "pinned = true")
      end)

    assert {:ok, {:ok, _}} = Task.yield(racing, 2_000),
           "the settings change waited for the send"

    release(held, :commit)
    assert %{pinned: true} = member(world, world.ben_id)
  end

  @tag req: ["CNV-08", "CNV-09"]
  test "a send that waits for a mute does not unarchive", world do
    {:ok, _} = change(connect(), world.ben_id, world, "archived = true")
    muter = connect()
    sender = connect()

    held = hold_open(muter, &mute(&1, world.ben_id, world))

    racing = Task.async(fn -> send_message(sender, world, world.ann_id) end)
    refute Task.yield(racing, 300), "the send did not wait for the member row"

    release(held, :commit)
    assert {:ok, _} = Task.await(racing)
    assert %{archived: true} = member(world, world.ben_id)
  end

  @tag req: ["CNV-08", "CNV-09"]
  test "a mute that waits for a send comes after the unarchive", world do
    {:ok, _} = change(connect(), world.ben_id, world, "archived = true")
    muter = connect()
    sender = connect()

    held = hold_open(sender, &send_message(&1, world, world.ann_id))
    assert {:ok, _} = held.result

    racing = Task.async(fn -> mute(muter, world.ben_id, world) end)
    refute Task.yield(racing, 300), "the mute did not wait for the member row"

    release(held, :commit)
    assert {:ok, _} = Task.await(racing)

    assert %{archived: false, muted_until: %DateTime{}} =
             member(world, world.ben_id)
  end

  # -- Writes on one connection ----------------------------------------------

  defp mute(connection, user_id, world) do
    change(
      connection,
      user_id,
      world,
      "muted_until = now() + interval '1 hour'"
    )
  end

  # Changes a person's own member row, as that person.
  defp change(connection, user_id, world, set) do
    Postgrex.transaction(connection, fn transaction ->
      Postgrex.query!(
        transaction,
        "SELECT set_config('famichat.actor', $1, true)",
        [user_id]
      )

      Postgrex.query!(
        transaction,
        "UPDATE conversation_members SET #{set} WHERE conversation_id = $1 AND user_id = $2",
        [Ecto.UUID.dump!(world.group_id), Ecto.UUID.dump!(user_id)]
      )
    end)
  end

  defp member(world, user_id) do
    Sandbox.unboxed_run(Repo, fn ->
      Repo.one!(
        from m in "conversation_members",
          where:
            m.conversation_id == type(^world.group_id, Ecto.UUID) and
              m.user_id == type(^user_id, Ecto.UUID),
          select: %{
            archived: m.archived,
            pinned: m.pinned,
            muted_until: type(m.muted_until, :utc_datetime_usec)
          }
      )
    end)
  end
end
