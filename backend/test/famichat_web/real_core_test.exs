defmodule FamichatWeb.RealCoreTest do
  @moduledoc """
  Real client cores (`famichat_mls_core`) against the real server, through
  the HTTP API, as the browser will use them (`Famichat.CoreHost`).

  Each test checks what people see on each device, and that the server holds
  no text of any message.
  """
  use FamichatWeb.ConnCase, async: false

  import Ecto.Query

  alias Famichat.Auth.Sessions

  alias Famichat.Chat.{
    Blob,
    Blobs,
    ConversationLog,
    Message,
    MessageRateLimiter,
    MessageService
  }

  alias Famichat.ChatFixtures
  alias Famichat.CoreHost
  alias Famichat.Repo

  setup do
    MessageRateLimiter.reset_for_test()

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

    %{conversation: conversation, alice: alice, bob: bob}
  end

  for restart <- [false, true] do
    @restart restart
    mode = if restart, do: "(restart after each step)", else: "(kept in memory)"

    @tag req: "DEV-03"
    test "#{mode} two devices make a group and read each other's messages",
         %{conversation: c, alice: alice, bob: bob} do
      {host, phone} =
        CoreHost.new(c.id, restart: @restart) |> CoreHost.add_device(alice)

      {host, laptop} = CoreHost.add_device(host, bob)

      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()
      {host, _} = CoreHost.send_text(host, phone, "hello from the phone")
      host = CoreHost.settle(host)
      {host, _} = CoreHost.send_text(host, laptop, "hello from the laptop")
      host = CoreHost.settle(host)

      assert [{_, ^phone, "hello from the phone"}] =
               CoreHost.shown(host, laptop)

      assert [{_, ^laptop, "hello from the laptop"}] =
               CoreHost.shown(host, phone)

      assert [_] = CoreHost.sent(host, phone)
      assert [_] = CoreHost.sent(host, laptop)
      assert CoreHost.stopped(host, phone) == nil
      assert CoreHost.stopped(host, laptop) == nil

      assert kinds(c) == [
               {1, :commit, 0},
               {2, :application, 1},
               {3, :application, 1}
             ]

      refute_text_on_server(c, ["hello from the phone", "hello from the laptop"])
    end

    @tag req: ["ATT-01", "ATT-08", "ATT-09"]
    test "#{mode} a file goes in a message: the post names its blob and its display copy's, the other device gets both",
         %{conversation: c, alice: alice, bob: bob} do
      {host, phone} =
        CoreHost.new(c.id, restart: @restart) |> CoreHost.add_device(alice)

      {host, laptop} = CoreHost.add_device(host, bob)
      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()

      # The sealed bytes, as the device uploads them (seal.rs makes them in
      # the browser; here any bytes do: the server never opens them).
      sealed = :crypto.strong_rand_bytes(100)
      {:ok, blob} = Blobs.create(alice.id, phone, c.id, byte_size(sealed))
      :ok = Blobs.put_segment(alice.id, phone, blob.id, 0, sealed)
      copy = :crypto.strong_rand_bytes(60)
      {:ok, display} = Blobs.create(alice.id, phone, c.id, byte_size(copy))
      :ok = Blobs.put_segment(alice.id, phone, display.id, 0, copy)

      attachment = %{
        "blob" => blob.id,
        "key" => Base.encode64(:crypto.strong_rand_bytes(32)),
        "sha256" => Base.encode64(:crypto.hash(:sha256, sealed)),
        "size" => 84,
        "mime" => "image/jpeg",
        "name" => "cat.jpg",
        "width" => 640,
        "height" => 480,
        "duration_ms" => 0,
        "preview" => Base.encode64("tiny"),
        "inline" => "",
        "display" => %{
          "blob" => display.id,
          "key" => Base.encode64(:crypto.strong_rand_bytes(32)),
          "sha256" => Base.encode64(:crypto.hash(:sha256, copy)),
          "size" => 44,
          "mime" => "image/jpeg",
          "width" => 320,
          "height" => 240,
          "packing" => "lepton"
        },
        "packing" => "lepton",
        "caption" => "our cat"
      }

      {host, _} = CoreHost.send_attachment(host, phone, attachment)
      host = CoreHost.settle(host)

      assert [{seq, ^phone, "our cat"}] = CoreHost.shown(host, laptop)
      assert [{^seq, ^phone, ^attachment}] = CoreHost.attachments(host, laptop)
      assert [_] = CoreHost.sent(host, phone)

      # The server tied the blob to the message, and bob may download it.
      message = Repo.get_by!(Message, conversation_id: c.id, message_seq: seq)
      assert Repo.get!(Blob, blob.id).message_id == message.id
      assert Repo.get!(Blob, display.id).message_id == message.id
      assert Blobs.segment(bob.id, blob.id, 0) == {:ok, sealed}
      assert Blobs.segment(bob.id, display.id, 0) == {:ok, copy}

      refute_text_on_server(c, ["our cat", "cat.jpg"])
    end

    @tag req: ["ATT-10", "ATT-11"]
    test "#{mode} a photo's message goes with an inline copy; the display copy and the file follow in their own entries",
         %{conversation: c, alice: alice, bob: bob} do
      {host, phone} =
        CoreHost.new(c.id, restart: @restart) |> CoreHost.add_device(alice)

      {host, laptop} = CoreHost.add_device(host, bob)
      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()

      attachment = %{
        "blob" => nil,
        "key" => nil,
        "sha256" => nil,
        "size" => nil,
        "packing" => nil,
        "mime" => "image/jpeg",
        "name" => "cat.jpg",
        "width" => 640,
        "height" => 480,
        "duration_ms" => 0,
        "preview" => Base.encode64("tiny"),
        "inline" =>
          Base.encode64(
            <<0xFF, 0xD8, 0xFF, 0xE0>> <> :crypto.strong_rand_bytes(2000)
          ),
        "display" => nil,
        "caption" => "our cat"
      }

      {host, target} = CoreHost.send_attachment(host, phone, attachment)
      host = CoreHost.settle(host)

      # The display copy, uploaded after the message went.
      copy = :crypto.strong_rand_bytes(60)
      {:ok, display} = Blobs.create(alice.id, phone, c.id, byte_size(copy))
      :ok = Blobs.put_segment(alice.id, phone, display.id, 0, copy)

      with_display = %{
        "target" => target,
        "display" => %{
          "blob" => display.id,
          "key" => Base.encode64(:crypto.strong_rand_bytes(32)),
          "sha256" => Base.encode64(:crypto.hash(:sha256, copy)),
          "size" => 44,
          "mime" => "image/jpeg",
          "width" => 320,
          "height" => 240,
          "packing" => nil
        },
        "file" => nil
      }

      {host, _} = CoreHost.send_follow(host, phone, with_display)
      host = CoreHost.settle(host)

      # Then the full file.
      sealed = :crypto.strong_rand_bytes(100)
      {:ok, blob} = Blobs.create(alice.id, phone, c.id, byte_size(sealed))
      :ok = Blobs.put_segment(alice.id, phone, blob.id, 0, sealed)

      with_file = %{
        "target" => target,
        "display" => nil,
        "file" => %{
          "blob" => blob.id,
          "key" => Base.encode64(:crypto.strong_rand_bytes(32)),
          "sha256" => Base.encode64(:crypto.hash(:sha256, sealed)),
          "size" => 84,
          "packing" => "lepton"
        }
      }

      {host, _} = CoreHost.send_follow(host, phone, with_file)
      host = CoreHost.settle(host)

      assert [
               {first, ^phone, ^attachment},
               {second, ^phone, ^with_display},
               {third, ^phone, ^with_file}
             ] = CoreHost.attachments(host, laptop)

      assert first < second and second < third
      assert [_, _, _] = CoreHost.sent(host, phone)

      # The follows name their message, so both blobs tie to it.
      message = Repo.get_by!(Message, conversation_id: c.id, message_seq: first)

      for id <- [display.id, blob.id],
          do: assert(Repo.get!(Blob, id).message_id == message.id)

      assert Blobs.segment(bob.id, blob.id, 0) == {:ok, sealed}
      refute_text_on_server(c, ["our cat", "cat.jpg"])

      # Unsend of the photo takes the display copy and the file too.
      {:ok, _} = MessageService.unsend(alice.id, c.id, first)
      assert Repo.get(Blob, display.id) == nil
      assert Repo.get(Blob, blob.id) == nil
    end

    @tag req: "MEM-09"
    test "#{mode} a revoked device leaves the group, and a new device joins it",
         %{conversation: c, alice: alice, bob: bob} do
      {host, phone} =
        CoreHost.new(c.id, restart: @restart) |> CoreHost.add_device(alice)

      {host, laptop} = CoreHost.add_device(host, bob)
      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()
      {host, _} = CoreHost.send_text(host, phone, "before")
      host = CoreHost.settle(host)

      {:ok, :revoked} = Sessions.revoke_device(bob.id, laptop)
      host = CoreHost.drop_device(host, laptop)
      {host, tablet} = CoreHost.add_device(host, bob)

      {host, _} = CoreHost.send_text(host, phone, "after")
      host = CoreHost.settle(host)

      # The phone closed both gaps: the laptop is out, the tablet is in. The
      # tablet sees only what was sent after it joined (MEM-06).
      assert [{_, ^phone, "after"}] = CoreHost.shown(host, tablet)
      assert CoreHost.stopped(host, phone) == nil

      {:ok, state} = ConversationLog.state(c.id, alice.id)

      assert Enum.map(state.roster, & &1.device_id) |> Enum.sort() ==
               Enum.sort([phone, tablet])

      refute_text_on_server(c, ["before", "after"])
    end

    @tag req: "MEM-09"
    test "#{mode} a group whose devices are all revoked starts again on new devices",
         %{conversation: c, alice: alice, bob: bob} do
      {host, phone} =
        CoreHost.new(c.id, restart: @restart) |> CoreHost.add_device(alice)

      {host, laptop} = CoreHost.add_device(host, bob)
      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()
      {host, _} = CoreHost.send_text(host, phone, "old group")
      host = CoreHost.settle(host)

      for {user, device} <- [{alice, phone}, {bob, laptop}] do
        {:ok, :revoked} = Sessions.revoke_device(user.id, device)
      end

      host = host |> CoreHost.drop_device(phone) |> CoreHost.drop_device(laptop)
      {:ok, %{group_orphaned: true}} = ConversationLog.state(c.id, alice.id)

      {host, new_phone} = CoreHost.add_device(host, alice)
      {host, new_laptop} = CoreHost.add_device(host, bob)

      # The new phone reads the roster, sees the orphaned group, and starts it
      # again; the new laptop joins the new group.
      host =
        host
        |> CoreHost.step(new_phone, %{"type" => "retry"})
        |> CoreHost.settle()

      {host, _} = CoreHost.send_text(host, new_laptop, "new group")
      host = CoreHost.settle(host)

      assert [{_, ^new_laptop, "new group"}] = CoreHost.shown(host, new_phone)
      assert CoreHost.shown(host, new_laptop) == []
      assert CoreHost.stopped(host, new_phone) == nil
      assert CoreHost.stopped(host, new_laptop) == nil
      {:ok, %{group_orphaned: false}} = ConversationLog.state(c.id, alice.id)

      # Two first commits in the log: the old group's and the new one's.
      assert Enum.count(kinds(c), &match?({_, :commit, 0}, &1)) == 2
      refute_text_on_server(c, ["old group", "new group"])
    end
  end

  defp kinds(conversation) do
    Repo.all(
      from m in Message,
        where: m.conversation_id == ^conversation.id,
        order_by: m.message_seq,
        select: {m.message_seq, m.kind, m.epoch}
    )
  end

  # The server holds the bytes of each row; none of them holds the text.
  defp refute_text_on_server(conversation, texts) do
    rows =
      Repo.all(
        from m in Message,
          where: m.conversation_id == ^conversation.id,
          select: {m.kind, m.content, m.ciphertext}
      )

    for {kind, content, ciphertext} <- rows, text <- texts do
      assert kind in [:application, :commit, :system]
      assert content in [nil, ""]
      refute :binary.match(ciphertext || "", text) != :nomatch
    end
  end
end
