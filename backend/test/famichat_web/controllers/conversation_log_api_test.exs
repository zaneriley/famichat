defmodule FamichatWeb.API.ConversationLogApiTest do
  @moduledoc """
  The conversation log through the HTTP API:
  `POST` and `GET /api/v1/conversations/:id/messages` and the `new_msg` event.
  """
  use FamichatWeb.ConnCase, async: false

  import Ecto.Query
  import Famichat.MlsFixtures

  alias Famichat.Accounts.User
  alias Famichat.Auth.Sessions

  alias Famichat.Chat.{
    ConversationLog,
    ConversationMember,
    Message,
    MessageRateLimiter
  }

  alias Famichat.ChatFixtures
  alias Famichat.Repo

  setup %{conn: conn} do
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

    alice_client = client(conn, alice)
    bob_client = client(conn, bob)

    topic = "message:direct:#{conversation.id}"
    FamichatWeb.Endpoint.subscribe(topic)

    %{
      conversation: conversation,
      path: "/api/v1/conversations/#{conversation.id}/messages",
      topic: topic,
      alice: alice_client,
      bob: bob_client,
      family: family
    }
  end

  describe "POST messages with kind commit or application" do
    test "a commit is appended and sent to the channel",
         %{
           conversation: conversation,
           path: path,
           topic: topic,
           alice: alice,
           bob: bob
         } do
      entry = %{
        commit_entry(conversation.id, alice.device_id, add: [bob.device_id])
        | client_message_id: "7df624c9-2f30-5c26-afb4-9cddcf0b6e83"
      }

      %{ciphertext: ciphertext, welcome: welcome} = entry

      response =
        alice.conn
        |> post(path, commit_body(entry))
        |> json_response(201)

      assert %{
               "data" => %{
                 "topic" => ^topic,
                 "event_name" => "new_msg",
                 "payload" => payload
               }
             } = response

      assert payload == %{
               "message_id" => payload["message_id"],
               "kind" => "commit",
               "user_id" => alice.user_id,
               "device_id" => alice.device_id,
               "message_seq" => 1,
               "epoch" => 0,
               "ciphertext" => Base.encode64(ciphertext),
               "client_message_id" => "7df624c9-2f30-5c26-afb4-9cddcf0b6e83",
               "welcome_device_ids" => [bob.device_id],
               "removed_device_ids" => []
             }

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^topic,
        event: "new_msg",
        payload: ^payload
      }

      stored = Repo.get!(Message, payload["message_id"])
      assert stored.ciphertext == ciphertext
      assert stored.welcome == welcome
      assert stored.content == nil
    end

    test "a message is appended and sent to the channel",
         %{conversation: conversation, path: path, alice: alice, bob: bob} do
      post_commit(alice, path, conversation, add: [bob.device_id])
      assert_receive %Phoenix.Socket.Broadcast{event: "new_msg"}

      ciphertext = message_bytes(conversation.id, bob.device_id)

      payload =
        bob.conn
        |> post(path, %{
          "kind" => "application",
          "ciphertext" => Base.encode64(ciphertext),
          "client_message_id" => "ef1b65ac-1e8a-5f67-8763-16540e6a6405"
        })
        |> json_response(201)
        |> get_in(["data", "payload"])

      assert payload == %{
               "message_id" => payload["message_id"],
               "kind" => "application",
               "user_id" => bob.user_id,
               "device_id" => bob.device_id,
               "message_seq" => 2,
               "epoch" => 1,
               "ciphertext" => Base.encode64(ciphertext),
               "client_message_id" => "ef1b65ac-1e8a-5f67-8763-16540e6a6405"
             }

      assert_receive %Phoenix.Socket.Broadcast{
        event: "new_msg",
        payload: ^payload
      }
    end

    test "a repeated send makes no second row and no second event",
         %{conversation: conversation, path: path, alice: alice} do
      body = commit_body(commit_entry(conversation.id, alice.device_id))

      first = alice.conn |> post(path, body) |> json_response(201)
      assert_receive %Phoenix.Socket.Broadcast{event: "new_msg"}

      again = alice.conn |> post(path, body) |> json_response(200)
      refute_receive %Phoenix.Socket.Broadcast{event: "new_msg"}, 50

      assert again == first
      assert Repo.aggregate(Message, :count) == 1
    end

    test "a message for an old epoch is stale: 409 with the epoch and the roster",
         %{conversation: conversation, path: path, alice: alice, bob: bob} do
      post_commit(alice, path, conversation)
      post_commit(alice, path, conversation)

      response =
        bob.conn
        |> post(path, %{
          "kind" => "application",
          "ciphertext" => Base.encode64(application_bytes(conversation.id, 1)),
          "client_message_id" => "1e4d7e6a-08ab-524b-a60a-3588d19c4ac0"
        })
        |> json_response(409)

      assert %{
               "error" => %{
                 "code" => "stale",
                 "details" => %{"security_epoch" => 2, "roster" => roster}
               }
             } = response

      assert Enum.sort_by(roster, & &1["device_id"]) ==
               Enum.sort_by(
                 [
                   %{
                     "device_id" => alice.device_id,
                     "user_id" => alice.user_id
                   },
                   %{"device_id" => bob.device_id, "user_id" => bob.user_id}
                 ],
                 & &1["device_id"]
               )
    end

    test "a second commit for one epoch is stale",
         %{conversation: conversation, path: path, alice: alice, bob: bob} do
      post_commit(alice, path, conversation, add: [bob.device_id])

      # Both members commit at epoch 1. The server takes the first one.
      from_alice = commit_body(commit_entry(conversation.id, alice.device_id))
      from_bob = commit_body(commit_entry(conversation.id, bob.device_id))
      alice.conn |> post(path, from_alice) |> json_response(201)

      assert %{
               "error" => %{
                 "code" => "stale",
                 "details" => %{"security_epoch" => 2}
               }
             } =
               bob.conn
               |> post(path, from_bob)
               |> json_response(409)
    end

    test "the epoch comes from the bytes, not from the request",
         %{conversation: conversation, path: path, alice: alice} do
      payload =
        alice.conn
        |> post(
          path,
          conversation.id
          |> commit_entry(alice.device_id)
          |> commit_body()
          |> Map.put("epoch", 41)
        )
        |> json_response(201)
        |> get_in(["data", "payload"])

      assert payload["epoch"] == 0
    end

    test "bytes that do not match the request are refused",
         %{conversation: conversation, path: path, alice: alice} do
      refused = fn body ->
        alice.conn
        |> post(
          path,
          Map.merge(
            %{"client_message_id" => "4d8fa6c7-e561-574b-b259-51212f0caafe"},
            body
          )
        )
        |> json_response(422)
        |> get_in(["error", "details"])
      end

      assert refused.(%{"kind" => "commit", "ciphertext" => "not base64!"}) ==
               %{"ciphertext" => "base64"}

      assert refused.(%{"kind" => "commit"}) == %{"ciphertext" => "missing"}

      assert refused.(%{
               "kind" => "commit",
               "ciphertext" =>
                 Base.encode64(application_bytes(conversation.id, 0))
             }) == %{"ciphertext" => "wrong_kind"}

      assert refused.(%{
               "kind" => "commit",
               "ciphertext" =>
                 Base.encode64(commit_bytes(Ecto.UUID.generate(), 0))
             }) == %{"ciphertext" => "wrong_group"}

      assert refused.(%{"kind" => "proposal", "ciphertext" => "AAAA"}) ==
               %{"kind" => "unknown"}

      first_commit = commit_body(commit_entry(conversation.id, alice.device_id))

      assert refused.(Map.delete(first_commit, "group_info")) ==
               %{"group_info" => "missing"}

      assert refused.(Map.put(first_commit, "group_info", "not base64!")) ==
               %{"group_info" => "base64"}

      # A commit of another group of Alice's: valid MLS, not a step of this one.
      other = commit_body(commit_entry(Ecto.UUID.generate(), alice.device_id))

      assert refused.(Map.put(first_commit, "ciphertext", other["ciphertext"])) ==
               %{"ciphertext" => "wrong_group"}

      assert Repo.aggregate(Message, :count) == 0
    end

    @tag req: "SEC-04"
    test "bytes over the size limit are refused with 413",
         %{path: path, alice: alice} do
      limit = ConversationLog.max_bytes(:application)

      assert %{
               "error" => %{
                 "code" => "message_too_large",
                 "details" => %{"field" => "ciphertext", "max_bytes" => ^limit}
               }
             } =
               alice.conn
               |> post(path, %{
                 "kind" => "application",
                 "ciphertext" => Base.encode64(:binary.copy(<<0>>, limit + 1)),
                 "client_message_id" => "62f385a4-c2dd-5592-bfee-7d5966cd6679"
               })
               |> json_response(413)
    end

    test "a device that has not uploaded a KeyPackage, or is not a member, is refused",
         %{conn: conn, conversation: conversation, path: path, family: family} do
      carol = ChatFixtures.user_fixture(%{family_id: family.id})
      outsider = client(conn, carol)
      body = commit_body(commit_entry(conversation.id, outsider.device_id))

      assert %{"error" => %{"code" => "not_found"}} =
               outsider.conn |> post(path, body) |> json_response(404)

      member =
        Repo.get!(User, conversation_member_id(conversation))

      not_enrolled = client(conn, member, enrolled: false)

      assert %{"error" => %{"code" => "device_not_enrolled"}} =
               not_enrolled.conn |> post(path, body) |> json_response(403)

      assert %{"error" => %{"code" => "unauthorized"}} =
               conn
               |> put_req_header("accept", "application/json")
               |> post(path, body)
               |> json_response(401)
    end
  end

  describe "GET messages" do
    test "returns the log from a position, with the MLS fields of each row",
         %{conversation: conversation, path: path, alice: alice, bob: bob} do
      entry = %{
        commit_entry(conversation.id, alice.device_id, add: [bob.device_id])
        | client_message_id: "7df624c9-2f30-5c26-afb4-9cddcf0b6e83"
      }

      commit = entry.ciphertext

      alice.conn |> post(path, commit_body(entry)) |> json_response(201)
      settle(conversation.id, alice.device_id, entry, {:ok, nil, :appended})
      application = message_bytes(conversation.id, bob.device_id)

      bob.conn
      |> post(path, %{
        "kind" => "application",
        "ciphertext" => Base.encode64(application),
        "client_message_id" => "ef1b65ac-1e8a-5f67-8763-16540e6a6405"
      })
      |> json_response(201)

      assert %{"data" => [first, second], "meta" => meta} =
               bob.conn |> get(path) |> json_response(200)

      assert first == %{
               "id" => first["id"],
               "kind" => "commit",
               "sender_id" => alice.user_id,
               "sender_device_id" => alice.device_id,
               "message_seq" => 1,
               "epoch" => 0,
               "ciphertext" => Base.encode64(commit),
               "client_message_id" => "7df624c9-2f30-5c26-afb4-9cddcf0b6e83",
               "welcome_device_ids" => [bob.device_id],
               "removed_device_ids" => [],
               "inserted_at" => first["inserted_at"]
             }

      assert second == %{
               "id" => second["id"],
               "kind" => "application",
               "sender_id" => bob.user_id,
               "sender_device_id" => bob.device_id,
               "message_seq" => 2,
               "epoch" => 1,
               "ciphertext" => Base.encode64(application),
               "client_message_id" => "ef1b65ac-1e8a-5f67-8763-16540e6a6405",
               "inserted_at" => second["inserted_at"]
             }

      assert meta == %{"has_more" => false, "next_cursor" => 2}

      assert %{"data" => [^second]} =
               bob.conn |> get(path, %{"after" => "1"}) |> json_response(200)
    end
  end

  describe "plain text messaging is unchanged" do
    test "a plain message has the same request, answer, event and row as before",
         %{path: path, topic: topic, alice: alice} do
      response =
        alice.conn |> post(path, %{"body" => "  hello  "}) |> json_response(201)

      assert %{
               "data" => %{
                 "topic" => ^topic,
                 "event_name" => "new_msg",
                 "payload" => payload
               }
             } = response

      assert Map.keys(response["data"]) |> Enum.sort() ==
               ["event_name", "payload", "topic"]

      assert payload == %{
               "message_id" => payload["message_id"],
               "message_seq" => 1,
               "client_message_id" => nil,
               "inserted_at" => payload["inserted_at"],
               "body" => "hello",
               "user_id" => alice.user_id,
               "device_id" => alice.device_id,
               "sender_name" => alice.username
             }

      assert_receive %Phoenix.Socket.Broadcast{
        topic: ^topic,
        event: "new_msg",
        payload: ^payload
      }

      assert %{"data" => [row]} = alice.conn |> get(path) |> json_response(200)

      assert row == %{
               "id" => payload["message_id"],
               "kind" => "plain",
               "sender_id" => alice.user_id,
               "content" => "hello",
               "message_seq" => 1,
               "inserted_at" => row["inserted_at"]
             }

      assert %Message{kind: :plain, ciphertext: nil, epoch: nil} =
               Repo.get!(Message, payload["message_id"])
    end

    test "a plain message with kind plain is the same request",
         %{path: path, alice: alice} do
      assert %{"data" => %{"payload" => %{"body" => "hello"}}} =
               alice.conn
               |> post(path, %{"kind" => "plain", "body" => "hello"})
               |> json_response(201)
    end

    test "the errors of a plain message are the same as before",
         %{path: path, alice: alice} do
      assert %{
               "error" => %{
                 "code" => "invalid_request",
                 "details" => %{"body" => "must be a non-empty string"}
               }
             } =
               alice.conn |> post(path, %{"body" => "  "}) |> json_response(422)

      assert %{"error" => %{"code" => "message_too_large"}} =
               alice.conn
               |> post(path, %{"body" => String.duplicate("a", 8_193)})
               |> json_response(413)
    end

    test "a conversation that has a group takes no plain text: stale",
         %{conversation: conversation, path: path, alice: alice} do
      post_commit(alice, path, conversation)

      assert %{
               "error" => %{
                 "code" => "stale",
                 "details" => %{"security_epoch" => 1, "roster" => [_, _]}
               }
             } =
               alice.conn
               |> post(path, %{"body" => "hello"})
               |> json_response(409)
    end
  end

  # -- Helpers ----------------------------------------------------------------

  # A signed-in device of `user`: its ids and a conn that carries its token.
  defp client(conn, user, opts \\ []) do
    device_id = Ecto.UUID.generate()

    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: device_id, user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    if Keyword.get(opts, :enrolled, true) do
      enrol_device(device_id)
    else
      new_client(device_id)
    end

    %{
      user_id: user.id,
      username: user.username,
      device_id: device_id,
      conn:
        conn
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", "Bearer #{session.access_token}")
    }
  end

  # A real commit of the client, posted; the clients are brought up to date.
  defp post_commit(client, path, conversation, opts \\ []) do
    entry = commit_entry(conversation.id, client.device_id, opts)

    response =
      client.conn |> post(path, commit_body(entry)) |> json_response(201)

    settle(conversation.id, client.device_id, entry, {:ok, nil, :appended})
    response
  end

  defp conversation_member_id(conversation) do
    Repo.one!(
      from p in ConversationMember,
        where: p.conversation_id == ^conversation.id,
        select: p.user_id,
        limit: 1
    )
  end
end
