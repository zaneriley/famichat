defmodule FamichatWeb.API.GroupApiTest do
  @moduledoc """
  The group routes: start, read, rename, close, add, remove, role, leave.
  The rules live in `Famichat.Chat.Membership` and
  `Famichat.Chat.ConversationService` (tested there); this checks each route answers
  with the right status and body.
  """
  use FamichatWeb.ConnCase, async: true

  alias Famichat.Auth.Sessions
  alias Famichat.{ChatFixtures, MlsFixtures}

  setup %{conn: conn} do
    family = ChatFixtures.family_fixture()

    [ann, ben, cat] =
      for name <- ~w(ann_g ben_g cat_g),
          do: ChatFixtures.user_fixture(%{family_id: family.id, username: name})

    %{conn: conn, ann: ann, ben: ben, cat: cat}
  end

  defp as(conn, user) do
    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    conn
    |> recycle()
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{session.access_token}")
  end

  # A signed-in device of `user` with a real MLS client: a conn with its
  # token, and the body of an encrypted message at the group's epoch.
  defp as_enrolled_device(conn, user) do
    device_id = Ecto.UUID.generate()

    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: device_id, user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    MlsFixtures.enrol_device(device_id)

    conn
    |> recycle()
    |> put_req_header("accept", "application/json")
    |> put_req_header("authorization", "Bearer #{session.access_token}")
  end

  defp start_group(conn, ann, members) do
    conn
    |> as(ann)
    |> post(~p"/api/v1/conversations", %{
      type: "group",
      name: "Cousins",
      member_ids: Enum.map(members, & &1.id)
    })
    |> json_response(201)
  end

  defp roles(body),
    do: Map.new(body["members"], &{&1["username"], &1["role"]})

  @tag req: "CNV-02"
  test "with no family_id, a person in two families starts it in the last-used one",
       %{conn: conn, ann: ann} do
    other = ChatFixtures.family_fixture()
    ChatFixtures.membership_fixture(ann, other, :member)

    ann
    |> Ecto.Changeset.change(last_active_family_id: other.id)
    |> Famichat.Repo.update!()

    %{"id" => id} = start_group(conn, ann, [])

    assert Famichat.Repo.get!(Famichat.Chat.Conversation, id).family_id ==
             other.id
  end

  @tag req: ["CNV-02", "CNV-06"]
  test "start a group, then read it", %{conn: conn, ann: ann, ben: ben} do
    body = start_group(conn, ann, [ben])

    assert body["conversation_type"] == "group"
    assert body["name"] == "Cousins"
    assert body["my_role"] == "admin"
    assert roles(body) == %{"ann_g" => "admin", "ben_g" => "member"}

    read =
      conn
      |> as(ben)
      |> get(~p"/api/v1/conversations/#{body["id"]}")
      |> json_response(200)

    assert read["my_role"] == "member"
    assert roles(read) == roles(body)
  end

  @tag req: "CNV-06"
  test "a person who is not a member gets the same 404 as a missing id",
       %{conn: conn, ann: ann, ben: ben, cat: cat} do
    id = start_group(conn, ann, [ben])["id"]

    for path <- [
          ~p"/api/v1/conversations/#{id}",
          ~p"/api/v1/conversations/#{Ecto.UUID.generate()}"
        ] do
      assert %{"error" => %{"code" => "not_found"}} =
               conn |> as(cat) |> get(path) |> json_response(404)
    end
  end

  @tag req: ["MEM-01", "MEM-02", "MEM-04"]
  test "an admin adds, promotes and removes; a member cannot",
       %{conn: conn, ann: ann, ben: ben, cat: cat} do
    id = start_group(conn, ann, [ben])["id"]

    assert %{"error" => %{"code" => "not_admin"}} =
             conn
             |> as(ben)
             |> post(~p"/api/v1/conversations/#{id}/members", %{user_id: cat.id})
             |> json_response(403)

    added =
      conn
      |> as(ann)
      |> post(~p"/api/v1/conversations/#{id}/members", %{user_id: cat.id})
      |> json_response(201)

    assert roles(added)["cat_g"] == "member"

    promoted =
      conn
      |> as(ann)
      |> put(~p"/api/v1/conversations/#{id}/members/#{cat.id}", %{role: "admin"})
      |> json_response(200)

    assert roles(promoted)["cat_g"] == "admin"

    removed =
      conn
      |> as(cat)
      |> delete(~p"/api/v1/conversations/#{id}/members/#{ben.id}")
      |> json_response(200)

    refute Map.has_key?(roles(removed), "ben_g")
  end

  @tag req: ["MEM-03", "MEM-04"]
  test "the last admin cannot step down, but can leave",
       %{conn: conn, ann: ann, ben: ben} do
    id = start_group(conn, ann, [ben])["id"]

    assert %{"error" => %{"code" => "last_admin"}} =
             conn
             |> as(ann)
             |> put(~p"/api/v1/conversations/#{id}/members/#{ann.id}", %{
               role: "member"
             })
             |> json_response(409)

    assert conn
           |> as(ann)
           |> post(~p"/api/v1/conversations/#{id}/leave")
           |> response(204)

    read =
      conn
      |> as(ben)
      |> get(~p"/api/v1/conversations/#{id}")
      |> json_response(200)

    assert roles(read) == %{"ben_g" => "admin"}
  end

  @tag req: "CNV-02"
  test "a group with a person outside the family is refused",
       %{conn: conn, ann: ann} do
    stranger = ChatFixtures.user_fixture()

    assert %{"error" => %{"code" => "not_in_family"}} =
             conn
             |> as(ann)
             |> post(~p"/api/v1/conversations", %{
               type: "group",
               name: "X",
               member_ids: [stranger.id]
             })
             |> json_response(422)
  end

  @tag req: "MEM-05"
  test "the messages route gives each change as a system row",
       %{conn: conn, ann: ann, ben: ben, cat: cat} do
    group = start_group(conn, ann, [ben])

    conn
    |> as(ann)
    |> post(~p"/api/v1/conversations/#{group["id"]}/members", %{user_id: cat.id})
    |> json_response(201)

    conn
    |> as(ben)
    |> post(~p"/api/v1/conversations/#{group["id"]}/leave")
    |> response(204)

    rows =
      conn
      |> as(cat)
      |> get(~p"/api/v1/conversations/#{group["id"]}/messages")
      |> json_response(200)
      |> Map.fetch!("data")

    assert [
             %{"kind" => "system", "event" => "added", "message_seq" => 3} =
               added,
             %{"kind" => "system", "event" => "left", "message_seq" => 4} = left
           ] = rows

    assert {added["sender_id"], added["subject_id"]} == {ann.id, cat.id}
    assert {left["sender_id"], left["subject_id"]} == {ben.id, ben.id}
  end

  @tag req: ["CNV-07", "MEM-05"]
  test "an admin renames with PATCH; a member gets 403; a bad name 422",
       %{conn: conn, ann: ann, ben: ben} do
    id = start_group(conn, ann, [ben])["id"]
    path = ~p"/api/v1/conversations/#{id}"

    assert %{"name" => "Trip"} =
             conn
             |> as(ann)
             |> patch(path, %{name: "Trip"})
             |> json_response(200)

    assert %{"error" => %{"code" => "not_admin"}} =
             conn |> as(ben) |> patch(path, %{name: "X"}) |> json_response(403)

    assert %{"error" => %{"code" => "invalid_parameters"}} =
             conn |> as(ann) |> patch(path, %{name: " "}) |> json_response(422)

    assert [%{"event" => "renamed", "subject_id" => nil} = row] =
             conn
             |> as(ben)
             |> get(~p"/api/v1/conversations/#{id}/messages")
             |> json_response(200)
             |> Map.fetch!("data")
             |> Enum.filter(&(&1["event"] == "renamed"))

    assert row["sender_id"] == ann.id
  end

  @tag req: ["CNV-11", "MEM-05"]
  test "an admin closes with DELETE; then a send gets 409 conversation_closed",
       %{conn: conn, ann: ann, ben: ben} do
    id = start_group(conn, ann, [ben])["id"]
    path = ~p"/api/v1/conversations/#{id}"
    # Ben's first message starts the group's MLS group.
    MlsFixtures.send_encrypted!(id, ben)

    assert %{"error" => %{"code" => "not_admin"}} =
             conn |> as(ben) |> delete(path) |> json_response(403)

    assert %{"closed_at" => closed_at} =
             conn |> as(ann) |> delete(path) |> json_response(200)

    assert is_binary(closed_at)

    assert %{"error" => %{"code" => "conversation_closed"}} =
             conn |> as(ann) |> delete(path) |> json_response(409)

    assert %{"error" => %{"code" => "conversation_closed"}} =
             conn
             |> as_enrolled_device(ben)
             |> post(
               ~p"/api/v1/conversations/#{id}/messages",
               MlsFixtures.application_body(id)
             )
             |> json_response(409)

    assert %{"closed_at" => ^closed_at} =
             conn |> as(ben) |> get(path) |> json_response(200)
  end

  @tag req: ["CNV-06", "CNV-08", "CNV-09", "CNV-10"]
  test "PATCH settings changes only mine; the read shows only mine",
       %{conn: conn, ann: ann, ben: ben, cat: cat} do
    id = start_group(conn, ann, [ben])["id"]
    path = ~p"/api/v1/conversations/#{id}/settings"
    until = DateTime.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    assert %{"my_settings" => %{"pinned" => true, "archived" => false}} =
             conn
             |> as(ben)
             |> patch(path, %{pinned: true})
             |> json_response(200)

    assert %{"my_settings" => %{"muted_until" => muted_until}} =
             conn
             |> as(ben)
             |> patch(path, %{muted_until: until})
             |> json_response(200)

    assert {:ok, _, _} = DateTime.from_iso8601(muted_until)

    assert %{"my_settings" => %{"archived" => true, "pinned" => false}} =
             conn
             |> as(ben)
             |> patch(path, %{archived: true})
             |> json_response(200)

    read =
      conn
      |> as(ann)
      |> get(~p"/api/v1/conversations/#{id}")
      |> json_response(200)

    assert read["my_settings"] ==
             %{"archived" => false, "pinned" => false, "muted_until" => nil}

    assert Enum.all?(
             read["members"],
             &(Map.keys(&1) == ["id", "role", "username"])
           )

    assert %{"error" => %{"code" => "invalid_parameters"}} =
             conn
             |> as(ben)
             |> patch(path, %{archived: true, pinned: true})
             |> json_response(422)

    assert %{"error" => %{"code" => "not_found"}} =
             conn
             |> as(cat)
             |> patch(path, %{pinned: true})
             |> json_response(404)
  end

  @tag req: ["CNV-05", "CNV-10"]
  test "my list shows pinned conversations first, each with my settings",
       %{conn: conn, ann: ann, ben: ben} do
    first = start_group(conn, ann, [ben])["id"]
    second = start_group(conn, ann, [ben])["id"]

    conn
    |> as(ann)
    |> patch(~p"/api/v1/conversations/#{first}/settings", %{pinned: true})
    |> json_response(200)

    list =
      conn
      |> as(ann)
      |> get(~p"/api/v1/me/conversations")
      |> json_response(200)
      |> Map.fetch!("data")

    groups = Enum.filter(list, &(&1["id"] in [first, second]))
    assert Enum.map(groups, & &1["id"]) == [first, second]
    assert hd(list)["id"] == first
    assert Enum.all?(list, &is_map(&1["my_settings"]))
  end

  @tag req: "MSG-09"
  test "DELETE a message unsends it; the conversation hears entry_erased",
       %{conn: conn, ann: ann, ben: ben, cat: cat} do
    id = start_group(conn, ann, [ben])["id"]
    FamichatWeb.Endpoint.subscribe("message:group:#{id}")

    MlsFixtures.send_encrypted!(id, ben)

    %{"data" => %{"payload" => %{"message_seq" => message_seq}}} =
      conn
      |> as_enrolled_device(ben)
      |> post(
        ~p"/api/v1/conversations/#{id}/messages",
        MlsFixtures.application_body(id)
      )
      |> json_response(201)

    path = ~p"/api/v1/conversations/#{id}/messages/#{message_seq}"

    assert %{"error" => %{"code" => "not_sender"}} =
             conn |> as(ann) |> delete(path) |> json_response(403)

    assert %{"error" => %{"code" => "not_found"}} =
             conn |> as(cat) |> delete(path) |> json_response(404)

    assert %{"data" => %{"message_seq" => seq}} =
             conn |> as(ben) |> delete(path) |> json_response(200)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "entry_erased",
      payload: %{"message_seq" => ^seq}
    }

    assert %{"data" => %{"message_seq" => ^seq}} =
             conn |> as(ben) |> delete(path) |> json_response(200)

    rows =
      conn
      |> as(ann)
      |> get(~p"/api/v1/conversations/#{id}/messages")
      |> json_response(200)
      |> Map.fetch!("data")

    assert %{"kind" => "tombstone"} =
             row = Enum.find(rows, &(&1["message_seq"] == seq))

    assert Map.keys(row) |> Enum.sort() == [
             "client_message_id",
             "id",
             "inserted_at",
             "kind",
             "message_seq"
           ]
  end
end
