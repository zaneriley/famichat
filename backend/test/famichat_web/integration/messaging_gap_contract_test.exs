defmodule FamichatWeb.MessagingGapContractTest do
  use FamichatWeb.ChannelCase, async: false

  import Phoenix.ConnTest,
    only: [build_conn: 0, get: 2, json_response: 2, post: 3]

  import Plug.Conn, only: [put_req_header: 3]

  alias Famichat.Auth.Sessions
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias FamichatWeb.MessageChannel

  @endpoint FamichatWeb.Endpoint

  setup do
    previous_trap_exit = Process.flag(:trap_exit, true)

    on_exit(fn ->
      Process.flag(:trap_exit, previous_trap_exit)
    end)

    family = ChatFixtures.family_fixture()

    sender =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "gap_sender_#{System.unique_integer([:positive])}"
      })

    receiver =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "gap_receiver_#{System.unique_integer([:positive])}"
      })

    conversation =
      ChatFixtures.conversation_fixture(%{
        family_id: family.id,
        conversation_type: :direct,
        user1: sender,
        user2: receiver
      })

    {:ok, sender_session} = start_session(sender, "sender")
    {:ok, receiver_session} = start_session(receiver, "receiver")
    MlsFixtures.enrol_device(sender_session.device_id)
    MlsFixtures.start_group!(conversation.id, sender)

    {:ok,
     %{
       sender_conn: authed_conn(sender_session.access_token),
       receiver_conn: authed_conn(receiver_session.access_token),
       receiver_token: receiver_session.access_token,
       conversation: conversation,
       topic: "message:direct:#{conversation.id}"
     }}
  end

  test "late joiner can recover the first missed message via read API and continue live",
       %{
         sender_conn: sender_conn,
         receiver_conn: receiver_conn,
         receiver_token: receiver_token,
         conversation: conversation,
         topic: topic
       } do
    first_response = send_broadcast(sender_conn, conversation.id)
    first_id = first_response["data"]["payload"]["message_id"]
    assert is_binary(first_id)

    {:ok, receiver_socket} = connect_with_access_token(receiver_token)

    {:ok, _reply, _channel} =
      subscribe_and_join(receiver_socket, MessageChannel, topic)

    assert fetch_history(receiver_conn, conversation.id) == [first_id]

    second_response = send_broadcast(sender_conn, conversation.id)
    expected_payload = second_response["data"]["payload"]
    assert_push "new_msg", ^expected_payload

    assert fetch_history(receiver_conn, conversation.id) ==
             [first_id, expected_payload["message_id"]]
  end

  @tag req: ["MSG-04", "DEV-04"]
  test "reconnected device catches offline gap via read API and keeps receiving live",
       %{
         sender_conn: sender_conn,
         receiver_conn: receiver_conn,
         receiver_token: receiver_token,
         conversation: conversation,
         topic: topic
       } do
    {:ok, receiver_socket_1} = connect_with_access_token(receiver_token)

    {:ok, _reply, channel_1} =
      subscribe_and_join(receiver_socket_1, MessageChannel, topic)

    online_response = send_broadcast(sender_conn, conversation.id)
    online_payload = online_response["data"]["payload"]
    assert_push "new_msg", ^online_payload

    ref = leave(channel_1)
    assert_reply ref, :ok

    gap_response = send_broadcast(sender_conn, conversation.id)
    gap_id = gap_response["data"]["payload"]["message_id"]
    assert is_binary(gap_id)

    {:ok, receiver_socket_2} = connect_with_access_token(receiver_token)

    {:ok, _reply, _channel_2} =
      subscribe_and_join(receiver_socket_2, MessageChannel, topic)

    assert fetch_history(receiver_conn, conversation.id) ==
             [online_payload["message_id"], gap_id]

    resumed_response = send_broadcast(sender_conn, conversation.id)
    resumed_payload = resumed_response["data"]["payload"]
    assert_push "new_msg", ^resumed_payload

    assert fetch_history(receiver_conn, conversation.id) ==
             [
               online_payload["message_id"],
               gap_id,
               resumed_payload["message_id"]
             ]
  end

  # Posts an encrypted message, as the client core does.
  defp send_broadcast(conn, conversation_id) do
    conn =
      post(
        conn,
        "/api/v1/conversations/#{conversation_id}/messages",
        MlsFixtures.application_body(conversation_id)
      )

    response = json_response(conn, 201)
    assert response["data"]["payload"]["kind"] == "application"
    response
  end

  # The ids of the messages in the log, in order (the commit that started
  # the group is left out).
  defp fetch_history(conn, conversation_id) do
    conn
    |> get("/api/v1/conversations/#{conversation_id}/messages")
    |> json_response(200)
    |> Map.fetch!("data")
    |> Enum.filter(&(&1["kind"] == "application"))
    |> Enum.map(& &1["id"])
  end

  defp authed_conn(access_token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{access_token}")
  end

  defp start_session(user, _suffix) do
    Sessions.start_session(
      user,
      # A device id is a UUID: the MLS credential holds its 16 bytes.
      %{
        id: Ecto.UUID.generate(),
        user_agent: "messaging-gap-contract-test",
        ip: "127.0.0.1"
      },
      remember_device?: true
    )
  end
end
