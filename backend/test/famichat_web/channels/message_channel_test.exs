defmodule FamichatWeb.MessageChannelTest do
  use FamichatWeb.ChannelCase
  import Phoenix.ChannelTest
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Famichat.Accounts.{FamilyMember, User, UserDevice}
  alias Famichat.Auth.Sessions
  alias Famichat.Auth.Sessions.SessionBinding

  alias Famichat.Chat.{Conversation, ConversationMember, Message}
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias Famichat.Repo
  alias FamichatWeb.API.MessageController
  alias FamichatWeb.MessageChannel
  alias FamichatWeb.UserSocket

  @endpoint FamichatWeb.Endpoint
  @access_salt "user_access_v1"
  @valid_user_id "123e4567-e89b-12d3-a456-426614174000"
  @second_user_id "223e4567-e89b-12d3-a456-426614174001"
  @third_user_id "323e4567-e89b-12d3-a456-426614174002"
  @self_conversation_id "44444444-4444-4444-4444-444444444444"
  @direct_conversation_id "11111111-1111-1111-1111-111111111111"
  @group_conversation_id "22222222-2222-2222-2222-222222222222"
  @family_conversation_id "33333333-3333-3333-3333-333333333333"
  @telemetry_timeout 1000

  setup do
    # Start a telemetry handler for our tests
    test_pid = self()
    handler_id = "message-channel-test-#{:erlang.unique_integer()}"

    Logger.debug("Setting up telemetry handler with id: #{handler_id}")

    # Handler for join events
    :ok =
      :telemetry.attach(
        handler_id,
        [:famichat, :message_channel, :join],
        fn event_name, measurements, metadata, _ ->
          Logger.debug("""
          Telemetry event received in test:
          - event_name: #{inspect(event_name)}
          - measurements: #{inspect(measurements)}
          - metadata: #{inspect(metadata)}
          """)

          send(test_pid, {:telemetry_event, event_name, measurements, metadata})
        end,
        nil
      )

    on_exit(fn ->
      Logger.debug("Detaching telemetry handlers")
      :telemetry.detach(handler_id)
    end)

    family = ChatFixtures.family_fixture()

    # The database adds the family conversation with the family. Give it the
    # fixed id the topics below use, before anyone joins.
    Repo.update_all(
      from(c in Conversation,
        where: c.family_id == ^family.id and c.conversation_type == :family
      ),
      set: [id: @family_conversation_id]
    )

    user =
      insert_user_with_id(@valid_user_id, family.id, %{
        username: "primary_user"
      })

    second_user =
      insert_user_with_id(@second_user_id, family.id, %{
        username: "secondary_user"
      })

    third_user =
      insert_user_with_id(@third_user_id, family.id, %{
        username: "tertiary_user"
      })

    self_conversation =
      insert_conversation(@self_conversation_id, :self, family.id, [user.id])

    direct_conversation =
      insert_conversation(@direct_conversation_id, :direct, family.id, [
        user.id,
        second_user.id
      ])

    group_conversation =
      insert_conversation(@group_conversation_id, :group, family.id, [
        user.id,
        second_user.id,
        third_user.id
      ])

    family_conversation =
      insert_conversation(@family_conversation_id, :family, family.id, [
        user.id,
        second_user.id,
        third_user.id
      ])

    user_session = issue_access_token(user)

    {:ok,
     %{
       family: family,
       user: user,
       second_user: second_user,
       user_session: user_session,
       self_conversation: self_conversation,
       direct_conversation: direct_conversation,
       group_conversation: group_conversation,
       family_conversation: family_conversation
     }}
  end

  describe "socket connection" do
    test "returns error when token is invalid" do
      invalid_token = "invalid_token"

      assert {:error, %{reason: "invalid_token"}} =
               connect_with_access_token(invalid_token)
    end

    test "refuses an access token in the URL params", %{
      user_session: user_session
    } do
      assert {:error, %{reason: "invalid_token"}} =
               connect(UserSocket, %{"token" => user_session.access_token})
    end

    test "connects with a channel token in the URL params", %{
      user_session: user_session
    } do
      {:ok, channel_token} =
        Famichat.Auth.Sessions.issue_channel_token(
          @valid_user_id,
          user_session.device.device_id,
          "phx-test-socket"
        )

      assert {:ok, socket} = connect(UserSocket, %{"token" => channel_token})
      assert socket.assigns.user_id == @valid_user_id
    end

    test "refuses a connection with no token" do
      assert {:error, %{reason: "invalid_token"}} = connect(UserSocket, %{})
    end

    test "successfully connects with valid token", %{user_session: user_session} do
      token = user_session.access_token
      assert {:ok, socket} = connect_with_access_token(token)
      assert socket.assigns.user_id == @valid_user_id
      assert socket.assigns.device_id == user_session.device.device_id
    end

    @tag req: "DEV-02"
    test "rejects connections for revoked devices", %{user: user} do
      session = issue_access_token(user)

      assert {:ok, :revoked} =
               Sessions.revoke_device(user.id, session.device.device_id)

      assert {:error, %{reason: "invalid_token"}} =
               connect_with_access_token(session.access_token)
    end

    @tag req: "DEV-02"
    test "revoking a connected device blocks future joins", %{
      user: user,
      user_session: user_session
    } do
      {:ok, socket} =
        connect_with_access_token(user_session.access_token)

      assert {:ok, _, channel_socket} =
               subscribe_and_join(
                 socket,
                 MessageChannel,
                 "message:direct:#{@direct_conversation_id}"
               )

      assert {:ok, :revoked} =
               Sessions.revoke_device(user.id, user_session.device.device_id)

      assert {:error, %{reason: "device_revoked"}} =
               subscribe_and_join(
                 socket,
                 MessageChannel,
                 "message:group:#{@group_conversation_id}"
               )

      ack_ref = push(channel_socket, "message_ack", %{"message_id" => "msg-1"})
      assert_reply ack_ref, :error, %{reason: "device_revoked"}
    end

    test "revoked connected device is blocked from receiving new messages and gets explicit security state",
         %{
           user: user,
           user_session: user_session
         } do
      {:ok, socket} =
        connect_with_access_token(user_session.access_token)

      topic = "message:direct:#{@direct_conversation_id}"

      assert {:ok, _, _channel_socket} =
               subscribe_and_join(socket, MessageChannel, topic)

      assert {:ok, :revoked} =
               Sessions.revoke_device(user.id, user_session.device.device_id)

      @endpoint.broadcast!(topic, "new_msg", %{
        "body" => "should not deliver",
        "user_id" => @second_user_id
      })

      assert_push "security_state", payload

      assert (payload[:reason] || payload["reason"]) == "device_revoked"
      assert (payload[:action] || payload["action"]) == "reauth_required"

      refute_push "new_msg", _
    end
  end

  describe "channel join - type-aware format" do
    setup %{
      user_session: user_session,
      family: family,
      second_user: second_user
    } do
      {:ok, socket} =
        connect_with_access_token(user_session.access_token)

      {:ok,
       %{
         socket: socket,
         family: family,
         second_user: second_user,
         session: user_session
       }}
    end

    test "successfully joins self conversation channel", %{
      socket: socket
    } do
      topic = "message:self:#{@valid_user_id}"

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, MessageChannel, topic)

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for successful join
      assert metadata.status == :success
      assert metadata.user_id == @valid_user_id
      assert metadata.conversation_type == "self"
      assert metadata.conversation_id == @self_conversation_id
      assert Map.has_key?(metadata, :timestamp)
    end

    test "rejects legacy self topic without actor user id", %{socket: socket} do
      assert {:error, %{reason: "invalid_topic_format"}} =
               subscribe_and_join(socket, MessageChannel, "message:self")

      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
      assert metadata.error_reason == :invalid_topic_format
    end

    test "successfully joins direct conversation channel", %{socket: socket} do
      topic = "message:direct:#{@direct_conversation_id}"

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, MessageChannel, topic)

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for successful join
      assert metadata.status == :success
      assert metadata.conversation_type == "direct"
      assert metadata.conversation_id == @direct_conversation_id
    end

    test "successfully joins group conversation channel", %{socket: socket} do
      topic = "message:group:#{@group_conversation_id}"

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, MessageChannel, topic)

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for successful join
      assert metadata.status == :success
      assert metadata.conversation_type == "group"
      assert metadata.conversation_id == @group_conversation_id
    end

    test "successfully joins family conversation channel", %{socket: socket} do
      topic = "message:family:#{@family_conversation_id}"

      assert {:ok, _reply, _socket} =
               subscribe_and_join(socket, MessageChannel, topic)

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for successful join
      assert metadata.status == :success
      assert metadata.conversation_type == "family"
      assert metadata.conversation_id == @family_conversation_id
    end

    test "conceals join when user is not participant in direct conversation", %{
      socket: socket,
      family: family
    } do
      outsider1 = insert_user_with_id(Ecto.UUID.generate(), family.id)
      outsider2 = insert_user_with_id(Ecto.UUID.generate(), family.id)

      conversation =
        insert_conversation(Ecto.UUID.generate(), :direct, family.id, [
          outsider1.id,
          outsider2.id
        ])

      topic = "message:direct:#{conversation.id}"

      assert {:error, %{reason: "not_found"}} =
               subscribe_and_join(socket, MessageChannel, topic)

      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
      assert metadata.error_reason == :not_found
    end

    test "returns indistinguishable not_found for inaccessible existing, missing, wrong-type, and malformed topics",
         %{family: family} do
      outsider = insert_user_with_id(Ecto.UUID.generate(), family.id)
      token = token_for_user(outsider)
      {:ok, outsider_socket} = connect_with_access_token(token)

      existing_response =
        outsider_socket
        |> subscribe_and_join(
          MessageChannel,
          "message:direct:#{@direct_conversation_id}"
        )

      unknown_response =
        outsider_socket
        |> subscribe_and_join(
          MessageChannel,
          "message:direct:#{Ecto.UUID.generate()}"
        )

      wrong_type_response =
        outsider_socket
        |> subscribe_and_join(
          MessageChannel,
          "message:group:#{@direct_conversation_id}"
        )

      malformed_response =
        outsider_socket
        |> subscribe_and_join(MessageChannel, "message:direct:not-a-uuid")

      assert existing_response == {:error, %{reason: "not_found"}}
      assert unknown_response == {:error, %{reason: "not_found"}}
      assert wrong_type_response == {:error, %{reason: "not_found"}}
      assert malformed_response == {:error, %{reason: "not_found"}}
      assert existing_response == unknown_response
      assert existing_response == wrong_type_response
      assert existing_response == malformed_response
    end

    test "rejects join with invalid topic format", %{socket: socket} do
      # Invalid format: missing conversation ID
      topic = "message:invalid"

      assert {:error, %{reason: "invalid_topic_format"}} =
               join(socket, topic, %{})

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for failed join
      assert metadata.status == :error
      assert metadata.error_reason == :invalid_topic_format
    end

    test "rejects join with invalid conversation type", %{socket: socket} do
      # Invalid conversation type
      topic = "message:invalid:some-id"

      assert {:error, %{reason: "invalid_topic_format"}} =
               join(socket, topic, %{})

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      # Assert metadata for failed join
      assert metadata.status == :error
      assert metadata.error_reason == :invalid_topic_format
    end

    test "conceals malformed conversation id behind not_found", %{
      socket: socket
    } do
      topic = "message:direct:not-a-uuid"

      assert {:error, %{reason: "not_found"}} =
               subscribe_and_join(socket, MessageChannel, topic)

      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
      assert metadata.error_reason == :not_found
    end

    test "failed join telemetry reports an error status", %{socket: socket} do
      # Test with invalid topic format
      topic = "message:invalid:some-id"

      assert {:error, %{reason: "invalid_topic_format"}} =
               join(socket, topic, %{})

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error

      # Test with unauthorized access (using a socket without user_id)
      socket_without_auth = socket_without_user_id()
      topic = "message:direct:#{@direct_conversation_id}"

      assert {:error, %{reason: "unauthorized"}} =
               join(socket_without_auth, topic, %{})

      # Verify telemetry event
      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
    end
  end

  describe "the channel takes no text" do
    @tag req: "SEC-07"
    test "a text pushed on the channel is refused, stored nowhere and sent to nobody",
         %{user_session: user_session} do
      {:ok, socket} = connect_with_access_token(user_session.access_token)

      for type <- [:self, :direct, :group, :family] do
        {:ok, _, channel} =
          subscribe_and_join(socket, MessageChannel, conversation_topic(type))

        for payload <- [
              %{"body" => "hello #{type}"},
              %{"body" => "hi", "client_message_id" => Ecto.UUID.generate()},
              %{}
            ] do
          ref = push(channel, "new_msg", payload)
          assert_reply ref, :error, %{reason: "plain_text_refused"}
        end

        refute_broadcast "new_msg", _

        assert Repo.aggregate(
                 from(m in Message,
                   where:
                     m.conversation_id == ^conversation_id(type) and
                       m.kind != :system
                 ),
                 :count
               ) == 0
      end
    end

    test "rejects a join with an invalid topic format", %{user: user} do
      token = token_for_user(user)
      {:ok, socket} = connect_with_access_token(token)

      assert {:error, %{reason: "invalid_topic_format"}} =
               subscribe_and_join(
                 socket,
                 MessageChannel,
                 "message:invalid:format"
               )
    end
  end

  describe "integration tests - client subscription and event reception" do
    @doc """
    Tests the complete flow of a client subscribing to a channel and receiving messages.

    This integration test verifies:
    1. A client can successfully connect to the socket with a valid token
    2. The client can subscribe to a channel with a valid topic
    3. The client hears of each new log row on that channel
    4. The push carries no text
    """
    @tag req: ["MSG-01", "API-05"]
    test "client can subscribe to channel and receive messages", %{
      user_session: user_session,
      second_user: second_user
    } do
      # Create two clients
      token1 = user_session.access_token
      token2 = token_for_user(second_user)

      # Connect first client
      {:ok, socket1} = connect_with_access_token(token1)

      # Connect second client
      {:ok, socket2} = connect_with_access_token(token2)

      # Both clients join the same direct conversation channel
      topic = "message:direct:#{@direct_conversation_id}"
      {:ok, _, socket1} = subscribe_and_join(socket1, MessageChannel, topic)
      {:ok, _, socket2} = subscribe_and_join(socket2, MessageChannel, topic)

      _ = {socket1, socket2}

      # Each person's device posts an encrypted message to the log; both
      # clients hear of each row, with its seq and no text.
      for sender <- [@valid_user_id, @second_user_id] do
        row = store_and_announce(@direct_conversation_id, topic, sender)

        for _client <- 1..2 do
          assert_push "new_msg",
                      %{"message_seq" => seq, "kind" => "application"} =
                        pushed

          assert seq == row.message_seq
          refute Map.has_key?(pushed, "body")
        end
      end
    end

    @doc """
    Tests the behavior when a client attempts to join a channel they are not authorized for.

    This integration test verifies:
    1. A client can successfully connect to the socket with a valid token
    2. The client is rejected when trying to join a channel they don't have access to
    3. The error response includes an appropriate reason
    """
    test "client is rejected when joining another user's self topic",
         %{
           user_session: user_session
         } do
      # Create a client
      token = user_session.access_token

      # Connect client
      {:ok, socket} = connect_with_access_token(token)

      topic = "message:self:#{Ecto.UUID.generate()}"

      assert {:error, %{reason: "unauthorized"}} =
               subscribe_and_join(socket, MessageChannel, topic)

      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
      assert metadata.error_reason == :unauthorized
    end

    test "client receives not_found when joining unauthorized direct channel",
         %{
           family: family,
           second_user: second_user,
           user_session: user_session
         } do
      # Create a client
      token = user_session.access_token

      # Connect client
      {:ok, socket} = connect_with_access_token(token)

      other_direct_conversation =
        insert_conversation(Ecto.UUID.generate(), :direct, family.id, [
          second_user.id,
          @third_user_id
        ])

      topic = "message:direct:#{other_direct_conversation.id}"

      # This should be rejected
      assert {:error, %{reason: "not_found"}} =
               subscribe_and_join(socket, MessageChannel, topic)

      assert_receive {:telemetry_event, [:famichat, :message_channel, :join],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.status == :error
      assert metadata.error_reason == :not_found
      assert metadata.conversation_type == "direct"
      assert metadata.conversation_id == other_direct_conversation.id
    end

    @doc """
    Tests the behavior when a client disconnects and reconnects to a channel.

    This integration test verifies:
    1. A client can successfully connect, disconnect, and reconnect
    2. After reconnecting, the client still hears of new rows
    """
    test "client can disconnect and reconnect to channel", %{
      user_session: user_session
    } do
      # Create a client
      token = user_session.access_token

      # Connect client
      {:ok, socket} = connect_with_access_token(token)

      # Join a channel
      topic = "message:direct:#{@direct_conversation_id}"
      {:ok, _, socket} = subscribe_and_join(socket, MessageChannel, topic)

      before =
        store_and_announce(@direct_conversation_id, topic, @valid_user_id)

      assert_push "new_msg", %{"message_seq" => seq}
      assert seq == before.message_seq

      # Disconnect by leaving the channel
      Process.unlink(socket.channel_pid)
      ref = leave(socket)
      assert_reply ref, :ok

      # Reconnect with a new socket
      {:ok, new_socket} = connect_with_access_token(token)

      {:ok, _, new_socket} =
        subscribe_and_join(new_socket, MessageChannel, topic)

      _ = new_socket
      later = store_and_announce(@direct_conversation_id, topic, @valid_user_id)
      assert_push "new_msg", %{"message_seq" => seq}
      assert seq == later.message_seq
    end
  end

  describe "enhanced broadcast logging and client acknowledgment" do
    setup %{user_session: user_session} do
      # Start a telemetry handler for ack events
      test_pid = self()
      handler_id = "message-ack-test-#{:erlang.unique_integer()}"

      Logger.debug("Setting up ack telemetry handler with id: #{handler_id}")

      # Handler for acknowledgment events
      :ok =
        :telemetry.attach(
          handler_id,
          [:famichat, :message_channel, :ack],
          fn event_name, measurements, metadata, _ ->
            Logger.debug("""
            Acknowledgment telemetry event received in test:
            - event_name: #{inspect(event_name)}
            - measurements: #{inspect(measurements)}
            - metadata: #{inspect(metadata)}
            """)

            send(
              test_pid,
              {:ack_telemetry_event, event_name, measurements, metadata}
            )
          end,
          nil
        )

      # Setup socket and join channel
      {:ok, socket} =
        connect_with_access_token(user_session.access_token)

      topic = "message:direct:#{@direct_conversation_id}"
      {:ok, _, socket} = subscribe_and_join(socket, MessageChannel, topic)

      on_exit(fn ->
        Logger.debug("Detaching ack telemetry handler")
        :telemetry.detach(handler_id)
      end)

      {:ok, %{socket: socket, handler_id: handler_id}}
    end

    @tag req: ["SIG-02", "SIG-03"]
    test "arrival by sequence or ID changes neither position", %{socket: socket} do
      row =
        MlsFixtures.send_encrypted!(@direct_conversation_id, @second_user_id)

      for payload <- [
            %{"message_seq" => row.message_seq},
            %{"message_id" => row.id}
          ] do
        ref = push(socket, "message_ack", payload)
        assert_reply ref, :ok
        assert %{read: 0, delivered: 0} = progress(socket)
      end
    end

    @tag req: ["SIG-02", "SIG-03"]
    test "a gap blocks both claims and reading on another device changes only private progress",
         %{
           socket: phone,
           user: user
         } do
      {:ok, other} = connect_with_access_token(token_for_user(user))

      {:ok, _, laptop} =
        subscribe_and_join(other, MessageChannel, conversation_topic(:direct))

      rows =
        for _ <- 1..3 do
          MlsFixtures.send_encrypted!(@direct_conversation_id, @second_user_id).message_seq
        end

      [a, b, c] = rows
      assert %{incoming: ^rows, pending: ^rows} = progress(phone)
      assert %{read: 0, delivered: 0} = progress(phone, [a, c], [a, c])
      assert %{read: 0, delivered: ^a} = progress(phone, [], [a])
      assert %{read: ^c, delivered: 0} = progress(laptop, rows, [])
      assert_push "progress_changed", %{}
      assert %{read: ^c, delivered: ^a} = progress(phone, [a], [c])
      assert %{read: ^c, delivered: ^c} = progress(phone, [], [b, c])
      assert %{read: ^c, delivered: 0} = progress(laptop)
      assert %{read: ^c, delivered: ^c} = progress(phone, [c + 1], [c + 1])
    end

    @tag req: ["SIG-02", "SIG-03"]
    test "explicit marking covers only the chosen row and never confirms delivery",
         %{socket: socket} do
      [_, b, c] =
        for _ <- 1..3 do
          MlsFixtures.send_encrypted!(@direct_conversation_id, @second_user_id).message_seq
        end

      ref = push(socket, "progress", %{"mark" => c + 1})
      assert_reply ref, :ok, %{read: 0, delivered: 0}
      ref = push(socket, "progress", %{"mark" => b})
      assert_reply ref, :ok, %{read: ^b, delivered: 0, incoming: [^c]}
    end

    @tag req: ["SIG-02", "SIG-03"]
    test "revocation stops a connected device from changing progress", %{
      socket: socket
    } do
      row =
        MlsFixtures.send_encrypted!(@direct_conversation_id, @second_user_id)

      assert {:ok, _} =
               Sessions.revoke_device(@valid_user_id, socket.assigns.device_id)

      ref =
        push(socket, "progress", %{
          "read" => [row.message_seq],
          "delivered" => [row.message_seq]
        })

      assert_reply ref, :error
    end

    defp progress(socket, read \\ [], delivered \\ []) do
      ref =
        push(socket, "progress", %{"read" => read, "delivered" => delivered})

      assert_reply ref, :ok, result
      result
    end

    @doc """
    Tests the client acknowledgment mechanism.

    This test verifies that:
    1. The server handles arrival events correctly
    2. Telemetry events are emitted for acknowledgments
    3. The acknowledgment includes the correct metadata
    """

    test "client acknowledgments are received and logged", %{socket: socket} do
      import ExUnit.CaptureLog

      # Capture logs to verify the acknowledgment logging
      logs =
        capture_log(fn ->
          # Send a message acknowledgment with an integer sequence number
          push(socket, "message_ack", %{"message_seq" => 42})

          # Wait for telemetry to be emitted
          assert_receive {:ack_telemetry_event,
                          [:famichat, :message_channel, :ack], measurements,
                          metadata},
                         @telemetry_timeout

          # Verify metadata in telemetry
          assert metadata.message_seq == 42
          assert metadata.user_id == @valid_user_id
          assert metadata.conversation_type == "direct"
          assert metadata.conversation_id == @direct_conversation_id
          assert Map.has_key?(measurements, :duration_ms)
        end)

      # Verify that the acknowledgment log contains all required fields
      assert logs =~ "[MessageChannel] Message acknowledgment:"
      assert logs =~ "conversation_type=direct"
      assert logs =~ "conversation_id=#{@direct_conversation_id}"
      assert logs =~ "user_id=#{@valid_user_id}"
      assert logs =~ "message_seq=42"
    end

    test "acknowledgment telemetry captures non-direct conversations", %{
      socket: socket
    } do
      {:ok, _, group_socket} =
        subscribe_and_join(socket, MessageChannel, conversation_topic(:group))

      push(group_socket, "message_ack", %{"message_seq" => 7})

      assert_receive {:ack_telemetry_event, [:famichat, :message_channel, :ack],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.conversation_type == "group"
      assert metadata.conversation_id == @group_conversation_id
      assert metadata.message_seq == 7
    end

    test "acknowledgment telemetry defaults message_seq to nil when missing", %{
      socket: socket
    } do
      push(socket, "message_ack", %{})

      assert_receive {:ack_telemetry_event, [:famichat, :message_channel, :ack],
                      _measurements, metadata},
                     @telemetry_timeout

      assert metadata.message_seq == nil
    end

    @doc """
    Tests the end-to-end flow where a client receives a message and sends an acknowledgment.

    This test verifies that:
    1. A message can be broadcast to a client
    2. The client can acknowledge receipt of the message
    3. The server logs both the broadcast and the acknowledgment
    """

    test "end-to-end message delivery with acknowledgment logging", %{
      socket: socket,
      second_user: second_user
    } do
      # Create a second client
      token2 = token_for_user(second_user)
      {:ok, socket2} = connect_with_access_token(token2)
      topic = "message:direct:#{@direct_conversation_id}"
      {:ok, _, socket2} = subscribe_and_join(socket2, MessageChannel, topic)

      _ = socket
      row = store_and_announce(@direct_conversation_id, topic, @valid_user_id)

      assert_receive %Phoenix.Socket.Broadcast{
        event: "new_msg",
        payload: %{"message_id" => persisted_message_id}
      }

      assert persisted_message_id == row.id

      # Send ack using the real message_id so extract_acked_seq can resolve the seq
      push(socket2, "message_ack", %{"message_id" => persisted_message_id})

      # Verify telemetry event for the acknowledgment
      assert_receive {:ack_telemetry_event, [:famichat, :message_channel, :ack],
                      _measurements, metadata},
                     @telemetry_timeout

      # message_seq should be resolved from the persisted message
      assert is_integer(metadata.message_seq)
      # The acknowledging user
      assert metadata.user_id == @second_user_id
      assert metadata.conversation_type == "direct"
      assert metadata.conversation_id == @direct_conversation_id
    end
  end

  # A device of `user_id` posts an encrypted message to the log, and the
  # server announces it on `topic`, as the log controller does.
  defp store_and_announce(conversation_id, topic, user_id) do
    row = MlsFixtures.send_encrypted!(conversation_id, user_id)

    @endpoint.broadcast!(
      topic,
      "new_msg",
      MessageController.log_entry_payload(row)
    )

    row
  end

  defp conversation_topic(type) do
    case type do
      :self -> "message:self:#{@valid_user_id}"
      :direct -> "message:direct:#{@direct_conversation_id}"
      :group -> "message:group:#{@group_conversation_id}"
      :family -> "message:family:#{@family_conversation_id}"
    end
  end

  defp conversation_id(:self), do: @self_conversation_id
  defp conversation_id(:direct), do: @direct_conversation_id
  defp conversation_id(:group), do: @group_conversation_id
  defp conversation_id(:family), do: @family_conversation_id

  defp socket_without_user_id do
    socket(UserSocket, nil, %{})
  end

  defp insert_user_with_id(id, family_id, attrs \\ %{}) do
    defaults = %{
      username: ChatFixtures.unique_user_username(),
      role: :member,
      family_id: family_id
    }

    user_attrs =
      defaults
      |> Map.merge(Map.take(attrs, [:username, :role, :family_id]))

    user =
      %User{id: id}
      |> User.changeset(user_attrs)
      |> Repo.insert!()

    %FamilyMember{}
    |> FamilyMember.changeset(%{
      user_id: user.id,
      family_id: family_id,
      role: Map.get(user_attrs, :role, :member)
    })
    |> Repo.insert!()

    user
  end

  defp insert_conversation(id, type, family_id, participant_ids, attrs \\ %{})

  # The database adds the family conversation and its members.
  defp insert_conversation(_id, :family, family_id, _participant_ids, _attrs) do
    Repo.get_by!(Conversation, family_id: family_id, conversation_type: :family)
  end

  defp insert_conversation(id, type, family_id, participant_ids, attrs) do
    metadata = Map.get(attrs, :metadata, default_metadata(type))

    conversation_attrs =
      %{
        family_id: family_id,
        conversation_type: type,
        metadata: metadata
      }
      |> maybe_put_direct_key(type, family_id, participant_ids)
      |> Map.merge(Map.take(attrs, [:direct_key]))

    conversation =
      %Conversation{id: id}
      |> Conversation.create_changeset(conversation_attrs)
      |> Repo.insert!()

    now = DateTime.utc_now(:microsecond)

    # A group needs an admin: the first person listed.
    participant_rows =
      participant_ids
      |> Enum.with_index()
      |> Enum.map(fn {participant_id, index} ->
        %{
          conversation_id: conversation.id,
          user_id: participant_id,
          role: if(type == :group and index == 0, do: :admin, else: :member),
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(ConversationMember, participant_rows)

    conversation
  end

  defp issue_access_token(user, opts \\ []) do
    device_id = Keyword.get(opts, :device_id, Ecto.UUID.generate())
    user_agent = Keyword.get(opts, :user_agent, "test-agent")
    ip = Keyword.get(opts, :ip, "127.0.0.1")
    trust? = Keyword.get(opts, :trust?, true)
    now = DateTime.utc_now(:microsecond)

    trusted_until =
      if trust? do
        DateTime.add(now, 30 * 24 * 60 * 60, :second)
      else
        nil
      end

    attrs = %{
      user_id: user.id,
      device_id: device_id,
      user_agent: user_agent,
      ip: ip,
      trusted_until: trusted_until,
      last_active_at: now,
      # A device needs a live session (a refresh hash) for its tokens to
      # verify. Sign-out clears the hash and keeps the device.
      refresh_token_hash:
        Keyword.get_lazy(opts, :refresh_token_hash, fn ->
          :crypto.strong_rand_bytes(32)
        end),
      previous_token_hash: Keyword.get(opts, :previous_token_hash),
      revoked_at: Keyword.get(opts, :revoked_at)
    }

    {:ok, device} =
      %UserDevice{}
      |> UserDevice.changeset(attrs)
      |> Repo.insert()

    token =
      Phoenix.Token.sign(@endpoint, @access_salt, %{
        "user_id" => user.id,
        "device_id" => device.device_id,
        "sid" => SessionBinding.from_refresh_hash(device.refresh_token_hash)
      })

    %{access_token: token, device: device}
  end

  defp token_for_user(user, opts \\ []) do
    issue_access_token(user, opts).access_token
  end

  defp maybe_put_direct_key(attrs, :direct, family_id, [user1_id, user2_id | _]) do
    direct_key =
      Conversation.compute_direct_key(user1_id, user2_id, family_id)

    Map.put_new(attrs, :direct_key, direct_key)
  end

  defp maybe_put_direct_key(attrs, _type, _family_id, _participant_ids),
    do: attrs

  defp default_metadata(:group), do: %{"name" => "Test Group Conversation"}
  defp default_metadata(_), do: %{}
end
