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
      assert {:error, {:live_redirect, %{to: "/en/login"}}} =
               live(conn, "/en?token=invalid-token")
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

  describe "developer tool events" do
    import ExUnit.CaptureLog

    alias Famichat.Accounts.UserDevice

    defp device_revoked?(user, session) do
      device =
        Famichat.Repo.get_by!(UserDevice,
          user_id: user.id,
          device_id: session.device_id
        )

      not is_nil(device.revoked_at)
    end

    defp put_environment(env) do
      previous = Application.get_env(:famichat, :environment)
      Application.put_env(:famichat, :environment, env)
      on_exit(fn -> Application.put_env(:famichat, :environment, previous) end)
    end

    test "are refused outside dev mode, even when the client pushes them", %{
      conn: conn
    } do
      {auth_conn, user, session} = authenticated_conn(conn)
      {:ok, view, html} = live(auth_conn, "/en")

      refute html =~ "revoke-target-device"

      log =
        capture_log(fn ->
          render_hook(view, "update-revoke-target", %{
            "value" => session.device_id
          })

          render_hook(view, "revoke-target-device", %{})
          render_hook(view, "update-recovery-ref", %{"value" => "ref-1"})
          render_hook(view, "recover-conversation-security-state", %{})
          render_hook(view, "reset-conversation-security-state", %{})
        end)

      assert log =~ "Refused dev-only event revoke-target-device"
      assert log =~ "Refused dev-only event reset-conversation-security-state"

      assert log =~
               "Refused dev-only event recover-conversation-security-state"

      refute device_revoked?(user, session)
      assert Process.alive?(view.pid)
    end

    test "run in dev mode", %{conn: conn} do
      put_environment(:dev)

      {auth_conn, user, session} = authenticated_conn(conn)
      {:ok, view, _html} = live(auth_conn, "/en")

      render_hook(view, "update-revoke-target", %{"value" => session.device_id})
      render_hook(view, "revoke-target-device", %{})

      assert device_revoked?(user, session)
    end
  end
end
