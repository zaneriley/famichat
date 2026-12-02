defmodule Famichat.Auth.Onboarding.AcceptRaceTest do
  use Famichat.DataCase, async: false

  alias Famichat.Accounts.UserToken
  alias Famichat.Auth.Onboarding
  alias Famichat.Auth.Tokens
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  test "only one invite acceptance succeeds under concurrent load" do
    family = ChatFixtures.family_fixture()
    admin = ChatFixtures.user_fixture(%{family_id: family.id, role: :admin})
    invitee_email = ChatFixtures.unique_user_email()

    {:ok, %{invite: invite_token}} =
      Onboarding.issue_invite(admin.id, invitee_email, %{
        household_id: family.id,
        role: :member
      })

    {:ok, invite_record} = Tokens.fetch(:invite, invite_token)

    results =
      ["browser-a", "browser-b"]
      |> Enum.map(fn binding ->
        Task.async(fn -> Onboarding.accept_invite(invite_token, binding) end)
      end)
      |> Enum.map(&Task.await(&1, 2000))

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &match?({:error, :used}, &1)) == 1

    reloaded = Repo.get!(UserToken, invite_record.id)
    assert %DateTime{} = reloaded.used_at
  end
end
