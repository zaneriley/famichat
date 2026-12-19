defmodule FamichatWeb.HomeLiveLayoutTest do
  @moduledoc """
  How the chat page places messages: the time zone of the times, the date
  lines, the groups, and the names.

  It also holds the markup that other code reads (the outbox hook and the
  browser check in `verification/reliable-send/browser/driver.js`).
  """
  use FamichatWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Famichat.Auth.Sessions
  alias Famichat.Chat.Appearance
  alias Famichat.Chat.Message
  alias Famichat.{ChatFixtures, MlsFixtures}
  alias FamichatWeb.ChatComponents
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

    %{
      conn: conn,
      family: family,
      user: user,
      other: other,
      conversation: conversation
    }
  end

  # Stores an encrypted message with a given time (UTC, ISO 8601). The page
  # shows it with an empty slot (the server has no text); `label` names it in
  # the test, by its seq (`bubble/1`).
  defp store_at!(conversation, sender, label, iso_time) do
    message = MlsFixtures.send_encrypted!(conversation.id, sender)
    Process.put({:label, message.message_seq}, label)

    {:ok, time, 0} = DateTime.from_iso8601(iso_time)

    # A log entry never changes (`messages_only_erase`), so the test turns
    # the triggers off for this one statement.
    Famichat.Repo.query!("SET LOCAL session_replication_role = replica")

    Famichat.Repo.update_all(
      from(m in Message, where: m.id == ^message.id),
      set: [inserted_at: time]
    )

    Famichat.Repo.query!("SET LOCAL session_replication_role = origin")

    %{message | inserted_at: time}
  end

  defp open_chat(conn, time_zone) do
    conn =
      if time_zone,
        do: put_connect_params(conn, %{"timezone" => time_zone}),
        else: conn

    {:ok, view, _html} = live(conn, "/en")
    view
  end

  defp doc(view), do: view |> render() |> LazyHTML.from_fragment()

  defp texts(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # What each bubble shows: the label of an encrypted message (its slot is
  # empty, so the label comes from its seq), or the text of a notice.
  defp bubbles(doc, selector \\ "#messages-list [data-message-body]") do
    doc |> LazyHTML.query(selector) |> Enum.map(&bubble/1)
  end

  defp bubble(node) do
    case node
         |> LazyHTML.query("[data-encrypted-seq]")
         |> LazyHTML.attribute("data-encrypted-seq") do
      [seq] ->
        assert node |> LazyHTML.text() |> String.trim() == ""
        Process.get({:label, String.to_integer(seq)})

      [] ->
        node |> LazyHTML.text() |> String.trim()
    end
  end

  # One entry for each message: its label or text, and whether it starts a
  # group.
  defp groups(doc) do
    doc
    |> LazyHTML.query("#messages-list .ac-chat-item")
    |> Enum.map(fn item ->
      [body] = bubbles(item, "[data-message-body]")
      {body, LazyHTML.attribute(item, "data-group-start") != []}
    end)
  end

  test "the workbench renders isolated native choices in both languages", ctx do
    for {locale, title} <- [{"en", "Chat theme"}, {"ja", "チャットのテーマ"}] do
      {:ok, view, _html} = live(ctx.conn, "/#{locale}/components")
      refute has_element?(view, "[phx-hook=Appearance]")
      refute has_element?(view, "[data-user-id]")
      refute has_element?(view, ".pref-sample[phx-submit]")

      for style <- Appearance.styles() do
        sample = "form.pref-sample[data-appearance=#{style}]"
        assert has_element?(view, "#{sample} #theme-#{style}", title)

        assert has_element?(
                 view,
                 "#{sample} input[name=style][value=#{style}][checked]"
               )

        assert has_element?(
                 view,
                 "#{sample} input[name=wifi][role=switch][checked]"
               )

        assert has_element?(view, "#{sample} input[name=roaming][disabled]")

        assert has_element?(
                 view,
                 "#{sample} select[name=quality] option[value=standard][selected]"
               )

        assert has_element?(
                 view,
                 "#{sample} fieldset[name=media] input[name=all][type=checkbox]"
               )

        refute has_element?(
                 view,
                 "#{sample} fieldset[name=media] [role=switch]"
               )

        assert has_element?(view, "#{sample} input[name=notify][checked]")
        assert has_element?(view, "#{sample} input[name=plain][role=switch]")
        assert has_element?(view, "#{sample} button[type=reset]")
      end
    end
  end

  test "language links use native names inside Profile only", ctx do
    view = open_chat(ctx.conn, nil)
    assert texts(doc(view), ".ac-chat-actions a") == ["English", "日本語"]

    assert has_element?(
             view,
             "#personal-menu a[lang=en][aria-current=page]",
             "English"
           )

    assert has_element?(
             view,
             "#personal-menu a[lang=ja][hreflang=ja]",
             "日本語"
           )

    refute has_element?(view, ".ac-chat-actions > nav")
  end

  test "the chat title and theme editor follow the selected audience", ctx do
    family = open_chat(ctx.conn, nil)
    assert has_element?(family, ".ac-chat-name", ctx.family.name)
    refute has_element?(family, "[data-edit-appearance=family]")
    refute has_element?(family, "#appearance-picker select")
    assert has_element?(family, "#profile-plain input[role=switch]")

    assert has_element?(
             family,
             "#appearance-picker .appearance-actions[hidden]"
           )

    assert has_element?(family, "#message-input[dir=auto]")
    assert has_element?(family, "[data-appearance=meadow]")

    assert family
           |> doc()
           |> LazyHTML.query("#appearance-picker input[name=style]")
           |> LazyHTML.attribute("value") == [""] ++ Appearance.styles()

    assert has_element?(family, "[data-inherited-styles]")

    ChatFixtures.user_fixture(%{family_id: ctx.family.id})

    chat =
      ChatFixtures.conversation_fixture(%{
        family: ctx.family,
        user1: ctx.user,
        user2: ctx.other,
        conversation_type: :direct
      })

    direct = open_chat(ctx.conn, nil)

    assert has_element?(
             direct,
             "[data-conversation-id='#{chat.id}'] .ac-chat-name",
             ctx.other.username
           )

    refute has_element?(direct, "[data-edit-appearance=group]")
    assert has_element?(direct, "#chat-details a[href='/en/?chat=family']")
    {:ok, shared, _} = live(ctx.conn, "/en/?chat=family")

    assert has_element?(
             shared,
             "[data-conversation-id='#{ctx.conversation.id}']"
           )

    assert has_element?(shared, "#chat-details a[href='/en/']")
    refute has_element?(shared, "[phx-click=generate_invite]")
  end

  test "group admin can save a shared theme without a family role", ctx do
    chat =
      ChatFixtures.conversation_fixture(%{
        family: ctx.family,
        user1: ctx.user,
        conversation_type: :group,
        metadata: %{"name" => "Weekend plans"}
      })

    view = open_chat(ctx.conn, nil)
    assert has_element?(view, ".ac-chat-name", "Weekend plans")
    assert has_element?(view, "[data-edit-appearance=group]")
    render_hook(view, "save-appearance", %{scope: "family", style: "cutout"})
    assert_reply view, %{error: true}
    assert has_element?(view, "[data-appearance=meadow]")
    render_hook(view, "save-appearance", %{scope: "group", style: "homelab"})
    assert_reply view, %{shared: "homelab", inherited: %{group: "meadow"}}
    assert has_element?(view, "[data-appearance=homelab]")
    assert Famichat.Repo.reload!(chat).metadata["appearance"] == "homelab"
  end

  describe "conversation details" do
    test "refreshes only this conversation when the title is opened", ctx do
      view = open_chat(ctx.conn, "Etc/UTC")
      assert has_element?(view, ".ac-chat-heading", "2 members")
      assert has_element?(view, "#chat-times[aria-pressed=false]")

      assert has_element?(
               view,
               "#chat-details li",
               "#{ctx.user.username} (you)"
             )

      third =
        ChatFixtures.user_fixture(%{family_id: ctx.family.id, role: :member})

      ChatFixtures.membership_fixture(third, ctx.family, :member)

      view |> element(".ac-chat-details-trigger") |> render_click()
      assert_push_event(view, "open-chat-details", %{})
      assert has_element?(view, ".ac-chat-heading", "3 members")
      assert has_element?(view, "#chat-details li", third.username)
    end

    test "a direct chat never lists family outside that chat", ctx do
      third =
        ChatFixtures.user_fixture(%{family_id: ctx.family.id, role: :member})

      ChatFixtures.membership_fixture(third, ctx.family, :member)

      ChatFixtures.conversation_fixture(%{
        family: ctx.family,
        user1: ctx.user,
        user2: ctx.other,
        conversation_type: :direct
      })

      view = open_chat(ctx.conn, "Etc/UTC")

      render_click(view, "chat-details", %{
        "conversation_id" => ctx.conversation.id
      })

      assert_push_event(view, "open-chat-details", %{})
      assert has_element?(view, "#chat-details li", ctx.other.username)
      refute has_element?(view, "#chat-details", third.username)
      assert length(texts(doc(view), "#chat-details li")) == 2
    end
  end

  describe "times" do
    setup %{conversation: conversation, other: other} do
      store_at!(conversation, other, "hello", "2020-03-01T20:26:00Z")
      :ok
    end

    test "are in the time zone that the browser sends", %{conn: conn} do
      assert conn |> open_chat("Asia/Tokyo") |> doc() |> texts("time") ==
               ["Mar 2, 2020", "05:26"]

      assert conn |> open_chat("America/New_York") |> doc() |> texts("time") ==
               ["Mar 1, 2020", "15:26"]
    end

    test "are in UTC when the browser sends no zone or an unknown zone",
         %{conn: conn} do
      for zone <- [nil, "Mars/Olympus_Mons", 42] do
        assert conn |> open_chat(zone) |> doc() |> texts("time") ==
                 ["Mar 1, 2020", "20:26"]
      end
    end

    test "are not shown in the first render, before the zone is known",
         %{conn: conn} do
      html = conn |> get("/en") |> html_response(200)
      first_render = LazyHTML.from_document(html)

      assert bubbles(first_render) == ["hello"]
      assert texts(first_render, "#messages-list time") == []
    end
  end

  describe "date lines" do
    test "half-hour pauses use local time and never double up with a date",
         ctx do
      for {body, at} <- [
            {"one", "2026-11-28T12:00:00Z"},
            {"two", "2026-11-28T12:29:59Z"},
            {"three", "2026-11-28T12:59:59Z"},
            {"four", "2026-11-28T15:00:00Z"}
          ] do
        store_at!(ctx.conversation, ctx.other, body, at)
      end

      page = ctx.conn |> open_chat("Asia/Tokyo") |> doc()
      assert texts(page, ".ac-chat-pause") == ["21:59"]

      assert texts(page, ".ac-chat-meta time") == [
               "21:00",
               "21:29",
               "21:59",
               "00:00"
             ]
    end

    test "a new day in the reader's zone starts with a date line",
         %{conn: conn, conversation: conversation, other: other} do
      # 23:59 and 00:01 in Tokyo. The two are on one day in UTC.
      store_at!(conversation, other, "late", "2026-11-28T14:59:00Z")
      store_at!(conversation, other, "early", "2026-11-28T15:01:00Z")
      store_at!(conversation, other, "later", "2026-11-28T15:02:00Z")

      tokyo = conn |> open_chat("Asia/Tokyo") |> doc()
      assert length(texts(tokyo, ".ac-chat-day")) == 2

      assert groups(tokyo) == [
               {"late", true},
               {"early", true},
               {"later", false}
             ]

      utc = conn |> open_chat("Etc/UTC") |> doc()
      assert length(texts(utc, ".ac-chat-day")) == 1
    end
  end

  describe "groups" do
    test "messages of one person that come close together form a group",
         %{conn: conn, conversation: conversation, user: user, other: other} do
      store_at!(conversation, other, "a1", "2026-11-28T10:00:00Z")
      store_at!(conversation, other, "a2", "2026-11-28T10:01:00Z")
      store_at!(conversation, user, "b1", "2026-11-28T10:02:00Z")
      store_at!(conversation, user, "b2", "2026-11-28T10:03:00Z")
      # More than five minutes after b2.
      store_at!(conversation, user, "b3", "2026-11-28T10:09:00Z")

      view = open_chat(conn, "Etc/UTC")

      assert groups(doc(view)) == [
               {"a1", true},
               {"a2", false},
               {"b1", true},
               {"b2", false},
               {"b3", true}
             ]
    end

    test "a message that arrives while the page is open joins the last group",
         %{conn: conn, conversation: conversation, other: other} do
      store_at!(conversation, other, "a1", "2026-11-28T10:00:00Z")
      view = open_chat(conn, "Etc/UTC")

      a2 = store_at!(conversation, other, "a2", "2026-11-28T10:01:00Z")
      a3 = store_at!(conversation, other, "a3", "2026-11-28T10:30:00Z")

      for message <- [a2, a3] do
        render_hook(view, "message_stored", %{
          "message_seq" => message.message_seq
        })
      end

      assert groups(doc(view)) == [{"a1", true}, {"a2", false}, {"a3", true}]
    end

    test "a notice from the page is a group of its own",
         %{conn: conn, conversation: conversation, other: other} do
      store_at!(conversation, other, "a1", "2026-11-28T10:00:00Z")
      view = open_chat(conn, "Etc/UTC")

      # lexicon:allow security_state the event's name in HomeLive today
      render_hook(view, "security_state_update", %{
        "reason" => "device_revoked",
        "action" => "reauth"
      })

      assert [{"a1", true}, {notice, true}] = groups(doc(view))
      assert notice =~ "device_revoked"
    end
  end

  describe "names" do
    test "a chat of two shows no names",
         %{conn: conn, conversation: conversation, other: other} do
      store_at!(conversation, other, "a1", "2026-11-28T10:00:00Z")

      assert conn |> open_chat("Etc/UTC") |> doc() |> texts(".ac-chat-sender") ==
               []
    end

    test "with more people, the first message of a group of another person has the name",
         %{
           conn: conn,
           conversation: conversation,
           family: family,
           user: user,
           other: other
         } do
      third = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
      ChatFixtures.membership_fixture(third, family, :member)

      store_at!(conversation, other, "a1", "2026-11-28T10:00:00Z")
      store_at!(conversation, other, "a2", "2026-11-28T10:01:00Z")
      store_at!(conversation, third, "c1", "2026-11-28T10:02:00Z")
      store_at!(conversation, user, "b1", "2026-11-28T10:03:00Z")

      assert conn |> open_chat("Etc/UTC") |> doc() |> texts(".ac-chat-sender") ==
               [other.username, third.username]
    end
  end

  describe "markup that other code reads" do
    test "a message row, its side, and the bubble text",
         %{conn: conn, conversation: conversation, user: user, other: other} do
      store_at!(conversation, other, "from the other", "2026-11-28T10:00:00Z")
      store_at!(conversation, user, "from me", "2026-11-28T10:01:00Z")

      page = conn |> open_chat("Asia/Tokyo") |> doc()
      rows = LazyHTML.query(page, "#messages-list [data-role=message]")

      assert Enum.map(rows, &LazyHTML.attribute(&1, "data-send-state")) ==
               [["sent"], ["sent"]]

      assert Enum.map(rows, &LazyHTML.attribute(&1, "data-side")) ==
               [["incoming"], ["outgoing"]]

      # The bubble holds the slot for the message text and nothing else (no
      # time, no name). The hook fills the slot with the text it opened.
      assert bubbles(page) == ["from the other", "from me"]

      assert bubbles(page, "#messages-list [data-role=message] p") ==
               ["from the other", "from me"]
    end

    test "the outbox template has the parts that the hook fills",
         %{conn: conn} do
      html = conn |> get("/en") |> html_response(200)

      [_, template] =
        Regex.run(
          ~r{<template id="outbox-entry-template">(.*?)</template>}s,
          html
        )

      entry = LazyHTML.from_fragment(template)

      # The hook clones the first element and sets its client id.
      assert [["pending"]] =
               entry
               |> LazyHTML.query("[data-role=message]")
               |> Enum.map(&LazyHTML.attribute(&1, "data-send-state"))

      assert Enum.count(
               LazyHTML.query(entry, "[data-message-body] [data-outbox-body]")
             ) ==
               1

      assert entry
             |> LazyHTML.query("[data-outbox-when]")
             |> Enum.map(&LazyHTML.attribute(&1, "data-outbox-when")) ==
               [["pending"], ["waiting"], ["failed"]]

      assert entry
             |> LazyHTML.query("[data-outbox-when=failed] [data-outbox-action]")
             |> Enum.map(&LazyHTML.attribute(&1, "data-outbox-action")) ==
               [["retry"], ["discard"]]
    end
  end

  describe "ChatComponents.day_label/2" do
    setup do
      {:ok, now} =
        DateTime.new(
          ~D[2026-11-29],
          ~T[09:00:00],
          "Asia/Tokyo",
          Tzdata.TimeZoneDatabase
        )

      %{now: now}
    end

    defp at(date, now),
      do: %{now | year: date.year, month: date.month, day: date.day}

    test "names today and yesterday, and gives the date for older days",
         %{now: now} do
      assert ChatComponents.day_label(at(~D[2026-11-29], now), now) == "Today"

      assert ChatComponents.day_label(at(~D[2026-11-28], now), now) ==
               "Yesterday"

      assert ChatComponents.day_label(at(~D[2026-11-27], now), now) == "Nov 27"

      assert ChatComponents.day_label(at(~D[2025-12-31], now), now) ==
               "Dec 31, 2025"
    end

    test "uses the Japanese date order in Japanese", %{now: now} do
      Gettext.put_locale(FamichatWeb.Gettext, "ja")

      assert ChatComponents.day_label(at(~D[2026-11-29], now), now) == "今日"
      assert ChatComponents.day_label(at(~D[2026-11-27], now), now) == "11月27日"

      assert ChatComponents.day_label(at(~D[2025-12-31], now), now) ==
               "2025年12月31日"
    after
      Gettext.put_locale(FamichatWeb.Gettext, "en")
    end
  end
end
