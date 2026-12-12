defmodule Famichat.Chat.BlobsTest do
  @moduledoc """
  Blobs (ATT-01, ATT-02, ATT-04, RET-03) against the real database: each
  rule of the design model verification/blobs/tla/Blobs.tla has an example
  here, and `BlobsPropertyTest` runs random steps against the same rules.
  """
  use Famichat.DataCase, async: false

  import Famichat.MlsFixtures

  alias Ecto.Adapters.SQL.Sandbox

  alias Famichat.Chat.{
    Blob,
    Blobs,
    ConversationService,
    Membership,
    MessageService
  }

  alias Famichat.ChatFixtures

  @segment 1_048_592

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    stranger =
      ChatFixtures.user_fixture(%{family_id: ChatFixtures.family_fixture().id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id])

    {:ok, other} =
      ConversationService.create_group(ann.id, family.id, "H", [ben.id])

    %{
      ann: ann,
      ben: ben,
      cat: cat,
      stranger: stranger,
      group: group,
      other: other
    }
  end

  # A blob of `size` sealed bytes in `conversation`, with every segment
  # uploaded by the person's device. Gives the blob and its segments.
  defp upload(conversation, person, size) do
    device = sender_device(person.id)
    {:ok, blob} = Blobs.create(person.id, device, conversation.id, size)
    segments = segments(size)

    for {bytes, n} <- Enum.with_index(segments) do
      assert :ok = Blobs.put_segment(person.id, device, blob.id, n, bytes)
    end

    {blob, segments}
  end

  defp segments(size) do
    count = div(size + @segment - 1, @segment)

    for n <- 0..(count - 1),
        do: :crypto.strong_rand_bytes(min(@segment, size - n * @segment))
  end

  defp send_with(conversation, person, blob_ids),
    do: send_encrypted(conversation.id, person, fields: [blob_ids: blob_ids])

  defp kept?(blob), do: Repo.get(Blob, blob.id) != nil

  defp segment_rows(blob) do
    Repo.one(
      from s in "blob_segments",
        where: s.blob_id == type(^blob.id, :binary_id),
        select: count()
    )
  end

  @tag req: ["ATT-01", "ATT-02"]
  test "a member downloads each segment of a blob that a message names",
       %{ann: ann, ben: ben, group: group} do
    {blob, segments} = upload(group, ann, @segment + 50)
    assert {:ok, message} = send_with(group, ann, [blob.id])
    assert Repo.get!(Blob, blob.id).message_id == message.id

    for {bytes, n} <- Enum.with_index(segments), reader <- [ann, ben] do
      assert Blobs.segment(reader.id, blob.id, n) == {:ok, bytes}

      assert Blobs.segment(reader.id, blob.id, Integer.to_string(n)) ==
               {:ok, bytes}
    end

    assert Blobs.segment(ben.id, blob.id, 2) == {:error, :not_found}
  end

  @tag req: "ATT-02"
  test "nobody reads a blob before a message names it, not even its device (R8)",
       %{ann: ann, ben: ben, group: group} do
    {blob, _segments} = upload(group, ann, 100)

    for reader <- [ann, ben] do
      assert Blobs.segment(reader.id, blob.id, 0) == {:error, :not_found}
    end
  end

  @tag req: "ATT-02"
  test "a stranger, a person who joined later and a made-up id get not_found (R6, R7)",
       %{ann: ann, cat: cat, stranger: stranger, group: group} do
    {blob, _segments} = upload(group, ann, 100)
    {:ok, _message} = send_with(group, ann, [blob.id])
    {:ok, _member} = Membership.add(ann.id, group.id, cat.id)

    for {reader, id} <- [
          {stranger, blob.id},
          {cat, blob.id},
          {ann, Ecto.UUID.generate()},
          {ann, "not-a-uuid"}
        ] do
      assert Blobs.segment(reader.id, id, 0) == {:error, :not_found}
    end
  end

  @tag req: "ATT-02"
  test "a removed member no longer downloads", %{
    ann: ann,
    ben: ben,
    group: group
  } do
    {blob, _segments} = upload(group, ann, 100)
    {:ok, _message} = send_with(group, ann, [blob.id])
    assert {:ok, _} = Blobs.segment(ben.id, blob.id, 0)

    :ok = Membership.remove(ann.id, group.id, ben.id)
    assert Blobs.segment(ben.id, blob.id, 0) == {:error, :not_found}
  end

  @tag req: ["RET-03", "MSG-09"]
  test "unsend erases the blob and its segments in the same step",
       %{ann: ann, ben: ben, group: group} do
    {blob, _segments} = upload(group, ann, @segment + 1)
    {:ok, message} = send_with(group, ann, [blob.id])

    assert {:ok, _tombstone} =
             MessageService.unsend(ann.id, group.id, message.message_seq)

    refute kept?(blob)
    assert segment_rows(blob) == 0
    assert Blobs.segment(ben.id, blob.id, 0) == {:error, :not_found}
  end

  defp follow_with(conversation, person, blob_ids, target),
    do:
      send_encrypted(conversation.id, person,
        fields: [blob_ids: blob_ids, follows: target.client_message_id]
      )

  @tag req: ["ATT-10", "RET-03", "MSG-09"]
  test "a follow's blobs tie to its message, so unsend of the message erases them",
       %{ann: ann, ben: ben, group: group} do
    {:ok, message} = send_encrypted(group.id, ann)
    {display, [copy]} = upload(group, ann, 300)
    {file, _} = upload(group, ann, 900)
    {:ok, _} = follow_with(group, ann, [display.id], message)
    {:ok, last} = follow_with(group, ann, [file.id], message)

    # Tied to the message, not to the follows.
    assert Repo.get!(Blob, display.id).message_id == message.id
    assert Repo.get!(Blob, file.id).message_id == message.id
    assert Blobs.segment(ben.id, display.id, 0) == {:ok, copy}

    # 16 more pieces of the display copy tie to the message too (video
    # loop V7); a blob past them is refused: a message holds at most 18.
    for _ <- 1..16 do
      {piece, _} = upload(group, ann, 100)
      assert {:ok, _} = follow_with(group, ann, [piece.id], message)
      assert Repo.get!(Blob, piece.id).message_id == message.id
    end

    {extra, _} = upload(group, ann, 100)

    assert {:error, {:invalid, :blob_ids, :rejected}} =
             follow_with(group, ann, [extra.id], message)

    # Unsend of a follow leaves the photo; unsend of the message takes it all.
    assert {:ok, _} = MessageService.unsend(ann.id, group.id, last.message_seq)
    assert kept?(file)

    assert {:ok, _} =
             MessageService.unsend(ann.id, group.id, message.message_seq)

    refute kept?(display)
    refute kept?(file)
    assert segment_rows(file) == 0
  end

  @tag req: ["ATT-10", "ATT-01"]
  test "a follow ties only to a message of its own device, in its conversation",
       %{ann: ann, ben: ben, group: group, other: other} do
    {:ok, bens} = send_encrypted(group.id, ben)
    {:ok, elsewhere} = send_encrypted(other.id, ann)
    {blob, _} = upload(group, ann, 100)
    rejected = {:error, {:invalid, :blob_ids, :rejected}}

    for target <- [
          bens,
          elsewhere,
          %{client_message_id: Ecto.UUID.generate()}
        ],
        do: assert(follow_with(group, ann, [blob.id], target) == rejected)

    # A follow brings at least one blob.
    {:ok, message} = send_encrypted(group.id, ann)
    assert follow_with(group, ann, [], message) == rejected

    # Nothing was stored or tied; the blob is still loose (the sweep takes it).
    assert Repo.get!(Blob, blob.id).message_id == nil
    assert {:ok, _} = follow_with(group, ann, [blob.id], message)
  end

  @tag req: ["ATT-10", "ATT-04"]
  test "a follow of an unsent message is kept but ties nothing, so the sweep takes its blob",
       %{ann: ann, ben: ben, group: group} do
    {:ok, message} = send_encrypted(group.id, ann)
    {:ok, _} = MessageService.unsend(ann.id, group.id, message.message_seq)
    {blob, _} = upload(group, ann, 100)

    assert {:ok, _follow} = follow_with(group, ann, [blob.id], message)
    assert Repo.get!(Blob, blob.id).message_id == nil
    assert Blobs.segment(ben.id, blob.id, 0) == {:error, :not_found}
    assert Blobs.sweep(DateTime.add(DateTime.utc_now(), 25, :hour)) >= 1
    refute kept?(blob)
  end

  @tag req: ["RET-03", "CNV-11"]
  test "closing the group erases every blob of its log", %{
    ann: ann,
    ben: ben,
    group: group
  } do
    {a, _} = upload(group, ann, 100)
    {b, _} = upload(group, ben, 200)
    {:ok, _} = send_with(group, ann, [a.id])
    {:ok, _} = send_with(group, ben, [b.id])

    assert {:ok, _} = ConversationService.close_group(ann.id, group.id)
    refute kept?(a)
    refute kept?(b)
  end

  @tag req: "ATT-01"
  test "a message names only a blob of its own device and conversation, once (R13)",
       %{ann: ann, ben: ben, group: group, other: other} do
    {bens, _} = upload(group, ben, 100)
    {elsewhere, _} = upload(other, ann, 100)

    {:ok, partial} =
      Blobs.create(ann.id, sender_device(ann.id), group.id, @segment + 10)

    :ok =
      Blobs.put_segment(
        ann.id,
        sender_device(ann.id),
        partial.id,
        0,
        :crypto.strong_rand_bytes(@segment)
      )

    {mine, _} = upload(group, ann, 100)
    {:ok, _first} = send_with(group, ann, [mine.id])

    for ids <- [
          [bens.id],
          [elsewhere.id],
          [mine.id],
          [Ecto.UUID.generate()],
          ["x"]
        ] do
      assert {:error, {:invalid, :blob_ids, :rejected}} =
               send_with(group, ann, ids)
    end

    {two_a, _} = upload(group, ann, 100)
    {two_b, _} = upload(group, ann, 100)
    {two_c, _} = upload(group, ann, 100)

    # Three blobs, one blob twice, or a good blob with a bad one: refused,
    # and the good one is not tied either (one transaction).
    for ids <- [
          [two_a.id, two_b.id, two_c.id],
          [two_a.id, two_a.id],
          [two_a.id, bens.id],
          [two_a.id, mine.id]
        ] do
      assert {:error, {:invalid, :blob_ids, :rejected}} =
               send_with(group, ann, ids)
    end

    # A refused tie stores no message, and the blobs stay free.
    for blob <- [bens, elsewhere, partial, two_a, two_b, two_c] do
      assert Repo.get!(Blob, blob.id).message_id == nil
    end

    # A blob that is not complete yet can be named (video loop V3): its
    # device writes the rest after the tie.
    {:ok, message} = send_with(group, ann, [partial.id])
    assert Repo.get!(Blob, partial.id).message_id == message.id

    # A file and its display copy: two blobs, one message.
    {:ok, message} = send_with(group, ann, [two_a.id, two_b.id])

    for blob <- [two_a, two_b] do
      assert Repo.get!(Blob, blob.id).message_id == message.id
    end
  end

  @tag req: "ATT-01"
  test "a segment is written once, by its device, with the length its number allows, also after the tie",
       %{ann: ann, ben: ben, group: group} do
    device = sender_device(ann.id)
    {:ok, blob} = Blobs.create(ann.id, device, group.id, @segment + 10)
    first = :crypto.strong_rand_bytes(@segment)

    assert Blobs.put_segment(
             ann.id,
             device,
             blob.id,
             0,
             binary_part(first, 0, 10)
           ) ==
             {:error, :invalid}

    assert Blobs.put_segment(ann.id, device, blob.id, 2, <<0::80>>) ==
             {:error, :invalid}

    assert Blobs.put_segment(ann.id, device, blob.id, -1, <<0::80>>) ==
             {:error, :invalid}

    assert Blobs.put_segment(ann.id, device, blob.id, 0, first) == :ok
    assert Blobs.put_segment(ann.id, device, blob.id, "0", first) == :ok

    assert Blobs.put_segment(
             ann.id,
             device,
             blob.id,
             0,
             :crypto.strong_rand_bytes(@segment)
           ) ==
             {:error, :conflict}

    # Another person's device cannot write it.
    assert Blobs.put_segment(
             ben.id,
             sender_device(ben.id),
             blob.id,
             1,
             <<0::80>>
           ) ==
             {:error, :not_found}

    {:ok, _} = send_with(group, ann, [blob.id])

    # Tied before it is complete: the device writes the missing segment.
    # Another device still cannot, and written bytes stay fixed.
    assert Blobs.put_segment(
             ben.id,
             sender_device(ben.id),
             blob.id,
             1,
             <<1::80>>
           ) ==
             {:error, :not_found}

    assert Blobs.put_segment(ann.id, device, blob.id, 1, <<1::80>>) == :ok

    assert Blobs.put_segment(ann.id, device, blob.id, 1, <<2::80>>) ==
             {:error, :conflict}

    assert Blobs.put_segment(ann.id, device, blob.id, 1, <<1::80>>) == :ok
  end

  @tag req: ["ATT-01", "ATT-11"]
  test "a download waits for a segment that its device writes after the tie",
       %{ann: ann, ben: ben, group: group} do
    device = sender_device(ann.id)
    {:ok, blob} = Blobs.create(ann.id, device, group.id, @segment + 10)
    first = :crypto.strong_rand_bytes(@segment)
    :ok = Blobs.put_segment(ann.id, device, blob.id, 0, first)
    {:ok, _} = send_with(group, ann, [blob.id])

    assert Blobs.segment(ben.id, blob.id, 0) == {:ok, first}
    # Not written yet: a short wait ends in not_found (the client asks again).
    assert Blobs.segment(ben.id, blob.id, 1, 50) == {:error, :not_found}
    # No such segment: not_found at once, with no wait.
    assert Blobs.segment(ben.id, blob.id, 2) == {:error, :not_found}

    parent = self()

    reader =
      Task.async(fn ->
        Sandbox.allow(Famichat.Repo, parent, self())
        Blobs.segment(ben.id, blob.id, 1, 5_000)
      end)

    Process.sleep(100)
    :ok = Blobs.put_segment(ann.id, device, blob.id, 1, <<7::80>>)
    assert Task.await(reader) == {:ok, <<7::80>>}
  end

  @tag req: "ATT-01"
  test "the database refuses a changed segment, a segment the size does not allow, and any other change of a blob",
       %{ann: ann, group: group} do
    {blob, _} = upload(group, ann, 100)
    {:ok, _} = send_with(group, ann, [blob.id])
    {:ok, id} = Ecto.UUID.dump(blob.id)

    assert {:error, %Postgrex.Error{postgres: %{pg_code: "BLB01"}}} =
             Repo.transaction(fn ->
               Repo.rollback(
                 Repo.query(
                   "UPDATE blob_segments SET bytes = $2 WHERE blob_id = $1",
                   [id, <<0::800>>]
                 )
               )
             end)
             |> elem(1)

    assert {:error, %Postgrex.Error{postgres: %{pg_code: "BLB02"}}} =
             Repo.transaction(fn ->
               Repo.rollback(
                 Repo.query(
                   "INSERT INTO blob_segments (blob_id, n, bytes) VALUES ($1, 1, $2)",
                   [id, <<0::80>>]
                 )
               )
             end)
             |> elem(1)

    for sql <- [
          "UPDATE blobs SET size = size + 1 WHERE id = $1",
          "UPDATE blobs SET message_id = NULL WHERE id = $1"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{pg_code: "BLB03"}}} =
               Repo.transaction(fn -> Repo.rollback(Repo.query(sql, [id])) end)
               |> elem(1)
    end
  end

  @tag req: "ATT-08"
  test "the database refuses a 19th blob for one message, past the app check",
       %{ann: ann, group: group} do
    {a, _} = upload(group, ann, 100)
    {b, _} = upload(group, ann, 100)
    {c, _} = upload(group, ann, 100)
    {:ok, message} = send_with(group, ann, [a.id, b.id])
    {:ok, message_id} = Ecto.UUID.dump(message.id)
    {:ok, third} = Ecto.UUID.dump(c.id)

    for _ <- 1..16 do
      {piece, _} = upload(group, ann, 100)
      assert {:ok, _} = follow_with(group, ann, [piece.id], message)
    end

    assert {:error, %Postgrex.Error{postgres: %{pg_code: "BLB03"}}} =
             Repo.transaction(fn ->
               Repo.rollback(
                 Repo.query("UPDATE blobs SET message_id = $1 WHERE id = $2", [
                   message_id,
                   third
                 ])
               )
             end)
             |> elem(1)
  end

  @tag req: "ATT-04"
  test "sizes over the file limit and over the family limit are refused",
       %{ann: ann, ben: ben, group: group, stranger: stranger} do
    device = sender_device(ann.id)
    max = Blobs.max_size()

    assert {:error, {:too_large, ^max}} =
             Blobs.create(ann.id, device, group.id, max + 1)

    assert {:error, {:invalid, :size}} =
             Blobs.create(ann.id, device, group.id, 15)

    assert {:error, {:invalid, :size}} =
             Blobs.create(ann.id, device, group.id, "100")

    assert {:error, :not_found} =
             Blobs.create(
               stranger.id,
               sender_device(stranger.id),
               group.id,
               100
             )

    # The limits come from the list that the page's tests also read, not
    # from the code: a 5 GB file limit must fail here. The largest size is
    # that of a file of the limit: its padding (1/8) and a 16-byte tag for
    # each 1 MiB segment.
    limits =
      "../../../../verification/media/limits.json"
      |> Path.expand(__DIR__)
      |> File.read!()
      |> Jason.decode!()

    file = limits["movie_bytes"]
    padded = file + div(file, 8)
    assert max == padded + 16 * (div(padded, 1_048_576) + 1)

    # The largest size itself is taken, and so is a family's last byte.
    family = limits["family_bytes"]
    assert {:ok, _} = Blobs.create(ann.id, device, group.id, max)

    for _ <- 2..div(family, max)//1 do
      assert {:ok, _} =
               Blobs.create(ben.id, sender_device(ben.id), group.id, max)
    end

    assert {:error, {:over_limit, ^family}} =
             Blobs.create(ann.id, device, group.id, rem(family, max) + 1)

    assert {:ok, _} = Blobs.create(ann.id, device, group.id, rem(family, max))

    assert {:error, {:over_limit, ^family}} =
             Blobs.create(ann.id, device, group.id, 16)

    Repo.delete_all(Blob)

    Application.put_env(:famichat, Blobs, family_limit: 300)
    on_exit(fn -> Application.delete_env(:famichat, Blobs) end)

    assert {:ok, _} = Blobs.create(ann.id, device, group.id, 200)
    assert {:ok, _} = Blobs.create(ben.id, sender_device(ben.id), group.id, 100)

    assert {:error, {:over_limit, 300}} =
             Blobs.create(ann.id, device, group.id, 16)
  end

  @tag req: "ATT-04"
  test "the sweep deletes blobs that no message names, or that are still not complete, after 24 hours",
       %{ann: ann, group: group} do
    {loose, _} = upload(group, ann, 100)
    {tied, _} = upload(group, ann, 100)
    {:ok, _} = send_with(group, ann, [tied.id])
    # Tied before it was complete, and never completed.
    {:ok, stuck} =
      Blobs.create(ann.id, sender_device(ann.id), group.id, @segment + 10)

    :ok =
      Blobs.put_segment(
        ann.id,
        sender_device(ann.id),
        stuck.id,
        0,
        :crypto.strong_rand_bytes(@segment)
      )

    {:ok, message} = send_with(group, ann, [stuck.id])
    now = DateTime.utc_now()

    assert Blobs.sweep(DateTime.add(now, 23, :hour)) == 0
    assert kept?(loose) and kept?(stuck)

    assert Blobs.sweep(DateTime.add(now, 25, :hour)) == 2
    refute kept?(loose)
    refute kept?(stuck)
    assert segment_rows(loose) == 0
    assert segment_rows(stuck) == 0
    assert kept?(tied)
    # The message stays; its file is gone (the receiver shows it failed).
    assert Repo.get(Famichat.Chat.Message, message.id) != nil
  end
end
