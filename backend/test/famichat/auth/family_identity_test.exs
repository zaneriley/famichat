defmodule Famichat.Auth.FamilyIdentityTest do
  use Famichat.DataCase, async: false

  alias Famichat.Accounts.FamilyContext
  alias Famichat.Accounts.User
  alias Famichat.Auth.FamilyMembers
  alias Famichat.Auth.Identity
  alias Famichat.Auth.Onboarding
  alias Famichat.Chat
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  defp setup_link(name) do
    {:ok, link} =
      Onboarding.create_family_self_service(name, %{
        remote_ip: Ecto.UUID.generate()
      })

    link
  end

  test "repeated names give different accounts and families, with no login handle collision" do
    legacy = ChatFixtures.user_fixture(%{username: "Akiko"})
    %{setup_token: token, family: family} = setup_link("Home")
    %{setup_token: other, family: second} = setup_link("Home")
    refute family.id == second.id

    assert {:ok, %{user: a}} =
             Onboarding.complete_family_setup(token, %{"username" => " Akiko "})

    assert {:ok, %{user: b}} =
             Onboarding.complete_family_setup(other, %{"username" => "Akiko"})

    assert a.id != b.id and a.id != legacy.id
    assert {:ok, ^legacy} = Identity.fetch_user_by_username("Akiko")
    assert is_nil(a.username_fingerprint)

    assert {:ok, activated} =
             a |> User.changeset(%{status: :active}) |> Repo.update()

    assert is_nil(activated.username_fingerprint)
    assert FamilyMembers.family_names([family.id])[family.id][a.id] == "Akiko"
  end

  test "an existing member adds a family without changing their first name, role or passkeys" do
    first = ChatFixtures.family_fixture()
    user = ChatFixtures.user_fixture(%{family_id: first.id, username: "Hana"})
    %{setup_token: token, family: second} = setup_link(first.name)

    assert {:error, :username_required} =
             Onboarding.join_family(:family_setup, token, user.id, " ")

    assert {:ok, result} =
             Onboarding.join_family(:family_setup, token, user.id, " 花 ")

    refute Map.has_key?(result, :passkey_register_token)
    assert result.user.id == user.id
    assert {:ok, :member} = FamilyMembers.member_role(first.id, user.id)
    assert {:ok, :admin} = FamilyMembers.member_role(second.id, user.id)
    assert {:ok, %{name: name}, :last_used} = FamilyContext.resolve(user.id)
    assert name == first.name
    names = FamilyMembers.family_names([first.id, second.id])
    assert names[first.id][user.id] == "Hana"
    assert names[second.id][user.id] == "花"

    assert {:error, :used_setup_token} =
             Onboarding.complete_family_setup(token, %{"username" => "Rin"})
  end

  test "a single invitation can only enroll one account even after a reconnect" do
    first = ChatFixtures.family_fixture()
    a = ChatFixtures.user_fixture(%{family_id: first.id, username: "A"})
    b = ChatFixtures.user_fixture(%{family_id: first.id, username: "B"})
    %{setup_token: token, family: second} = setup_link("Home")
    {:ok, _} = Onboarding.join_family(:family_setup, token, a.id, "Kai")

    {:ok, %{invite: invite}} =
      Onboarding.issue_invite(a.id, %{family_id: second.id, role: :member})

    {:ok, %{payload: payload, registration_token: registration}} =
      Onboarding.accept_invite(invite)

    assert payload["inviter_username"] == "Kai"
    assert payload["family_name"] == "Home"
    {:ok, _, sibling} = Onboarding.peek_invite(invite)

    assert {:error, :already_member} =
             Onboarding.join_family(
               :invite_registration,
               registration,
               a.id,
               "changed"
             )

    assert {:ok, :admin} = FamilyMembers.member_role(second.id, a.id)

    assert {:ok, _} =
             Onboarding.join_family(
               :invite_registration,
               registration,
               b.id,
               "Kai"
             )

    assert {:ok, :member} = FamilyMembers.member_role(second.id, b.id)

    assert {:error, :used_registration_token} =
             Onboarding.complete_registration(sibling, %{"username" => "Third"})

    assert {:error, :already_completed} = Onboarding.peek_invite(invite)
    names = FamilyMembers.family_names([first.id, second.id])
    assert names[second.id] == %{a.id => "Kai (1)", b.id => "Kai (2)"}
    assert names[first.id] == %{a.id => "A", b.id => "B"}

    assert {:ok, direct} =
             Chat.create_direct_conversation(a.id, b.id, second.id)

    assert direct.family_id == second.id

    assert {:error, :ambiguous_family} =
             Chat.create_direct_conversation(a.id, b.id)
  end
end
