defmodule Famichat.Auth.Onboarding.AcceptInviteTest do
  use Famichat.DataCase, async: true

  alias Famichat.Accounts.UserToken
  alias Famichat.Auth.Onboarding
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  test "accepting a valid invite returns a registration token and second accept fails" do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite(admin.id, %{
        household_id: family.id,
        role: :member
      })

    {:ok, %{payload: payload, registration_token: registration_token}} =
      Onboarding.accept_invite(invite_token)

    assert payload["household_id"] == family.id
    assert is_binary(registration_token)

    assert {:error, :used} = Onboarding.accept_invite(invite_token)
  end

  test "an email sent with the invite is not kept anywhere" do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite_validated(admin.id, %{
        "household_id" => family.id,
        "role" => "member",
        "email" => "invitee@example.test"
      })

    {:ok, %{payload: payload, registration_token: registration_token}} =
      Onboarding.accept_invite(invite_token)

    refute Enum.any?(Map.keys(payload), &String.contains?(&1, "email"))

    assert {:ok, %{user: _user}} =
             Onboarding.complete_registration(registration_token, %{
               "username" => ChatFixtures.unique_user_username(),
               "email" => "invitee@example.test"
             })

    for token <- Repo.all(UserToken) do
      refute inspect(token.payload) =~ "email"
      refute inspect(token.payload) =~ "invitee@example.test"
    end
  end
end
