defmodule FamichatWeb.HomeLiveTest do
  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Famichat.Accounts.FamilyContext
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Auth.Onboarding
  alias Famichat.Auth.Sessions
  alias Famichat.ChatFixtures
  alias Famichat.TestSupport.TelemetryHelpers
  alias FamichatWeb.SessionKeys

  setup do
    Famichat.Accounts.FirstRun.force_bootstrapped!()

    on_exit(fn ->
      Famichat.Accounts.FirstRun.reset_cache()
    end)

    :ok
  end

  # Builds a conn with an access_token in the Plug session so HomeLive mounts
  # in authenticated mode. Uses a real DB user and real Sessions.start_session.
  defp authenticated_conn(conn) do
    family = ChatFixtures.family_fixture()

    user =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        role: :member,
        username: "home_live_test_user"
      })

    ChatFixtures.membership_fixture(user, family, :member)

    # Insert stub passkey so incomplete_bootstrap detection does not redirect to /setup
    Famichat.Repo.insert!(%Famichat.Accounts.Passkey{
      user_id: user.id,
      credential_id: :crypto.strong_rand_bytes(32),
      public_key: :crypto.strong_rand_bytes(32),
      sign_count: 0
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

    {conn, user, session}
  end

  test "confirming a new family reuses the signed-in person and switching restores their first name",
       %{conn: conn} do
    {conn, user, _} = authenticated_conn(conn)
    [first] = FamilyContext.all_memberships(user.id)

    {:ok, %{setup_token: token, family: family}} =
      Onboarding.create_family_self_service("Home", %{
        remote_ip: Ecto.UUID.generate()
      })

    {:ok, view, html} = live(conn, "/en/families/start/#{token}")
    assert html =~ "Finish setting up Home"
    refute html =~ "invited"
    assert has_element?(view, "form[action='/en/families/join'] #username")
    refute has_element?(view, "#family-sign-in")

    params = %{
      "account_id" => user.id,
      "kind" => "setup",
      "token" => token,
      "username" => "パパ"
    }

    # An old page from another signed-in person cannot redeem the link.
    post(conn, "/en/families/join", %{
      params
      | "account_id" => Ecto.UUID.generate()
    })

    assert :error = FamilyMembers.member_role(family.id, user.id)

    joined = post(conn, "/en/families/join", params)
    assert redirected_to(joined) == "/en/?chat=family"
    assert get_session(joined, SessionKeys.active_family_id()) == family.id
    assert {:ok, :admin} = FamilyMembers.member_role(family.id, user.id)
    {:ok, added, _} = live(recycle(joined), "/en/?chat=family")
    assert has_element?(added, "#chat-details li", "パパ (you)")

    assert has_element?(
             added,
             "#chat-details a[href='/en/families/new']",
             "Add a new family"
           )

    assert has_element?(
             added,
             "#chat-details button[name=family_id]",
             first.family.name
           )

    switched =
      post(recycle(joined), "/en/families/switch", %{
        "family_id" => first.family.id
      })

    assert get_session(switched, SessionKeys.active_family_id()) ==
             first.family.id

    {:ok, original, _} = live(recycle(switched), "/en/?chat=family")
    assert has_element?(original, "#chat-details li", "#{user.username} (you)")
    refute has_element?(original, "#chat-details li", "パパ")
  end

  test "joining an invitation uses its family and role despite extra form fields",
       %{conn: conn} do
    {conn, user, _} = authenticated_conn(conn)
    family = ChatFixtures.family_fixture(%{name: "Beach"})
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

    {:ok, %{invite: token}} =
      Onboarding.issue_invite(admin.id, %{family_id: family.id, role: :member})

    {:ok, view, html} = live(conn, "/ja/invites/#{token}")
    assert html =~ "「Beach」に参加"

    assert has_element?(
             view,
             "form[action='/ja/families/join'] label",
             "この家族での表示名"
           )

    [registration] =
      render(view)
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("input[name=token]")
      |> LazyHTML.attribute("value")

    params = %{
      "account_id" => user.id,
      "kind" => "invite",
      "token" => registration,
      "username" => "Kai",
      "role" => "admin",
      "family_id" => Ecto.UUID.generate()
    }

    joined =
      TelemetryHelpers.await_invite_chat(admin.id, fn ->
        post(conn, "/ja/families/join", params)
      end)

    assert redirected_to(joined) == "/ja/?chat=family"
    assert get_session(joined, SessionKeys.active_family_id()) == family.id
    assert {:ok, :member} = FamilyMembers.member_role(family.id, user.id)
  end

  describe "home chat harness" do
    test "redirects to login when no token is provided", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/en/login"}}} = live(conn, "/en")
    end

    test "redirects to login when an invalid token is provided", %{conn: conn} do
      conn =
        conn
        |> Plug.Test.init_test_session(%{})
        |> Plug.Conn.put_session(SessionKeys.access_token(), "invalid-token")

      assert {:error, {:live_redirect, %{to: "/en/login"}}} = live(conn, "/en")
    end

    test "a valid access token in the query string does not authenticate", %{
      conn: conn
    } do
      {auth_conn, _user, session} = authenticated_conn(conn)

      # The token is genuinely valid: the same token in the session mounts.
      assert {:ok, _view, _html} = live(auth_conn, "/en")

      assert {:ok, _claims} = Sessions.verify_access_token(session.access_token)

      # Without a session, the same token in the URL must be ignored.
      assert {:error, {:live_redirect, %{to: "/en/login"}}} =
               live(conn, "/en?token=#{session.access_token}")
    end

    @tag req: "SEC-07"
    test "an old page's message_received shows no text from the event",
         %{conn: conn} do
      {auth_conn, _user, _session} = authenticated_conn(conn)
      {:ok, view, _html} = live(auth_conn, "/en")

      for payload <- [
            %{
              "message_id" => "msg-123",
              "message_seq" => 1,
              "body" => "hello from other device",
              "timestamp" => "2026-02-27T00:00:00Z",
              "user_id" => "other-user"
            },
            %{"body" => "missing-id-body"}
          ] do
        _ = render_hook(view, "message_received", payload)
      end

      html = render(view)
      refute html =~ "hello from other device"
      refute html =~ "missing-id-body"
      refute has_element?(view, "#messages-msg-msg-123")
    end
  end
end
