defmodule FamichatWeb.APIChatWriteControllerTest do
  use FamichatWeb.ChannelCase, async: false

  import Phoenix.ConnTest,
    only: [build_conn: 0, get: 2, json_response: 2, post: 3]

  import Plug.Conn, only: [put_req_header: 3]

  alias Famichat.Auth.Sessions
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias FamichatWeb.MessageChannel

  @endpoint FamichatWeb.Endpoint

  setup do
    family = ChatFixtures.family_fixture()

    sender =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "api_write_sender_#{System.unique_integer([:positive])}"
      })

    receiver =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "api_write_receiver_#{System.unique_integer([:positive])}"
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
       sender_token: sender_session.access_token,
       receiver_conn: authed_conn(receiver_session.access_token),
       receiver_token: receiver_session.access_token,
       conversation: conversation,
       topic: "message:direct:#{conversation.id}"
     }}
  end

  @tag req: ["MSG-01", "SIG-01"]
  test "POST /api/v1/conversations/:id/messages broadcasts + persists", %{
    sender_conn: sender_conn,
    receiver_conn: receiver_conn,
    receiver_token: receiver_token,
    conversation: conversation,
    topic: topic
  } do
    {:ok, receiver_socket} = connect_with_access_token(receiver_token)

    {:ok, _reply, _channel} =
      subscribe_and_join(receiver_socket, MessageChannel, topic)

    body = MlsFixtures.application_body(conversation.id)

    conn =
      post(
        sender_conn,
        "/api/v1/conversations/#{conversation.id}/messages",
        body
      )

    response = json_response(conn, 201)
    assert response["data"]["topic"] == topic
    assert response["data"]["event_name"] == "new_msg"
    assert response["data"]["payload"]["kind"] == "application"

    # SIG-01: the answer names the stored row; the row is committed.
    %{"message_id" => id, "message_seq" => seq, "client_message_id" => cid} =
      response["data"]["payload"]

    assert cid == body["client_message_id"]

    assert %{message_seq: ^seq, client_message_id: ^cid} =
             Famichat.Repo.get!(Famichat.Chat.Message, id)

    refute Map.has_key?(response["data"]["payload"], "body")
    assert is_binary(response["data"]["payload"]["message_id"])

    expected_payload = response["data"]["payload"]
    assert_push "new_msg", ^expected_payload

    history =
      receiver_conn
      |> get("/api/v1/conversations/#{conversation.id}/messages")
      |> json_response(200)
      |> Map.fetch!("data")

    assert Enum.any?(history, &(&1["ciphertext"] == body["ciphertext"]))
  end

  test "POST /api/v1/conversations/:id/messages returns 422 on bytes that are not base64",
       %{sender_conn: sender_conn, conversation: conversation} do
    body = %{
      MlsFixtures.application_body(conversation.id)
      | "ciphertext" => "not base64!"
    }

    conn =
      post(
        sender_conn,
        "/api/v1/conversations/#{conversation.id}/messages",
        body
      )

    response = json_response(conn, 422)
    assert response["error"]["code"] == "invalid_request"
  end

  defp authed_conn(access_token) do
    build_conn()
    |> put_req_header("authorization", "Bearer #{access_token}")
  end

  # A device id is a UUID: the MLS credential holds its 16 bytes.
  defp start_session(user, _suffix) do
    Sessions.start_session(
      user,
      %{
        id: Ecto.UUID.generate(),
        user_agent: "api-chat-write-controller-test",
        ip: "127.0.0.1"
      },
      remember_device?: true
    )
  end

  @tag req: ["MSG-02", "API-04"]
  test "a REST retry with the same client message id stores one message", %{
    sender_conn: sender_conn,
    conversation: conversation,
    topic: topic
  } do
    @endpoint.subscribe(topic)
    body = MlsFixtures.application_body(conversation.id)
    path = "/api/v1/conversations/#{conversation.id}/messages"

    first = sender_conn |> post(path, body) |> json_response(201)
    assert_receive %Phoenix.Socket.Broadcast{event: "new_msg"}

    again = sender_conn |> post(path, body) |> json_response(200)
    refute_receive %Phoenix.Socket.Broadcast{event: "new_msg"}, 200

    assert again["data"]["payload"]["message_seq"] ==
             first["data"]["payload"]["message_seq"]

    kinds =
      sender_conn
      |> get(path)
      |> json_response(200)
      |> Map.fetch!("data")
      |> Enum.map(& &1["kind"])

    # The commit that started the group, and the message once.
    assert kinds == ["commit", "application"]
  end

  test "a REST send refuses a client message id that is not a UUID", %{
    sender_conn: sender_conn,
    conversation: conversation
  } do
    sender_conn
    |> post(
      "/api/v1/conversations/#{conversation.id}/messages",
      MlsFixtures.application_body(conversation.id,
        client_message_id: "not-a-uuid"
      )
    )
    |> json_response(422)
  end
end
