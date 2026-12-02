defmodule FamichatWeb.AuthLive.InviteLiveTest do
  @moduledoc """
  Who may resume an invite link after it was opened.

  An invite link is consumed by the first browser that opens it. Only that
  browser (matched by `FamichatWeb.Plugs.EnrollmentBinding`) may get the
  join form back after a reload or reconnect. Any other browser that has the
  link (a forwarded message, a shared screen, a group chat) must see "already
  opened" and must get no registration token, because with that token it
  could join the family in the invitee's place.
  """

  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query

  alias Famichat.Accounts.HouseholdMembership
  alias Famichat.Accounts.UserToken
  alias Famichat.Auth.Onboarding
  alias Famichat.ChatFixtures
  alias Famichat.Repo
  alias FamichatWeb.SessionKeys

  @owner_binding "invitee-browser"

  # A browser whose session cookie holds `binding`.
  defp browser(binding) do
    Plug.Test.init_test_session(build_conn(), %{
      SessionKeys.enrollment_binding() => binding
    })
  end

  defp registration_token_count do
    Repo.aggregate(
      from(t in UserToken, where: t.kind == "invite_registration"),
      :count
    )
  end

  defp member_count(family_id) do
    Repo.aggregate(
      from(m in HouseholdMembership, where: m.family_id == ^family_id),
      :count
    )
  end

  # Does what a person does on the page: if the join form is shown, enter a
  # name. Returns the registration token the passkey button would send to
  # the server, or nil.
  defp try_to_reach_passkey_step(view, username) do
    if has_element?(view, "#username") do
      view
      |> form("form[phx-submit='submit-username']", %{"username" => username})
      |> render_submit()
    end

    registration_token_in(render(view))
  end

  defp registration_token_in(html) do
    case Regex.run(~r/data-registration-token="([^"]+)"/, html) do
      [_, token] -> token
      nil -> nil
    end
  end

  setup do
    Famichat.Accounts.FirstRun.reset_cache()
    Famichat.Accounts.FirstRun.force_bootstrapped!()
    on_exit(fn -> Famichat.Accounts.FirstRun.reset_cache() end)

    family = ChatFixtures.family_fixture()

    admin =
      ChatFixtures.user_fixture(%{
        family_id: family.id,
        role: :admin,
        username: "invite_owner_admin"
      })

    # With one user and no passkey the app counts as mid-setup and sends
    # every page to /setup. A second user ends that (as in
    # FamilySetupLiveTest).
    ChatFixtures.user_fixture(%{username: "decoy_bootstrap_user"})

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite(admin.id, nil, %{
        household_id: family.id,
        role: :member
      })

    # The invitee opens the link and enters a name, then stops before the
    # passkey step (for example, the phone locks).
    {:ok, owner_view, _html} =
      live(browser(@owner_binding), "/en/invites/#{invite_token}")

    owner_view
    |> form("form[phx-submit='submit-username']", %{"username" => "kenji"})
    |> render_submit()

    assert has_element?(owner_view, "#passkey-register-btn")

    %{invite_token: invite_token, family: family}
  end

  describe "another browser opens an invite link someone already opened" do
    test "it sees 'already opened', no join form, and no registration token",
         %{invite_token: invite_token} do
      before = registration_token_count()

      for conn <- [browser("stranger-browser"), session_conn()] do
        {:ok, view, _html} = live(conn, "/en/invites/#{invite_token}")
        html = render(view)

        assert html =~ "This invite link didn&#39;t work"
        refute has_element?(view, "#username")
        assert try_to_reach_passkey_step(view, "intruder") == nil
      end

      assert registration_token_count() == before
    end

    test "it cannot join the family", %{
      invite_token: invite_token,
      family: family
    } do
      members_before = member_count(family.id)

      {:ok, view, _html} =
        live(browser("stranger-browser"), "/en/invites/#{invite_token}")

      # The passkey button sends this token to the server to create the
      # account. On the old code the stranger got a token here and became a
      # member of the family.
      case try_to_reach_passkey_step(view, "intruder") do
        nil ->
          :ok

        token ->
          Onboarding.complete_registration(token, %{"username" => "intruder"})
      end

      assert member_count(family.id) == members_before

      refute Repo.exists?(
               from(u in Famichat.Accounts.User,
                 where: u.username == "intruder"
               )
             )
    end
  end

  describe "the browser that opened the invite" do
    test "still gets the join form back after a reload",
         %{invite_token: invite_token} do
      {:ok, view, _html} =
        live(browser(@owner_binding), "/en/invites/#{invite_token}")

      assert has_element?(view, "#username")
      assert render(view) =~ "invite_owner_admin invited you"
      assert is_binary(try_to_reach_passkey_step(view, "kenji"))
    end
  end
end
