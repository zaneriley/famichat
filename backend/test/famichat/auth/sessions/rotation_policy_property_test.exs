defmodule Famichat.Auth.Sessions.RotationPolicyPropertyTest do
  use Famichat.DataCase, async: false
  use ExUnitProperties

  alias Famichat.Auth.Sessions
  alias Famichat.Accounts.UserDevice
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  property "refresh rotation accepts current token and rejects stale tokens" do
    check all(rotation_count <- StreamData.integer(1..4)) do
      family = ChatFixtures.family_fixture()
      user = ChatFixtures.user_fixture(%{family_id: family.id})

      device_info = %{
        id: Ecto.UUID.generate(),
        user_agent: "property-test",
        ip: "127.0.0.1"
      }

      {:ok, session} =
        Sessions.start_session(user, device_info, remember_device?: true)

      tokens =
        Enum.reduce(1..rotation_count, [session.refresh_token], fn _, acc ->
          current = List.last(acc)

          Cachex.clear(:content_cache)

          {:ok, refreshed} =
            Sessions.refresh_session(session.device_id, current)

          refute refreshed.refresh_token in acc
          acc ++ [refreshed.refresh_token]
        end)

      # Latest token continues to work
      {:ok, refreshed} =
        Sessions.refresh_session(session.device_id, List.last(tokens))

      tokens_with_latest = tokens ++ [refreshed.refresh_token]
      refute refreshed.refresh_token in tokens

      # Reusing the previous token ends the session and keeps the device
      previous = Enum.at(tokens_with_latest, -2)

      assert {:error, :reuse_detected} =
               Sessions.refresh_session(session.device_id, previous)

      device = Repo.get_by!(UserDevice, device_id: session.device_id)
      assert is_nil(device.revoked_at)
      assert is_nil(device.refresh_token_hash)
      assert is_nil(device.previous_token_hash)

      # Once the session has ended, every token of it keeps failing
      Enum.each(tokens_with_latest, fn token ->
        Cachex.clear(:content_cache)

        assert {:error, :session_ended} ==
                 Sessions.refresh_session(session.device_id, token)
      end)

      # The same device signs in again with the same device id
      assert {:ok, again} =
               Sessions.start_session_for_browser(
                 user,
                 session.device_id,
                 device_info,
                 remember_device?: true
               )

      assert again.device_id == session.device_id
    end
  end
end
