defmodule Famichat.Auth.Onboarding.AcceptInviteTest do
  use Famichat.DataCase, async: true

  alias Famichat.Auth.Onboarding
  alias Famichat.ChatFixtures

  test "accepting a valid invite returns a registration token and second accept fails" do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
    invitee_email = ChatFixtures.unique_user_email()

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite(admin.id, invitee_email, %{
        household_id: family.id,
        role: :member
      })

    {:ok, %{payload: payload, registration_token: registration_token}} =
      Onboarding.accept_invite(invite_token)

    assert payload["household_id"] == family.id
    assert is_binary(registration_token)

    assert {:error, :used} = Onboarding.accept_invite(invite_token)
  end

  test "registration rejects mismatched email fingerprints" do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
    invitee_email = ChatFixtures.unique_user_email()

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite(admin.id, invitee_email, %{
        household_id: family.id,
        role: :member
      })

    {:ok, %{registration_token: registration_token}} =
      Onboarding.accept_invite(invite_token)

    assert {:error, :email_mismatch} =
             Onboarding.complete_registration(registration_token, %{
               "username" => ChatFixtures.unique_user_username(),
               "email" => "other_" <> invitee_email
             })
  end

  describe "peek_invite/2 after the invite was opened" do
    setup do
      family = ChatFixtures.family_fixture()
      admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})

      {:ok, %{invite: invite_token}} =
        Onboarding.issue_invite(admin.id, nil, %{
          household_id: family.id,
          role: :member
        })

      %{invite_token: invite_token, family: family}
    end

    test "gives the invite back only to the browser that opened it",
         %{invite_token: invite_token, family: family} do
      {:ok, _} = Onboarding.accept_invite(invite_token, "browser-a")

      assert {:ok, %{"household_id" => household_id}, reg_token} =
               Onboarding.peek_invite(invite_token, "browser-a")

      assert household_id == family.id
      assert is_binary(reg_token)

      assert {:error, :used} = Onboarding.peek_invite(invite_token, "browser-b")
      assert {:error, :used} = Onboarding.peek_invite(invite_token, nil)
      assert {:error, :used} = Onboarding.peek_invite(invite_token, "")
    end

    test "an invite opened without a browser (JSON API) is resumable by none",
         %{invite_token: invite_token} do
      {:ok, _} = Onboarding.accept_invite(invite_token)

      assert {:error, :used} = Onboarding.peek_invite(invite_token, nil)
      assert {:error, :used} = Onboarding.peek_invite(invite_token, "browser-a")
    end

    test "the stored value is a hash, not the browser's value",
         %{invite_token: invite_token} do
      {:ok, _} = Onboarding.accept_invite(invite_token, "browser-a")

      %{payload: payload} =
        Famichat.Repo.get_by!(Famichat.Accounts.UserToken,
          token_hash: Famichat.Auth.Tokens.Storage.hash(invite_token)
        )

      refute inspect(payload) =~ "browser-a"
      assert is_binary(payload["enrollment_session_hash"])
    end
  end
end
