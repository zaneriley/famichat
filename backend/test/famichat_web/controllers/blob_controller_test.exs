defmodule FamichatWeb.API.BlobControllerTest do
  @moduledoc """
  The blob routes over HTTP (ATT-01, ATT-02): make a blob, upload its
  segments as raw bytes, name it in a message, download it.
  """
  use FamichatWeb.ConnCase, async: false

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.MessageRateLimiter
  alias Famichat.{ChatFixtures, MlsFixtures}

  @segment 1_048_592

  setup do
    family = ChatFixtures.family_fixture()
    ann = ChatFixtures.user_fixture(%{family_id: family.id})
    ben = ChatFixtures.user_fixture(%{family_id: family.id})

    stranger =
      ChatFixtures.user_fixture(%{family_id: ChatFixtures.family_fixture().id})

    conversation =
      ChatFixtures.conversation_fixture(%{
        family_id: family.id,
        conversation_type: :direct,
        user1: ann,
        user2: ben
      })

    [ann_s, ben_s, stranger_s] = Enum.map([ann, ben, stranger], &session/1)
    MlsFixtures.enrol_device(ann_s.device_id)
    MlsFixtures.start_group!(conversation.id, ann)

    %{
      ann: authed(ann_s),
      ben: authed(ben_s),
      stranger: authed(stranger_s),
      conversation: conversation
    }
  end

  defp session(user) do
    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "blob-test", ip: "127.0.0.1"},
        remember_device?: true
      )

    session
  end

  defp authed(session),
    do:
      build_conn()
      |> put_req_header("authorization", "Bearer #{session.access_token}")

  defp put_bytes(conn, path, bytes) do
    conn
    |> put_req_header("content-type", "application/octet-stream")
    |> put(path, bytes)
  end

  @tag req: ["ATT-12"]
  test "a movie's copy in 16 pieces goes past the message limit, a plain message does not",
       %{ann: ann, conversation: c} do
    MessageRateLimiter.reset_for_test()

    blob = fn ->
      %{"data" => %{"id" => id}} =
        ann
        |> post("/api/v1/conversations/#{c.id}/blobs", %{"size" => 16})
        |> json_response(201)

      assert ann
             |> put_bytes("/api/v1/blobs/#{id}/segments/0", <<0::128>>)
             |> response(204)

      id
    end

    message = MlsFixtures.application_body(c.id)

    assert ann
           |> post("/api/v1/conversations/#{c.id}/messages", message)
           |> json_response(201)

    # The display copy, 16 pieces and the file: 18 blobs and 18 follows
    # in a moment, more than the 20 messages a device sends in 10 s.
    for _ <- 1..18 do
      follow =
        c.id
        |> MlsFixtures.application_body()
        |> Map.merge(%{
          "blob_ids" => [blob.()],
          "follows" => message["client_message_id"]
        })

      assert ann
             |> post("/api/v1/conversations/#{c.id}/messages", follow)
             |> json_response(201)
    end

    # Plain messages keep their own limit: 1 is sent, 19 more go, then 429.
    for _ <- 1..19 do
      assert ann
             |> post(
               "/api/v1/conversations/#{c.id}/messages",
               MlsFixtures.application_body(c.id)
             )
             |> json_response(201)
    end

    assert %{"error" => %{"code" => "rate_limited"}} =
             ann
             |> post(
               "/api/v1/conversations/#{c.id}/messages",
               MlsFixtures.application_body(c.id)
             )
             |> json_response(429)
  end

  @tag req: ["ATT-01", "ATT-02"]
  test "make, upload, send, download", %{
    ann: ann,
    ben: ben,
    stranger: stranger,
    conversation: c
  } do
    size = @segment + 100

    %{"data" => %{"id" => id, "segments" => 2, "segment_bytes" => @segment}} =
      ann
      |> post("/api/v1/conversations/#{c.id}/blobs", %{"size" => size})
      |> json_response(201)

    first = :crypto.strong_rand_bytes(@segment)
    last = :crypto.strong_rand_bytes(100)

    assert ann
           |> put_bytes("/api/v1/blobs/#{id}/segments/0", first)
           |> response(204)

    assert ann
           |> put_bytes("/api/v1/blobs/#{id}/segments/1", last)
           |> response(204)

    assert ann
           |> put_bytes("/api/v1/blobs/#{id}/segments/1", last)
           |> response(204)

    assert %{"error" => %{"code" => "segment_conflict"}} =
             ann
             |> put_bytes("/api/v1/blobs/#{id}/segments/1", <<0::800>>)
             |> json_response(409)

    assert %{"error" => %{"code" => "invalid_segment"}} =
             ann
             |> put_bytes("/api/v1/blobs/#{id}/segments/2", <<0::800>>)
             |> json_response(422)

    assert ben
           |> put_bytes("/api/v1/blobs/#{id}/segments/1", last)
           |> json_response(404)

    assert ann
           |> put_bytes("/api/v1/blobs/#{id}/segments/0", first <> <<0>>)
           |> json_response(413)

    # Not yet named by a message: nobody reads it.
    assert ben |> get("/api/v1/blobs/#{id}/segments/0") |> json_response(404)

    body = Map.put(MlsFixtures.application_body(c.id), "blob_ids", [id])

    assert ann
           |> post("/api/v1/conversations/#{c.id}/messages", body)
           |> json_response(201)

    for reader <- [ann, ben] do
      # As the browser asks (attachments.js).
      conn =
        reader
        |> put_req_header("accept", "application/octet-stream")
        |> get("/api/v1/blobs/#{id}/segments/0")

      assert response(conn, 200) == first

      assert get_resp_header(conn, "content-type") == [
               "application/octet-stream"
             ]

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert reader |> get("/api/v1/blobs/#{id}/segments/1") |> response(200) ==
               last
    end

    missing =
      stranger |> get("/api/v1/blobs/#{id}/segments/0") |> json_response(404)

    unknown =
      ann
      |> get("/api/v1/blobs/#{Ecto.UUID.generate()}/segments/0")
      |> json_response(404)

    assert missing == unknown
  end

  @tag req: "ATT-01"
  test "a message that names a blob it cannot tie is refused and stored nowhere",
       %{ann: ann, ben: ben, conversation: c} do
    %{"data" => %{"id" => id}} =
      ben
      |> post("/api/v1/conversations/#{c.id}/blobs", %{"size" => 100})
      |> json_response(201)

    # Another device's blob.
    body = Map.put(MlsFixtures.application_body(c.id), "blob_ids", [id])

    assert %{"error" => %{"code" => "invalid_request"}} =
             ann
             |> post("/api/v1/conversations/#{c.id}/messages", body)
             |> json_response(422)

    refute Famichat.Repo.get_by(Famichat.Chat.Message,
             client_message_id: body["client_message_id"]
           )
  end

  @tag req: ["ATT-01", "ATT-04"]
  test "a bad size, a stranger and an oversized blob are refused",
       %{ann: ann, stranger: stranger, conversation: c} do
    path = "/api/v1/conversations/#{c.id}/blobs"
    assert ann |> post(path, %{"size" => "big"}) |> json_response(422)
    assert ann |> post(path, %{}) |> json_response(422)
    assert stranger |> post(path, %{"size" => 100}) |> json_response(404)

    assert %{"error" => %{"code" => "blob_too_large"}} =
             ann |> post(path, %{"size" => 1_000_000_000}) |> json_response(413)
  end
end
