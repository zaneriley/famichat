defmodule FamichatWeb.CanonicalMessagingFlowTest do
  use FamichatWeb.ChannelCase, async: false

  import Phoenix.ConnTest,
    only: [build_conn: 0, get: 2, json_response: 2, post: 3]

  import Plug.Conn, only: [put_req_header: 3]

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.{Message, MessageRateLimiter}
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias Famichat.Repo
  alias FamichatWeb.MessageChannel

  @endpoint FamichatWeb.Endpoint

  setup do
    previous_rate_limiter_config =
      Application.get_env(:famichat, MessageRateLimiter)

    Application.put_env(:famichat, MessageRateLimiter,
      windows: [
        %{bucket: :msg_device_burst, key: [:device_id], limit: 5, interval: 60},
        %{
          bucket: :msg_device_sustained,
          key: [:device_id],
          limit: 120,
          interval: 60
        },
        %{
          bucket: :msg_user_sustained,
          key: [:sender_id],
          limit: 180,
          interval: 60
        }
      ]
    )

    MessageRateLimiter.reset_for_test()

    on_exit(fn ->
      MessageRateLimiter.reset_for_test()
      restore_env(MessageRateLimiter, previous_rate_limiter_config)
    end)

    family = ChatFixtures.family_fixture()

    sender =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "runbook_sender_#{System.unique_integer([:positive])}"
      })

    receiver =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        username: "runbook_receiver_#{System.unique_integer([:positive])}"
      })

    outsider = ChatFixtures.user_fixture()

    conversation =
      ChatFixtures.conversation_fixture(%{
        family_id: family.id,
        conversation_type: :direct,
        user1: sender,
        user2: receiver
      })

    {:ok, sender_session} = start_session(sender, "sender")
    {:ok, receiver_session} = start_session(receiver, "receiver")
    {:ok, outsider_session} = start_session(outsider, "outsider")

    for session <- [sender_session, outsider_session],
        do: MlsFixtures.enrol_device(session.device_id)

    MlsFixtures.start_group!(conversation.id, sender)

    {:ok, receiver_socket} =
      connect_with_access_token(receiver_session.access_token)

    topic = "message:direct:#{conversation.id}"

    {:ok, _reply, _channel_socket} =
      subscribe_and_join(receiver_socket, MessageChannel, topic)

    {:ok,
     %{
       sender: sender,
       sender_session: sender_session,
       sender_conn: authed_conn(sender_session.access_token),
       outsider_conn: authed_conn(outsider_session.access_token),
       conversation: conversation,
       topic: topic
     }}
  end

  test "auth -> subscribe -> send -> receive canonical flow succeeds", %{
    sender_conn: sender_conn,
    conversation: conversation,
    topic: topic
  } do
    body =
      conversation.id
      |> MlsFixtures.application_body()
      |> Map.put("topic", "message:group:spoof-attempt")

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

    expected_payload = response["data"]["payload"]
    assert_push "new_msg", ^expected_payload

    history_conn =
      sender_conn
      |> get("/api/v1/conversations/#{conversation.id}/messages")

    history = json_response(history_conn, 200)

    assert Enum.any?(history["data"], fn message ->
             message["ciphertext"] == body["ciphertext"]
           end)
  end

  @tag :timing
  test "day2 timing instrumentation: auth -> subscribe -> send -> receive", %{
    sender: sender,
    conversation: conversation
  } do
    # Phase 0 — baseline
    t0 = System.monotonic_time(:millisecond)

    # Phase 1 — auth: start a fresh session for this timing run
    {:ok, timing_session} = start_session(sender, "timing")
    t1 = System.monotonic_time(:millisecond)

    # Phase 2 — subscribe: connect socket and join channel
    {:ok, timing_socket} =
      connect_with_access_token(timing_session.access_token)

    topic = "message:direct:#{conversation.id}"

    {:ok, _reply, _channel_socket} =
      subscribe_and_join(timing_socket, MessageChannel, topic)

    t2 = System.monotonic_time(:millisecond)

    # Phase 3 — send: HTTP POST to create message
    timing_conn =
      build_conn()
      |> put_req_header(
        "authorization",
        "Bearer #{timing_session.access_token}"
      )

    MlsFixtures.enrol_device(timing_session.device_id)

    conn =
      post(
        timing_conn,
        "/api/v1/conversations/#{conversation.id}/messages",
        MlsFixtures.application_body(conversation.id)
      )

    assert json_response(conn, 201)["data"]["event_name"] == "new_msg"
    t3 = System.monotonic_time(:millisecond)

    # Phase 4 — receive: wait for the push event on the subscribed channel
    assert_receive %Phoenix.Socket.Message{event: "new_msg"}, 500
    t4 = System.monotonic_time(:millisecond)

    # Derive per-phase timings
    auth_to_subscribe_ms = t2 - t1
    subscribe_to_send_ms = t3 - t2
    send_to_receive_ms = t4 - t3

    total_ms = t4 - t0

    dir = System.get_env("TIMING_OUTPUT_DIR")

    if dir not in [nil, ""] do
      result = %{
        run_id: System.fetch_env!("QA_RUN_ID"),
        revision: System.fetch_env!("QA_REVISION"),
        attempt: Path.basename(dir),
        scenario: "canonical_messaging_flow",
        auth_to_subscribe_ms: auth_to_subscribe_ms,
        subscribe_to_send_ms: subscribe_to_send_ms,
        send_to_receive_ms: send_to_receive_ms,
        total_ms: total_ms
      }

      File.write!(
        Path.join(dir, "canonical_flow_timing_detail.json"),
        Jason.encode!(result),
        [:exclusive]
      )
    end
  end

  test "missing bearer token returns 401 and emits no message", %{
    conversation: conversation
  } do
    conn =
      build_conn()
      |> post(
        "/api/v1/conversations/#{conversation.id}/messages",
        MlsFixtures.application_body(conversation.id)
      )

    assert json_response(conn, 401) == %{"error" => %{"code" => "unauthorized"}}
    refute_receive %Phoenix.Socket.Message{event: "new_msg"}, 100
  end

  test "authenticated outsider returns 404 and emits no message", %{
    outsider_conn: outsider_conn,
    conversation: conversation
  } do
    conn =
      post(
        outsider_conn,
        "/api/v1/conversations/#{conversation.id}/messages",
        MlsFixtures.application_body(conversation.id)
      )

    assert json_response(conn, 404)["error"]["code"] == "not_found"

    refute_receive %Phoenix.Socket.Message{event: "new_msg"}, 100
  end

  test "invalid payload returns 422 and emits no message", %{
    sender_conn: sender_conn,
    conversation: conversation
  } do
    body =
      Map.delete(MlsFixtures.application_body(conversation.id), "ciphertext")

    conn =
      post(
        sender_conn,
        "/api/v1/conversations/#{conversation.id}/messages",
        body
      )

    response = json_response(conn, 422)
    assert response["error"]["code"] == "invalid_request"

    refute_receive %Phoenix.Socket.Message{event: "new_msg"}, 100
  end

  @tag req: "MSG-05"
  test "the send route has a burst limit per device", %{
    sender_session: sender_session,
    sender_conn: sender_conn,
    conversation: conversation
  } do
    path = "/api/v1/conversations/#{conversation.id}/messages"
    burst_limit = MessageRateLimiter.window_limit(:msg_device_burst) || 20

    for _ <- 1..burst_limit do
      conn =
        post(sender_conn, path, MlsFixtures.application_body(conversation.id))

      assert json_response(conn, 201)["data"]["event_name"] == "new_msg"
    end

    blocked = MlsFixtures.application_body(conversation.id)
    conn = post(sender_conn, path, blocked)

    assert %{"error" => %{"code" => "rate_limited"}} = json_response(conn, 429)
    assert [retry_in] = Plug.Conn.get_resp_header(conn, "retry-after")
    assert String.to_integer(retry_in) > 0

    refute Repo.get_by(Message,
             conversation_id: conversation.id,
             sender_device_id: sender_session.device_id,
             client_message_id: blocked["client_message_id"]
           )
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
        user_agent: "canonical-messaging-flow-test",
        ip: "127.0.0.1"
      },
      remember_device?: true
    )
  end

  defp restore_env(key, nil), do: Application.delete_env(:famichat, key)
  defp restore_env(key, value), do: Application.put_env(:famichat, key, value)
end
