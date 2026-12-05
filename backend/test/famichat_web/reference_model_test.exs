defmodule FamichatWeb.ReferenceModelTest do
  @moduledoc """
  Drives the REST API with random lists of operations and judges every
  answer with a small reference model of the register's rules.

  The model is the state machine from the requirements review, cut down to
  the operations that exist today: start a direct conversation, send an
  encrypted message (sometimes repeating a client message id; the first one
  posts the commit that starts the group), read the log after a seq, read as a person outside the conversation, and list my
  conversations. Each new feature PR adds its operations here, so the model
  grows with the register.

  Not modelled yet: SIG-05 "my own message is not unread" (a known failure,
  see chat_read_controller_test.exs).
  """
  use FamichatWeb.ConnCase, async: false
  use ExUnitProperties

  alias Famichat.Auth.Sessions
  alias Famichat.{ChatFixtures, MlsFixtures}

  @people 0..2
  @cids 0..2

  # --- operations ---------------------------------------------------------

  defp operation do
    one_of([
      tuple({constant(:start), integer(@people), integer(@people), boolean()}),
      tuple(
        {constant(:send), integer(@people), integer(@people), integer(@cids)}
      ),
      tuple(
        {constant(:send), integer(@people), integer(@people), integer(@cids)}
      ),
      tuple(
        {constant(:read), integer(@people), integer(@people), integer(0..6)}
      ),
      tuple({constant(:outsider_read), integer(@people)}),
      tuple({constant(:list), integer(@people)})
    ])
  end

  # --- the world: one family, three people, one device each ---------------

  defp new_world do
    family = ChatFixtures.family_fixture()

    people =
      for n <- @people do
        user =
          ChatFixtures.user_fixture(%{
            family_id: family.id,
            username: "model_#{n}_#{System.unique_integer([:positive])}"
          })

        device_id = Ecto.UUID.generate()

        {:ok, session} =
          Sessions.start_session(
            user,
            %{id: device_id, user_agent: "model", ip: "127.0.0.1"},
            remember_device?: true
          )

        MlsFixtures.enrol_device(device_id)
        %{id: user.id, token: session.access_token, device_id: device_id}
      end

    %{people: List.to_tuple(people), cids: cid_table()}
  end

  # A small pool of client message ids per person makes repeats common.
  defp cid_table do
    for p <- @people, c <- @cids, into: %{}, do: {{p, c}, Ecto.UUID.generate()}
  end

  defp person(world, n), do: elem(world.people, n)

  defp api(world, n, method, path, body \\ nil) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json")
      |> put_req_header("authorization", "Bearer #{person(world, n).token}")

    conn =
      case method do
        :get -> get(conn, path)
        :post -> post(conn, path, body)
      end

    {conn.status, Jason.decode!(conn.resp_body)}
  end

  # --- the model ----------------------------------------------------------

  defp pair(a, b), do: {min(a, b), max(a, b)}

  defp new_model, do: %{conversations: %{}, entries: %{}}

  # Returns the next model, or raises with what the API did wrong.
  # `upcase?` sends the other person's id in upper case: the same id.
  defp step(world, model, {:start, a, b, upcase?}) do
    other = person(world, b).id
    other = if upcase?, do: String.upcase(other), else: other

    {status, body} =
      api(world, a, :post, ~p"/api/v1/conversations", %{
        # lexicon:allow participant the request field name today; renamed in PR 1
        "participant_id" => other
      })

    if a == b do
      assert status == 403, "starting a conversation with myself: #{status}"
      model
    else
      assert status == 201,
             "start #{inspect({a, b})}: #{status} #{inspect(body)}"

      started(model, pair(a, b), body["conversation_id"])
    end
  end

  defp step(world, model, {:send, a, b, c}) do
    case model.conversations[pair(a, b)] do
      id when is_binary(id) and a != b -> send_message(world, model, id, a, c)
      _ -> model
    end
  end

  defp step(world, model, {:read, a, b, after_seq}) do
    case model.conversations[pair(a, b)] do
      id when is_binary(id) and a != b ->
        read_after(world, model, id, a, after_seq)

      _ ->
        model
    end
  end

  defp step(world, model, {:outsider_read, n}) do
    for {{a, b}, id} <- model.conversations, n not in [a, b] do
      {status, _} =
        api(world, n, :get, ~p"/api/v1/conversations/#{id}/messages")

      assert status == 404,
             "MEM-07: a person outside the conversation read it (#{status})"
    end

    model
  end

  defp step(world, model, {:list, n}) do
    {200, body} = api(world, n, :get, ~p"/api/v1/me/conversations")

    listed =
      for c <- body["data"],
          c["conversation_type"] == "direct",
          into: MapSet.new(),
          do: c["id"]

    expected =
      for {{a, b}, id} <- model.conversations,
          n in [a, b],
          into: MapSet.new(),
          do: id

    assert listed == expected,
           "CNV-05: my conversation list differs from the model"

    model
  end

  defp started(model, pair, id) do
    case model.conversations[pair] do
      nil ->
        refute id in Map.values(model.conversations),
               "CNV-01: a new pair got another pair's conversation"

        put_in(model, [:conversations, pair], id)

      existing ->
        assert id == existing, "CNV-01: a second 1:1 for the same pair"
        model
    end
  end

  # The first message of a conversation: the sender's device first posts
  # the commit that starts the group, as the client core does.
  defp send_message(world, model, id, a, c) do
    model =
      case Map.get(model.entries, id, []) do
        [] -> start_group(world, model, id, a)
        _ -> model
      end

    send_encrypted(world, model, id, a, c)
  end

  defp start_group(world, model, id, a) do
    device_id = person(world, a).device_id
    entry = MlsFixtures.commit_entry(id, device_id)

    {status, body} =
      api(
        world,
        a,
        :post,
        ~p"/api/v1/conversations/#{id}/messages",
        MlsFixtures.commit_body(entry)
      )

    assert status == 201,
           "MSG-01: first commit failed: #{status} #{inspect(body)}"

    MlsFixtures.settle(id, device_id, entry, {:ok, nil, :appended})

    seq = get_in(body, ["data", "payload", "message_seq"])
    assert seq == 1, "MSG-03: the first commit got seq #{inspect(seq)}"

    commit = %{
      seq: 1,
      sender: a,
      cid: entry.client_message_id,
      kind: "commit",
      bytes: Base.encode64(entry.ciphertext)
    }

    put_in(model, [:entries, id], [commit])
  end

  defp send_encrypted(world, model, id, a, c) do
    cid = world.cids[{a, c}]
    entries = Map.get(model.entries, id, [])
    request = MlsFixtures.application_body(id, client_message_id: cid)

    {status, body} =
      api(world, a, :post, ~p"/api/v1/conversations/#{id}/messages", request)

    assert status in [200, 201],
           "MSG-01: send failed: #{status} #{inspect(body)}"

    seq = get_in(body, ["data", "payload", "message_seq"])

    case Enum.find(entries, &(&1.sender == a and &1.cid == cid)) do
      nil ->
        assert seq == length(entries) + 1,
               "MSG-03: new message got seq #{inspect(seq)}, expected #{length(entries) + 1}"

        entry = %{
          seq: seq,
          sender: a,
          cid: cid,
          kind: "application",
          bytes: request["ciphertext"]
        }

        put_in(model, [:entries, id], entries ++ [entry])

      earlier ->
        assert seq == earlier.seq,
               "MSG-02: a repeated client message id made a new message (seq #{inspect(seq)}, first was #{earlier.seq})"

        model
    end
  end

  defp read_after(world, model, id, a, after_seq) do
    {status, body} = api(world, a, :get, read_path(id, after_seq))
    assert status == 200, "MSG-04: read failed: #{status}"

    got =
      Enum.map(
        body["data"],
        &{&1["message_seq"], &1["sender_id"], &1["kind"], &1["ciphertext"]}
      )

    expected =
      for e <- Map.get(model.entries, id, []), e.seq > after_seq do
        {e.seq, person(world, e.sender).id, e.kind, e.bytes}
      end

    assert got == expected,
           "MSG-04: catch-up after #{after_seq} differs from the model"

    model
  end

  # `after` must be a positive seq; reading from the start leaves it out.
  defp read_path(id, 0), do: ~p"/api/v1/conversations/#{id}/messages?limit=100"

  defp read_path(id, after_seq),
    do: ~p"/api/v1/conversations/#{id}/messages?after=#{after_seq}&limit=100"

  # --- the property -------------------------------------------------------

  @tag req: [
         "MSG-01",
         "MSG-02",
         "MSG-03",
         "MSG-04",
         "CNV-01",
         "CNV-05",
         "MEM-07"
       ]
  property "the API agrees with the reference model for any order of operations" do
    check all(ops <- list_of(operation(), max_length: 25), max_runs: 60) do
      world = new_world()
      Enum.reduce(ops, new_model(), &step(world, &2, &1))
    end
  end
end
