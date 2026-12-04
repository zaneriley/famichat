defmodule FamichatWeb.RemovalTest do
  @moduledoc """
  MEM-07: a removed person can no longer listen. Their channel closes when
  the removal commits, and no row from after the removal is pushed to them,
  also when its broadcast comes first. The design model is
  verification/membership/tla/Removal.tla; these tests check the code
  against its three rules.
  """
  use FamichatWeb.ChannelCase
  import Phoenix.ChannelTest
  import Ecto.Query, only: [from: 2]

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.{ConversationMember, ConversationService, Membership}
  alias Famichat.ChatFixtures
  alias Famichat.Repo
  alias FamichatWeb.MessageChannel

  @endpoint FamichatWeb.Endpoint

  setup do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for _ <- 1..3, do: ChatFixtures.user_fixture(%{family_id: family.id})

    {:ok, group} =
      ConversationService.create_group(ann.id, family.id, "G", [ben.id, cat.id])

    %{
      ann: ann,
      ben: ben,
      cat: cat,
      group: group,
      topic: "message:group:#{group.id}"
    }
  end

  defp listen(user, topic) do
    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    {:ok, socket} = connect_with_access_token(session.access_token)
    {:ok, _reply, socket} = subscribe_and_join(socket, MessageChannel, topic)
    Process.unlink(socket.channel_pid)
    socket
  end

  defp broadcast_row(topic, seq) do
    @endpoint.broadcast!(topic, "new_msg", %{
      "body" => "hi",
      "message_seq" => seq
    })
  end

  defp drop_member(group, user) do
    Repo.delete_all(
      from m in ConversationMember,
        where: m.conversation_id == ^group.id and m.user_id == ^user.id
    )
  end

  @tag req: "MEM-07"
  test "a removal closes the removed person's channel, with no new row",
       %{ann: ann, ben: ben, cat: cat, group: group, topic: topic} do
    ben_socket = listen(ben, topic)
    cat_socket = listen(cat, topic)
    ref = Process.monitor(ben_socket.channel_pid)

    :ok = Membership.remove(ann.id, group.id, ben.id)

    assert_push "removed", %{conversation_id: _}
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    assert Process.alive?(cat_socket.channel_pid)
  end

  @tag req: "MEM-07"
  test "leaving closes the person's own channel",
       %{ben: ben, group: group, topic: topic} do
    socket = listen(ben, topic)
    ref = Process.monitor(socket.channel_pid)

    :ok = Membership.leave(ben.id, group.id)

    assert_push "removed", _
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  @tag req: "MEM-07"
  test "a row that comes before the removal notice is not pushed",
       %{ben: ben, group: group, topic: topic} do
    socket = listen(ben, topic)
    ref = Process.monitor(socket.channel_pid)

    # The member row goes with no notice, as when the notice is late.
    drop_member(group, ben)
    broadcast_row(topic, 99)

    refute_push "new_msg", _
    assert_push "removed", _
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
  end

  @tag req: "MEM-07"
  test "a person added again gets no row from the time they were out",
       %{ann: ann, ben: ben, group: group, topic: topic} do
    :ok = Membership.remove(ann.id, group.id, ben.id)
    {:ok, member} = Membership.add(ann.id, group.id, ben.id)
    socket = listen(ben, topic)
    Process.monitor(socket.channel_pid)

    broadcast_row(topic, member.joined_seq - 1)
    refute_push "new_msg", _

    socket = listen(ben, topic)
    broadcast_row(topic, member.joined_seq + 1)
    assert_push "new_msg", %{"message_seq" => _}
    assert Process.alive?(socket.channel_pid)
  end

  @tag req: "MEM-07"
  test "a member's channel pushes rows as before",
       %{ann: ann, topic: topic} do
    socket = listen(ann, topic)
    broadcast_row(topic, 1)
    assert_push "new_msg", %{"message_seq" => 1}
    assert Process.alive?(socket.channel_pid)
  end

  @tag req: ["MEM-07", "MSG-09"]
  test "an erase notice is pushed only to a member who reads that seq",
       %{ben: ben, group: group, topic: topic} do
    listen(ben, topic)
    @endpoint.broadcast!(topic, "entry_erased", %{"message_seq" => 3})
    assert_push "entry_erased", %{"message_seq" => 3}

    drop_member(group, ben)
    @endpoint.broadcast!(topic, "entry_erased", %{"message_seq" => 4})
    refute_push "entry_erased", _
    assert_push "removed", _
  end
end
