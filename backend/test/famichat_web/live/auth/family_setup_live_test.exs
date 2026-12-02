defmodule FamichatWeb.AuthLive.FamilySetupLiveTest do
  @moduledoc """
  Tests for FamilySetupLive, including reconnect recovery after token
  consumption and the direct-passkey hook wiring used by the second-family
  setup flow.
  """

  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  import Ecto.Query

  alias Famichat.Accounts.UserToken
  alias Famichat.Auth.Onboarding
  alias Famichat.Repo
  alias FamichatWeb.SessionKeys

  @owner_binding "setup-owner-browser"

  # A browser whose session cookie holds `binding`.
  defp browser(binding) do
    Plug.Test.init_test_session(build_conn(), %{
      SessionKeys.enrollment_binding() => binding
    })
  end

  defp passkey_token_count do
    Repo.aggregate(
      from(t in UserToken, where: t.kind == "passkey_registration"),
      :count
    )
  end

  setup do
    Famichat.Accounts.FirstRun.reset_cache()
    Famichat.Accounts.FirstRun.force_bootstrapped!()
    on_exit(fn -> Famichat.Accounts.FirstRun.reset_cache() end)
    :ok
  end

  describe "reconnect recovery (consumed-token mount)" do
    test "mounting with a consumed token shows passkey recovery state" do
      {:ok, %{setup_token: raw_token}} =
        Onboarding.create_family_self_service("Reconnect Test Family", %{
          remote_ip: "127.0.0.1"
        })

      {:ok, %{user: _user, passkey_register_token: _}} =
        Onboarding.complete_family_setup(raw_token, %{
          "username" => "reconnect_user",
          "enrollment_binding" => @owner_binding
        })

      # Prevent incomplete-bootstrap redirect: add a second user so
      # fetch_incomplete_bootstrap sees user_count != 1.
      Famichat.ChatFixtures.user_fixture(%{username: "decoy_bootstrap_user"})

      {:ok, view, _html} =
        live(browser(@owner_binding), "/en/families/start/#{raw_token}")

      rendered = render(view)

      assert rendered =~ "Secure your account, reconnect_user."

      assert has_element?(
               view,
               "#passkey-register-btn[phx-hook='PasskeyAdminSetup']"
             )

      refute rendered =~ "already been used"
      refute rendered =~ "not valid"
      refute rendered =~ "expired"
      refute rendered =~ "not available"
    end
  end

  describe "happy path" do
    test "submitting username advances to direct passkey setup" do
      {:ok, %{setup_token: raw_token}} =
        Onboarding.create_family_self_service("Happy Path Family", %{
          remote_ip: "127.0.0.1"
        })

      {:ok, view, _html} =
        live(session_conn(), "/en/families/start/#{raw_token}")

      html =
        view
        |> form("form[phx-submit='submit-username']", %{
          "username" => "Family Admin"
        })
        |> render_submit()

      assert html =~ "Secure your account, Family Admin."

      assert has_element?(
               view,
               "#passkey-register-btn[phx-hook='PasskeyAdminSetup']"
             )
    end
  end

  describe "stranger opens a setup link someone else already started" do
    setup do
      {:ok, %{setup_token: raw_token}} =
        Onboarding.create_family_self_service("Takeover Test Family", %{
          remote_ip: "127.0.0.1"
        })

      # Owner browser enters a name through the page, then stops before the
      # passkey step.
      {:ok, owner_view, _} =
        live(browser(@owner_binding), "/en/families/start/#{raw_token}")

      owner_view
      |> form("form[phx-submit='submit-username']", %{"username" => "akiko"})
      |> render_submit()

      assert has_element?(owner_view, "#passkey-register-btn")

      # Prevent incomplete-bootstrap redirect (see the reconnect test).
      Famichat.ChatFixtures.user_fixture(%{username: "decoy_bootstrap_user"})

      %{raw_token: raw_token}
    end

    test "another browser sees 'already used', no passkey button, no token issued",
         %{raw_token: raw_token} do
      before = passkey_token_count()

      for conn <- [browser("stranger-browser"), session_conn()] do
        {:ok, view, _html} = live(conn, "/en/families/start/#{raw_token}")
        html = render(view)

        assert html =~ "This setup link has already been used."
        refute html =~ "akiko"
        refute has_element?(view, "#passkey-register-btn")
        refute html =~ "data-passkey-register-token"
      end

      assert passkey_token_count() == before
    end

    test "the owner's browser still gets the passkey step back",
         %{raw_token: raw_token} do
      {:ok, view, _html} =
        live(browser(@owner_binding), "/en/families/start/#{raw_token}")

      assert render(view) =~ "Secure your account, akiko."
      assert has_element?(view, "#passkey-register-btn")
    end
  end
end
