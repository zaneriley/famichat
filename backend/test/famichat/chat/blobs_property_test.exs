defmodule Famichat.Chat.BlobsPropertyTest do
  @moduledoc """
  Random steps against the real server, judged by the rules of the design
  model verification/blobs/tla/Blobs.tla (ATT-01, ATT-02, ATT-04, RET-03).

  Two people send in a group, a third is added and removed, messages are
  unsent, the clock moves past the 24-hour sweep, and everyone tries to
  download every blob after every step. The model says who may read what;
  the server must answer exactly that. After every step an audit query
  checks the database: no blob outlives its entry, and every blob that a
  live entry names is still there.
  """
  use Famichat.DataCase, async: false
  use ExUnitProperties

  import Famichat.MlsFixtures

  alias Famichat.Chat.{
    Blob,
    Blobs,
    ConversationMember,
    ConversationService,
    Membership,
    MessageService
  }

  alias Famichat.ChatFixtures

  defp step do
    one_of([
      tuple({constant(:create), member_of([:ann, :ben])}),
      tuple({constant(:send), member_of([:ann, :ben]), integer(0..5)}),
      tuple(
        {constant(:send2), member_of([:ann, :ben]), integer(0..5),
         integer(0..5)}
      ),
      tuple({constant(:unsend), integer(0..5)}),
      constant(:add_cat),
      constant(:remove_cat),
      tuple({constant(:sweep), member_of([1, 25])})
    ])
  end

  @tag req: ["ATT-01", "ATT-02", "ATT-04", "RET-03"]
  property "the server keeps and serves blobs exactly as the model says" do
    check all(
            steps <- list_of(step(), min_length: 1, max_length: 14),
            max_runs: 60
          ) do
      world = world()
      model = %{blobs: [], sent: [], cat: false, hours: 0}

      Enum.reduce(steps, model, fn step, model ->
        model = run(step, world, model)
        judge(world, model)
        audit()
        model
      end)
    end
  end

  defp world do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    %{people: %{ann: ann, ben: ben, cat: cat}, group: group}
  end

  # -- steps: do it on the server, and in the model --------------------------

  defp run({:create, who}, world, model) do
    person = world.people[who]
    device = sender_device(person.id)
    {:ok, blob} = Blobs.create(person.id, device, world.group.id, 100)
    bytes = :crypto.strong_rand_bytes(100)
    :ok = Blobs.put_segment(person.id, device, blob.id, 0, bytes)
    # Every blob is made at the real time now; the sweep's clock runs ahead
    # of it by `hours`.
    entry = %{id: blob.id, owner: who, bytes: bytes, entry: nil, gone: false}
    %{model | blobs: model.blobs ++ [entry]}
  end

  # Send a message that names blob number `i` (any blob, anyone's: the
  # server must refuse what the model refuses), or none when there is no
  # such blob.
  defp run({:send, who, i}, world, model) do
    blob = Enum.at(model.blobs, i)
    send_blobs(who, if(blob, do: [blob], else: []), world, model)
  end

  # A file and its display copy: two blobs in one message (the same blob
  # twice must be refused).
  defp run({:send2, who, i, j}, world, model) do
    case {Enum.at(model.blobs, i), Enum.at(model.blobs, j)} do
      {nil, _} -> model
      {_, nil} -> model
      {a, b} -> send_blobs(who, [a, b], world, model)
    end
  end

  defp run({:unsend, i}, world, model) do
    case Enum.at(model.sent, i) do
      %{live: true} = message ->
        person = world.people[message.by]
        {:ok, _} = MessageService.unsend(person.id, world.group.id, message.seq)

        sent =
          Enum.map(
            model.sent,
            &if(&1.id == message.id, do: %{&1 | live: false}, else: &1)
          )

        blobs =
          Enum.map(
            model.blobs,
            &if(&1.entry == message.id, do: %{&1 | gone: true}, else: &1)
          )

        %{model | sent: sent, blobs: blobs}

      _ ->
        model
    end
  end

  defp run(:add_cat, world, %{cat: false} = model) do
    {:ok, _} =
      Membership.add(world.people.ann.id, world.group.id, world.people.cat.id)

    joined =
      Repo.one!(
        from m in ConversationMember,
          where:
            m.conversation_id == ^world.group.id and
              m.user_id == ^world.people.cat.id,
          select: m.joined_seq
      )

    Map.merge(model, %{cat: true, cat_joined: joined})
  end

  defp run(:remove_cat, world, %{cat: true} = model) do
    :ok =
      Membership.remove(
        world.people.ann.id,
        world.group.id,
        world.people.cat.id
      )

    %{model | cat: false}
  end

  defp run({:sweep, hours}, _world, model) do
    hours = model.hours + hours
    Blobs.sweep(DateTime.add(DateTime.utc_now(), hours, :hour))

    blobs =
      Enum.map(model.blobs, fn b ->
        if b.entry == nil and hours > 24, do: %{b | gone: true}, else: b
      end)

    %{model | blobs: blobs, hours: hours}
  end

  defp run(_step, _world, model), do: model

  defp send_blobs(who, blobs, world, model) do
    ids = Enum.map(blobs, & &1.id)

    result =
      send_encrypted(world.group.id, world.people[who], fields: [blob_ids: ids])

    may_tie = may_tie?(who, blobs)
    info = inspect(Enum.map(blobs, &step_info(who, &1)))

    case result do
      {:ok, message} ->
        assert may_tie, "the server tied a blob that the model refuses: #{info}"
        record_sent(model, who, message, ids)

      {:error, {:invalid, :blob_ids, :rejected}} ->
        refute may_tie,
               "the server refused a tie that the model allows: #{info}"

        model
    end
  end

  # The model: each blob once, the sender's own, untied and kept.
  defp may_tie?(who, blobs) do
    ids = Enum.map(blobs, & &1.id)

    Enum.uniq(ids) == ids and
      Enum.all?(blobs, &(&1.owner == who and &1.entry == nil and not &1.gone))
  end

  defp record_sent(model, who, message, ids) do
    sent =
      model.sent ++
        [%{id: message.id, seq: message.message_seq, by: who, live: true}]

    blobs =
      Enum.reduce(ids, model.blobs, fn id, acc ->
        set_blob(acc, id, &%{&1 | entry: message.id})
      end)

    %{model | sent: sent, blobs: blobs}
  end

  defp step_info(who, blob),
    do: {who, blob && Map.take(blob, [:owner, :entry, :gone])}

  defp set_blob(blobs, id, fun),
    do: Enum.map(blobs, &if(&1.id == id, do: fun.(&1), else: &1))

  # -- the judge ---------------------------------------------------------------

  # MayRead of the model: tied to a live entry, read by a member who joined
  # at or before it.
  defp may_read?(model, who, blob) do
    message = blob.entry && Enum.find(model.sent, &(&1.id == blob.entry))

    message != nil and message.live and not blob.gone and
      (who in [:ann, :ben] or (model.cat and model.cat_joined <= message.seq))
  end

  defp judge(world, model) do
    judge_reads(world, model)
    judge_kept(world, model)
  end

  defp judge_reads(world, model) do
    for blob <- model.blobs, who <- [:ann, :ben, :cat] do
      expected =
        if may_read?(model, who, blob),
          do: {:ok, blob.bytes},
          else: {:error, :not_found}

      assert Blobs.segment(world.people[who].id, blob.id, 0) == expected,
             "#{who} reading #{inspect(Map.take(blob, [:owner, :entry, :gone]))}"
    end
  end

  defp judge_kept(world, model) do
    kept = for b <- model.blobs, not b.gone, do: b.id

    stored =
      Repo.all(
        from b in Blob,
          where: b.conversation_id == ^world.group.id,
          select: b.id
      )

    assert Enum.sort(kept) == Enum.sort(stored)
  end

  # RET-03 in the database itself.
  defp audit do
    assert Repo.query!("""
           SELECT count(*) FROM blobs b JOIN messages m ON m.id = b.message_id
           WHERE m.kind <> 'application'
           """).rows == [[0]]

    assert Repo.query!("""
           SELECT count(*) FROM blob_segments s
           LEFT JOIN blobs b ON b.id = s.blob_id WHERE b.id IS NULL
           """).rows == [[0]]
  end
end
