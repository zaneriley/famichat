defmodule FamichatWeb.HomeLiveSendTest do
  @moduledoc """
  The chat page and reliable sending.

  The browser hook sends messages (see `assets/js/outbox.js`). These tests
  cover the server part of the page: it must not keep a copy of the input,
  and it must show messages in the order of the conversation log.
  """
  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.MessageService
  alias Famichat.ChatFixtures
  alias Famichat.CoreHost
  alias FamichatWeb.API.MessageController
  alias FamichatWeb.SessionKeys

  setup %{conn: conn} do
    Famichat.Accounts.FirstRun.force_bootstrapped!()
    on_exit(fn -> Famichat.Accounts.FirstRun.reset_cache() end)

    family = ChatFixtures.family_fixture()
    user = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
    other = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
    ChatFixtures.membership_fixture(user, family, :member)
    ChatFixtures.membership_fixture(other, family, :member)

    # Without a passkey HomeLive redirects to /setup.
    Famichat.Repo.insert!(%Famichat.Accounts.Passkey{
      user_id: user.id,
      credential_id: :crypto.strong_rand_bytes(32),
      public_key: :crypto.strong_rand_bytes(32),
      sign_count: 0
    })

    conversation =
      ChatFixtures.conversation_fixture(%{
        conversation_type: :family,
        family: family
      })

    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    conn =
      conn
      |> Plug.Test.init_test_session(%{})
      |> Plug.Conn.put_session(SessionKeys.access_token(), session.access_token)

    {:ok, view, _html} = live(conn, "/en")
    assert_push_event(view, "connect_channel", %{channel_token: _})

    render_hook(view, "channel_joined", %{
      "topic" => "message:family:#{conversation.id}"
    })

    %{view: view, user: user, other: other, conversation: conversation}
  end

  defp store!(conversation, sender, text) do
    {:ok, message} =
      MessageService.send_message(%{
        conversation_id: conversation.id,
        sender_id: sender.id,
        content: text
      })

    message
  end

  defp broadcast_payload(message, sender) do
    %{
      "message_id" => message.id,
      "message_seq" => message.message_seq,
      "body" => message.content,
      "user_id" => sender.id,
      "sender_name" => sender.username,
      "timestamp" => DateTime.to_iso8601(message.inserted_at)
    }
  end

  defp shown_bodies(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#messages-list [data-role=message] p")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "the message form" do
    test "the server keeps no copy of the input", %{view: view} do
      html = render(view)
      form = html |> LazyHTML.from_fragment() |> LazyHTML.query("#message-form")

      assert LazyHTML.attribute(form, "phx-submit") == []
      assert LazyHTML.attribute(form, "phx-change") == []

      input = LazyHTML.query(form, "#message-input")
      assert LazyHTML.attribute(input, "phx-keyup") == []
      assert LazyHTML.attribute(input, "phx-debounce") == []

      # A disabled submit button makes the browser ignore Enter.
      button = LazyHTML.query(form, "#send-message-button")
      assert LazyHTML.attribute(button, "disabled") == []
    end

    test "an old page's submit sends the text in the form, not an older keyup text",
         %{view: view} do
      render_hook(view, "update-message", %{"value" => "hi dad"})
      render_hook(view, "send-message", %{"value" => "second line"})

      assert_push_event(view, "send_message", %{"body" => "second line"})
    end

    test "an old page's blank submit sends nothing, also after a keyup with text",
         %{view: view} do
      render_hook(view, "update-message", %{"value" => "hello from grandpa"})
      render_hook(view, "send-message", %{"value" => "   "})

      refute_push_event(view, "send_message", _)
    end
  end

  describe "order of shown messages" do
    test "a broadcast that arrives early does not go before an older message",
         %{view: view, user: user, other: other, conversation: conversation} do
      first = store!(conversation, other, "first in the log")
      second = store!(conversation, user, "second in the log")
      assert second.message_seq == first.message_seq + 1

      # The broadcast of the second message arrives first.
      render_hook(view, "message_received", broadcast_payload(second, user))
      assert shown_bodies(view) == ["first in the log", "second in the log"]

      # The late broadcast of the first message changes nothing.
      render_hook(view, "message_received", broadcast_payload(first, other))
      assert shown_bodies(view) == ["first in the log", "second in the log"]
    end

    test "the reply to a send makes the page read the message from the log",
         %{view: view, user: user, conversation: conversation} do
      message = store!(conversation, user, "broadcast was lost")

      render_hook(view, "message_stored", %{
        "message_seq" => message.message_seq
      })

      assert shown_bodies(view) == ["broadcast was lost"]
      refute has_element?(view, "#empty-state")
    end

    test "catch-up still works after a live message (the cursor stays a number)",
         %{view: view, user: user, other: other, conversation: conversation} do
      first = store!(conversation, other, "live")
      render_hook(view, "message_received", broadcast_payload(first, other))

      store!(conversation, user, "missed while away")

      # The channel joins again after a disconnect.
      render_hook(view, "channel_joined", %{
        "topic" => "message:family:#{conversation.id}"
      })

      assert shown_bodies(view) == ["live", "missed while away"]
    end

    @tag req: "MSG-09"
    test "an unsent message turns into its tombstone without a reload",
         %{view: view, user: user, other: other, conversation: conversation} do
      first = store!(conversation, other, "oops")
      second = store!(conversation, user, "still here")
      render_hook(view, "catch_up", %{})
      assert shown_bodies(view) == ["oops", "still here"]

      {:ok, tombstone} =
        MessageService.unsend(other.id, conversation.id, first.message_seq)

      render_hook(
        view,
        "entry_erased",
        MessageController.log_entry_payload(tombstone)
      )

      assert shown_bodies(view) == ["Message removed", "still here"]

      # An entry that the page never showed does not come into the list.
      render_hook(view, "entry_erased", %{
        "message_id" => Ecto.UUID.generate(),
        "inserted_at" => DateTime.to_iso8601(second.inserted_at)
      })

      assert length(Regex.scan(~r/Message removed/, render(view))) == 1
    end
  end

  describe "channel token" do
    test "a message whose live update was lost shows on the catch-up timer", %{
      view: view,
      other: other,
      conversation: conversation
    } do
      # Stored, but the page never gets the live update (a lost frame).
      store!(conversation, other, "the update for this was lost")
      refute render(view) =~ "the update for this was lost"

      # The timer fires (every 10 s in the app).
      send(view.pid, :catch_up)
      html = render(view)

      assert html =~ "the update for this was lost"
    end

    test "the page reads the log when the tab becomes visible again", %{
      view: view,
      other: other,
      conversation: conversation
    } do
      store!(conversation, other, "sent while the tab was hidden")
      refute render(view) =~ "sent while the tab was hidden"

      render_hook(view, "catch_up", %{})
      assert render(view) =~ "sent while the tab was hidden"
    end

    test "the hook can get a fresh token for a reconnect", %{view: view} do
      render_hook(view, "channel-token", %{})
      assert_reply(view, %{channel_token: token})
      assert is_binary(token)
    end
  end

  describe "encrypted messages" do
    test "the client core of the page gets an access token of this device",
         %{view: view, user: user} do
      render_hook(view, "api-token", %{})
      assert_reply(view, %{access_token: token})

      assert {:ok, %{user_id: user_id, device_id: device_id}} =
               Sessions.verify_access_token(token)

      assert user_id == user.id
      assert device_id == view |> render() |> device_id_on_page()
    end

    test "the page shows an encrypted message with no text and no commit",
         %{view: view, user: user, other: other, conversation: conversation} do
      host = CoreHost.new(conversation.id)
      {host, phone} = CoreHost.add_device(host, user)
      {host, _laptop} = CoreHost.add_device(host, other)
      host = host |> CoreHost.new_conversation(phone) |> CoreHost.settle()
      {host, _id} = CoreHost.send_text(host, phone, "a secret for the family")
      _host = CoreHost.settle(host)

      render_hook(view, "catch_up", %{})
      html = render(view)

      refute html =~ "a secret for the family"

      slots =
        html
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("[data-encrypted-seq]")

      # The commit (seq 1) is not shown; the message (seq 2) has an empty slot.
      assert LazyHTML.attribute(slots, "data-encrypted-seq") == ["2"]
      assert slots |> LazyHTML.text() |> String.trim() == ""
    end
  end

  defp device_id_on_page(html) do
    [id] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-device-id]")
      |> LazyHTML.attribute("data-device-id")

    id
  end
end
