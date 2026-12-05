defmodule FamichatWeb.API.MlsDeliveryApiTest do
  @moduledoc """
  KeyPackages, the roster and Welcomes through the HTTP API, and one walk
  through the whole delivery service as two devices would use it.
  """
  use FamichatWeb.ConnCase, async: false

  import Famichat.MlsFixtures

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.MessageRateLimiter
  alias Famichat.ChatFixtures
  alias Famichat.MlsTestClient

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

    %{
      conn: conn,
      family: family,
      conversation: conversation,
      base: "/api/v1/conversations/#{conversation.id}",
      alice: client(conn, alice),
      bob: client(conn, bob)
    }
  end

  describe "POST and GET /api/v1/me/key_packages" do
    test "a device uploads KeyPackages and learns how many it has left",
         %{alice: alice} do
      assert %{"data" => %{"available" => 0, "last_resort" => false}} =
               alice.conn
               |> get("/api/v1/me/key_packages")
               |> json_response(200)

      assert %{"data" => %{"available" => 2, "last_resort" => true}} =
               alice.conn
               |> post("/api/v1/me/key_packages", %{
                 "key_packages" => [
                   Base.encode64(key_package(alice.device_id)),
                   Base.encode64(key_package(alice.device_id))
                 ],
                 "last_resort_key_package" =>
                   Base.encode64(key_package(alice.device_id))
               })
               |> json_response(201)

      assert %{"data" => %{"available" => 2, "last_resort" => true}} =
               alice.conn
               |> get("/api/v1/me/key_packages")
               |> json_response(200)
    end

    test "a change of signature key is refused with 409", %{alice: alice} do
      upload(alice, 1)

      assert %{"error" => %{"code" => "signature_key_mismatch"}} =
               alice.conn
               |> post("/api/v1/me/key_packages", %{
                 "key_packages" => [
                   Base.encode64(
                     MlsTestClient.key_package!(
                       MlsTestClient.new!(Ecto.UUID.dump!(alice.device_id))
                     )
                   )
                 ]
               })
               |> json_response(409)
    end

    test "bytes that are not a KeyPackage are refused with 422", %{alice: alice} do
      refused = fn body ->
        alice.conn
        |> post("/api/v1/me/key_packages", body)
        |> json_response(422)
        |> get_in(["error", "details"])
      end

      assert refused.(%{"key_packages" => ["not base64!"]}) ==
               %{"key_packages" => "base64"}

      assert refused.(%{"key_packages" => "x"}) == %{"key_packages" => "format"}
      assert refused.(%{}) == %{"key_packages" => "missing"}

      assert refused.(%{"key_packages" => [Base.encode64(welcome_bytes())]}) ==
               %{"key_packages" => "unexpected_wire_format"}

      # A correct clear header without a valid signature.
      assert %{"key_packages" => _code} =
               refused.(%{
                 "key_packages" => [
                   Base.encode64(key_package_bytes(signature_key()))
                 ]
               })

      assert refused.(%{"last_resort_key_package" => 7}) ==
               %{"last_resort_key_package" => "base64"}
    end

    test "needs a signed-in device", %{conn: conn} do
      conn = put_req_header(conn, "accept", "application/json")

      assert conn |> get("/api/v1/me/key_packages") |> json_response(401)
      assert conn |> post("/api/v1/me/key_packages", %{}) |> json_response(401)
    end
  end

  describe "GET /api/v1/conversations/:id/roster" do
    test "a member reads the epoch and the roster",
         %{base: base, alice: alice, bob: bob} do
      assert %{"data" => %{"security_epoch" => nil, "roster" => []}} =
               alice.conn |> get(base <> "/roster") |> json_response(200)

      upload(alice, 1)
      upload(bob, 1)

      assert %{"data" => %{"security_epoch" => nil, "roster" => roster}} =
               bob.conn |> get(base <> "/roster") |> json_response(200)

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

    test "a person who is not a member gets 404",
         %{conn: conn, base: base, family: family} do
      carol = client(conn, ChatFixtures.user_fixture(%{family_id: family.id}))

      assert %{"error" => %{"code" => "not_found"}} =
               carol.conn |> get(base <> "/roster") |> json_response(404)

      assert %{"error" => %{"code" => "not_found"}} =
               carol.conn
               |> get("/api/v1/conversations/not-a-uuid/roster")
               |> json_response(404)
    end
  end

  describe "POST /api/v1/conversations/:id/key_packages/claim" do
    test "a KeyPackage is given once; the last-resort KeyPackage is given again",
         %{base: base, alice: alice, bob: bob} do
      upload(alice, 1)
      %{key_packages: [only], last_resort: last_resort} = upload(bob, 1)

      claim = fn ->
        alice.conn
        |> post(base <> "/key_packages/claim", %{
          "device_ids" => [bob.device_id]
        })
        |> json_response(200)
        |> Map.fetch!("data")
      end

      assert claim.() == [
               %{
                 "device_id" => bob.device_id,
                 "key_package" => Base.encode64(only),
                 "last_resort" => false
               }
             ]

      for _ <- 1..2 do
        assert claim.() == [
                 %{
                   "device_id" => bob.device_id,
                   "key_package" => Base.encode64(last_resort),
                   "last_resort" => true
                 }
               ]
      end

      assert %{"data" => %{"available" => 0, "last_resort" => true}} =
               bob.conn |> get("/api/v1/me/key_packages") |> json_response(200)
    end

    test "a device that is not in the roster cannot be claimed",
         %{conn: conn, base: base, family: family, alice: alice} do
      upload(alice, 1)
      carol = client(conn, ChatFixtures.user_fixture(%{family_id: family.id}))
      upload(carol, 1)

      assert %{
               "error" => %{
                 "code" => "not_in_roster",
                 "details" => %{"device_ids" => [not_in_roster]}
               }
             } =
               alice.conn
               |> post(base <> "/key_packages/claim", %{
                 "device_ids" => [carol.device_id]
               })
               |> json_response(422)

      assert not_in_roster == carol.device_id

      # Carol is not a member, so she cannot claim here at all.
      assert %{"error" => %{"code" => "not_found"}} =
               carol.conn
               |> post(base <> "/key_packages/claim", %{
                 "device_ids" => [alice.device_id]
               })
               |> json_response(404)

      assert %{"error" => %{"code" => "invalid_request"}} =
               alice.conn
               |> post(base <> "/key_packages/claim", %{})
               |> json_response(422)
    end
  end

  describe "two devices use the delivery service" do
    test "enrol, make the group, exchange messages, and close a gap after a removal",
         %{
           conn: conn,
           conversation: conversation,
           base: base,
           alice: alice,
           bob: bob
         } do
      messages = base <> "/messages"

      # Both devices enrol: each uploads KeyPackages.
      upload(alice, 2)
      %{key_packages: bob_key_packages} = upload(bob, 2)

      # Alice sees a gap: the roster has two devices and there is no group.
      assert %{"data" => %{"security_epoch" => nil, "roster" => [_, _]}} =
               alice.conn |> get(base <> "/roster") |> json_response(200)

      # She claims a KeyPackage of Bob's device ...
      assert %{"data" => [%{"key_package" => claimed, "last_resort" => false}]} =
               alice.conn
               |> post(base <> "/key_packages/claim", %{
                 "device_ids" => [bob.device_id]
               })
               |> json_response(200)

      assert Base.decode64!(claimed) in bob_key_packages

      # ... makes the group, and sends the commit that adds Bob's device,
      # with the GroupInfo of epoch 0 and a Welcome for Bob.
      alice_mls = client(alice.device_id)
      bob_mls = client(bob.device_id)
      group_info = MlsTestClient.create_group!(alice_mls, conversation.id)

      {commit, welcome} =
        MlsTestClient.add!(alice_mls, conversation.id, [Base.decode64!(claimed)])

      assert %{"data" => %{"payload" => %{"epoch" => 0, "message_seq" => 1}}} =
               alice.conn
               |> post(messages, %{
                 "kind" => "commit",
                 "ciphertext" => Base.encode64(commit),
                 "client_message_id" => "db6ede30-6993-53f2-8266-30fe2bb9c372",
                 "group_info" => Base.encode64(group_info),
                 "welcome" => Base.encode64(welcome),
                 "welcome_device_ids" => [bob.device_id]
               })
               |> json_response(201)

      1 = MlsTestClient.merge!(alice_mls, conversation.id)

      # Bob fetches his Welcome and joins.
      assert %{"data" => [bob_welcome], "meta" => %{"next_cursor" => 1}} =
               bob.conn |> get(base <> "/welcomes") |> json_response(200)

      assert bob_welcome == %{
               "message_id" => bob_welcome["message_id"],
               "message_seq" => 1,
               "epoch" => 0,
               "sender_id" => alice.user_id,
               "sender_device_id" => alice.device_id,
               "welcome" => Base.encode64(welcome),
               "inserted_at" => bob_welcome["inserted_at"]
             }

      assert MlsTestClient.join!(
               bob_mls,
               Base.decode64!(bob_welcome["welcome"])
             ) ==
               conversation.id

      assert %{"data" => [], "meta" => %{"next_cursor" => nil}} =
               bob.conn
               |> get(base <> "/welcomes", %{"after" => "1"})
               |> json_response(200)

      # The Welcome is for Bob's device only.
      assert %{"data" => []} =
               alice.conn |> get(base <> "/welcomes") |> json_response(200)

      # They exchange messages in epoch 1, and each reads the other's.
      for {from, to, id} <- [
            {alice, bob, "36635a30-fc70-57ec-83fa-27579571df0e"},
            {bob, alice, "4b898b35-b376-5177-81f9-f16f751fef40"},
            {alice, bob, "1f93f175-fbf4-5da8-93bc-771d086eb1c2"}
          ] do
        text = "message " <> id
        ciphertext = message_bytes(conversation.id, from.device_id, text)

        assert %{
                 "data" => %{
                   "payload" => %{"kind" => "application", "epoch" => 1}
                 }
               } =
                 from.conn
                 |> post(messages, %{
                   "kind" => "application",
                   "ciphertext" => Base.encode64(ciphertext),
                   "client_message_id" => id
                 })
                 |> json_response(201)

        assert {:application, ^text} =
                 MlsTestClient.process!(
                   client(to.device_id),
                   conversation.id,
                   ciphertext
                 )
      end

      # Bob's device is revoked. Alice's next message is stale, and the answer
      # shows the gap: the roster no longer has Bob's device.
      assert {:ok, :revoked} =
               Sessions.revoke_device(bob.user_id, bob.device_id)

      assert %{
               "error" => %{
                 "code" => "stale",
                 "details" => %{"security_epoch" => 1, "roster" => roster}
               }
             } =
               alice.conn
               |> post(messages, %{
                 "kind" => "application",
                 "ciphertext" =>
                   Base.encode64(application_bytes(conversation.id, 1)),
                 "client_message_id" => "51113092-6562-559a-b980-04a7ef04b6ed"
               })
               |> json_response(409)

      assert roster == [
               %{"device_id" => alice.device_id, "user_id" => alice.user_id}
             ]

      # Alice closes the gap with a commit that removes the device.
      removal =
        MlsTestClient.remove!(alice_mls, conversation.id, [
          MlsTestClient.signature_key!(bob_mls)
        ])

      assert %{"data" => %{"payload" => %{"epoch" => 1}}} =
               alice.conn
               |> post(messages, %{
                 "kind" => "commit",
                 "ciphertext" => Base.encode64(removal),
                 "client_message_id" => "f09c9d4d-95df-5c73-b112-57d966759514",
                 "removed_device_ids" => [bob.device_id]
               })
               |> json_response(201)

      2 = MlsTestClient.merge!(alice_mls, conversation.id)

      # The conversation is open again, in epoch 2.
      assert %{"data" => %{"payload" => %{"epoch" => 2, "message_seq" => 6}}} =
               alice.conn
               |> post(messages, %{
                 "kind" => "application",
                 "ciphertext" =>
                   Base.encode64(
                     message_bytes(conversation.id, alice.device_id)
                   ),
                 "client_message_id" => "51113092-6562-559a-b980-04a7ef04b6ed"
               })
               |> json_response(201)

      # The log, as any member reads it from the start.
      assert %{"data" => log} =
               alice.conn |> get(messages) |> json_response(200)

      assert Enum.map(log, &{&1["message_seq"], &1["kind"], &1["epoch"]}) == [
               {1, "commit", 0},
               {2, "application", 1},
               {3, "application", 1},
               {4, "application", 1},
               {5, "commit", 1},
               {6, "application", 2}
             ]

      # The revoked device can no longer read its Welcomes.
      revoked =
        conn
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", bob.authorization)
        |> get(base <> "/welcomes")

      assert revoked.status in [401, 403]

      # Alice unsends her last message (MSG-09). The tombstone keeps its
      # client message id, so her device can end the outgoing message with
      # that id (rule E3 of the client core).
      last = "51113092-6562-559a-b980-04a7ef04b6ed"

      assert %{"data" => %{"kind" => "tombstone", "client_message_id" => ^last}} =
               alice.conn
               |> delete(messages <> "/6")
               |> json_response(200)

      assert %{"kind" => "tombstone", "client_message_id" => ^last} =
               alice.conn
               |> get(messages)
               |> json_response(200)
               |> Map.fetch!("data")
               |> List.last()

      # A retry of the erased message is a repeat: 200 and the tombstone.
      assert %{
               "data" => %{
                 "payload" => %{
                   "kind" => "tombstone",
                   "message_seq" => 6,
                   "client_message_id" => ^last
                 }
               }
             } =
               alice.conn
               |> post(messages, %{
                 "kind" => "application",
                 "ciphertext" =>
                   Base.encode64(
                     message_bytes(conversation.id, alice.device_id)
                   ),
                 "client_message_id" => last
               })
               |> json_response(200)
    end
  end

  # -- Helpers ----------------------------------------------------------------

  # A signed-in device of `user` that has not enrolled yet.
  defp client(conn, user) do
    device_id = Ecto.UUID.generate()

    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: device_id, user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    authorization = "Bearer #{session.access_token}"

    new_client(device_id)

    %{
      user_id: user.id,
      device_id: device_id,
      authorization: authorization,
      conn:
        conn
        |> put_req_header("accept", "application/json")
        |> put_req_header("authorization", authorization)
    }
  end

  defp upload(client, count) do
    key_packages = for _ <- 1..count, do: key_package(client.device_id)
    last_resort = key_package(client.device_id)

    client.conn
    |> post("/api/v1/me/key_packages", %{
      "key_packages" => Enum.map(key_packages, &Base.encode64/1),
      "last_resort_key_package" => Base.encode64(last_resort)
    })
    |> json_response(201)

    %{key_packages: key_packages, last_resort: last_resort}
  end
end
