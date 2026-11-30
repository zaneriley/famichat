defmodule FamichatWeb.PagesLayoutTest do
  @moduledoc """
  How the pages outside the chat are laid out: first setup, sign in, a new
  family, an invite, the home page before the first conversation, and the
  error pages.

  Each page is one card (`.ac-page`) with the page title in it. An error on
  a page is in an alert box. The templates use only spacing and size names
  that make CSS.
  """
  use FamichatWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Famichat.Accounts.FirstRun
  alias Famichat.Auth.{Onboarding, Sessions}
  alias Famichat.ChatFixtures
  alias FamichatWeb.SessionKeys

  setup do
    FirstRun.reset_cache()
    on_exit(fn -> FirstRun.reset_cache() end)
    :ok
  end

  defp doc(html), do: LazyHTML.from_fragment(html)

  defp texts(doc, selector) do
    doc
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  # The page has one card, and the title is in it.
  defp assert_one_card(html, title) do
    page = doc(html)
    assert Enum.count(LazyHTML.query(page, ".ac-page")) == 1
    assert texts(page, ".ac-page h1") == [title]
  end

  defp admin_with_family do
    family = ChatFixtures.family_fixture(%{name: "The Rileys"})

    admin =
      ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

    ChatFixtures.membership_fixture(admin, family, :admin)

    # Without a passkey HomeLive redirects to /setup.
    Famichat.Repo.insert!(%Famichat.Accounts.Passkey{
      user_id: admin.id,
      credential_id: :crypto.strong_rand_bytes(32),
      public_key: :crypto.strong_rand_bytes(32),
      sign_count: 0
    })

    {family, admin}
  end

  defp signed_in(conn, user) do
    {:ok, session} =
      Sessions.start_session(
        user,
        %{id: Ecto.UUID.generate(), user_agent: "test-agent", ip: "127.0.0.1"},
        remember_device?: true
      )

    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session(SessionKeys.access_token(), session.access_token)
  end

  describe "each page is one card with its title in it" do
    test "first setup", %{conn: conn} do
      {:ok, _view, html} = live(conn, "/en/setup")
      assert_one_card(html, "Welcome to your family space.")
    end

    test "sign in", %{conn: conn} do
      admin_with_family()
      {:ok, _view, html} = live(conn, "/en/login")
      assert_one_card(html, "Sign in to Famichat")
    end

    test "a new family", %{conn: conn} do
      # The page is open only after the first setup.
      admin_with_family()
      {:ok, _view, html} = live(conn, "/en/families/new")
      assert_one_card(html, "Set up your family space")
    end

    test "an invite", %{conn: conn} do
      {family, admin} = admin_with_family()

      {:ok, %{invite: token}} =
        Onboarding.issue_invite(admin.id, nil, %{
          household_id: family.id,
          role: :member
        })

      {:ok, _view, html} = live(conn, "/en/invites/#{token}")
      assert_one_card(html, "#{admin.username} invited you")
    end

    test "home before the first conversation", %{conn: conn} do
      {_family, admin} = admin_with_family()
      {:ok, _view, html} = live(signed_in(conn, admin), "/en")
      assert_one_card(html, "The Rileys")
    end

    test "page not found", %{conn: conn} do
      html = conn |> get("/en/no-such-page") |> html_response(404)
      page = LazyHTML.from_document(html)

      assert Enum.count(LazyHTML.query(page, ".ac-page")) == 1
      assert texts(page, ".ac-page h1") == ["Page not found"]

      # The way back is a button, and the text does not move.
      assert texts(page, ".ac-page a.ac-primary-button") ==
               ["Return to Famichat"]

      assert LazyHTML.query(page, "#main-content [style]") |> Enum.empty?()
      assert LazyHTML.query(page, "filter") |> Enum.empty?()
    end
  end

  test "an error on a page is in an alert box in the card", %{conn: conn} do
    {family, admin} = admin_with_family()

    {:ok, %{invite: token}} =
      Onboarding.issue_invite(admin.id, nil, %{
        household_id: family.id,
        role: :member
      })

    {:ok, view, _html} = live(conn, "/en/invites/#{token}")

    html =
      view
      |> form("form[phx-submit='submit-username']", %{"username" => ""})
      |> render_submit()

    assert texts(doc(html), ".ac-page [role=alert]") ==
             ["Please enter a username."]
  end

  describe "templates" do
    # Tailwind makes no CSS for these names in this project: the spacing and
    # type scales are 3xs, 2xs, 1xs, md, 1xl, 2xl, 3xl and 4xl. Such a name
    # gives an element no gap or size and nothing warns about it.
    @no_css ~r/\b(?:gap|p|px|py|pt|pb|pl|pr|m|mx|my|mt|mb|ml|mr|space-[xy])-(?:sm|lg|xl|xs)\b|\btext-(?:xs|sm|base|lg|xl)\b|size="(?:xs|sm|base|lg|xl)"/

    # Pages for the developer only, and the generated Phoenix components.
    @skip ~w(message_test_live.html.heex spike_start_live.html.heex core_components.ex)

    test "use only spacing and size names that make CSS" do
      found =
        for path <- Path.wildcard("lib/famichat_web/**/*.{heex,ex}"),
            Path.basename(path) not in @skip,
            {line, number} <-
              path |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            [name] <- Regex.scan(@no_css, line) do
          "#{path}:#{number}: #{name}"
        end

      assert found == []
    end
  end
end
