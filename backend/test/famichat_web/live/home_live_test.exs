defmodule FamichatWeb.HomeLiveTest do
  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Famichat.Auth.Sessions
  alias Famichat.ChatFixtures
  alias FamichatWeb.SessionKeys

  setup do
    Famichat.Accounts.FirstRun.force_bootstrapped!()
    previous = Application.get_env(:famichat, :mls_enforcement, false)

    on_exit(fn ->
      Application.put_env(:famichat, :mls_enforcement, previous)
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

    @tag known_failure:
           "B7: spike UI render_hook does not reflect stream inserts in test (2026-03-21)"
    test "uses message_id for deterministic stream identity", %{conn: conn} do
      {auth_conn, _user, _session} = authenticated_conn(conn)
      {:ok, view, _html} = live(auth_conn, "/en")

      payload = %{
        "message_id" => "msg-123",
        "body" => "hello from other device",
        "timestamp" => "2026-02-27T00:00:00Z",
        "user_id" => "other-user"
      }

      _ = render_hook(view, "message_received", payload)

      assert has_element?(view, "#messages-msg-msg-123")
      assert render(view) =~ "hello from other device"
    end

    @tag known_failure:
           "B7: spike UI render_hook does not reflect stream inserts in test (2026-03-21)"
    test "does not render raw MLS wire payload in spike UI", %{conn: conn} do
      Application.put_env(:famichat, :mls_enforcement, true)
      {auth_conn, _user, _session} = authenticated_conn(conn)
      {:ok, view, _html} = live(auth_conn, "/en")

      raw_hex_payload = String.duplicate("ab", 70)

      payload = %{
        "message_id" => "missing-message-id",
        "body" => raw_hex_payload,
        "timestamp" => "2026-02-27T00:00:00Z",
        "user_id" => "other-user"
      }

      _ = render_hook(view, "message_received", payload)

      refute render(view) =~ raw_hex_payload
      assert render(view) =~ "[Encrypted MLS payload]"
    end

    @tag known_failure:
           "B7: spike UI render_hook does not reflect stream inserts in test (2026-03-21)"
    test "drops channel payloads without message_id", %{conn: conn} do
      {auth_conn, _user, _session} = authenticated_conn(conn)
      {:ok, view, _html} = live(auth_conn, "/en")

      payload = %{
        "body" => "missing-id-body",
        "timestamp" => "2026-02-27T00:00:00Z",
        "user_id" => "other-user"
      }

      _ = render_hook(view, "message_received", payload)

      refute render(view) =~ "missing-id-body"
      assert render(view) =~ "A message could not be displayed."
    end
  end
end
