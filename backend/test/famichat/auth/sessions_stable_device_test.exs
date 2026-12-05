defmodule Famichat.Auth.Sessions.StableDeviceTest do
  use Famichat.DataCase, async: true

  alias Famichat.Accounts.UserDevice
  alias Famichat.Auth.Sessions
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  @info %{user_agent: "stable-device-test", ip: "127.0.0.1"}

  setup do
    family = ChatFixtures.family_fixture()

    %{
      user: ChatFixtures.user_fixture(%{family_id: family.id, role: :member}),
      other_user:
        ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
    }
  end

  describe "issue_access_token/2" do
    test "gives a page an access token of its own session that ends with it",
         %{user: user, other_user: other_user} do
      session = start(user)

      assert {:ok, token} =
               Sessions.issue_access_token(user.id, session.device_id)

      assert {:ok, %{user_id: user_id, device_id: device_id}} =
               Sessions.verify_access_token(token)

      assert {user_id, device_id} == {user.id, session.device_id}

      # Not for a device of another person.
      assert {:error, _} =
               Sessions.issue_access_token(other_user.id, session.device_id)

      assert {:ok, :ended} = Sessions.end_session(user.id, session.device_id)
      assert {:error, _} = Sessions.verify_access_token(token)

      assert {:error, _} =
               Sessions.issue_access_token(user.id, session.device_id)
    end
  end

  describe "end_session/2" do
    test "keeps the device and makes every token of the session unusable",
         %{user: user} do
      session = start(user)
      device_id = session.device_id

      {:ok, channel_token} =
        Sessions.issue_channel_token(user.id, device_id, "socket-1")

      assert {:ok, _} = Sessions.verify_access_token(session.access_token)
      assert {:ok, _} = Sessions.verify_channel_token(channel_token)
      assert Sessions.device_active?(user.id, device_id)

      assert {:ok, :ended} = Sessions.end_session(user.id, device_id)

      assert %UserDevice{
               revoked_at: nil,
               refresh_token_hash: nil,
               previous_token_hash: nil
             } = Repo.get_by!(UserDevice, device_id: device_id)

      assert {:error, _} = Sessions.verify_access_token(session.access_token)
      assert {:error, _} = Sessions.verify_channel_token(channel_token)
      refute Sessions.device_active?(user.id, device_id)

      assert {:error, _} =
               Sessions.issue_channel_token(user.id, device_id, "socket-1")

      assert {:error, :session_ended} =
               Sessions.refresh_session(device_id, session.refresh_token)

      # A refresh attempt on a signed-out device does not remove the device.
      assert %UserDevice{revoked_at: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)
    end

    test "ends the session of an earlier refresh generation too",
         %{user: user} do
      session = start(user)

      {:ok, refreshed} =
        Sessions.refresh_session(session.device_id, session.refresh_token)

      # One rotation back is still accepted while the session lives.
      assert {:ok, _} = Sessions.verify_access_token(session.access_token)
      assert {:ok, _} = Sessions.verify_access_token(refreshed.access_token)

      assert {:ok, :ended} = Sessions.end_session(user.id, session.device_id)

      assert {:error, _} = Sessions.verify_access_token(session.access_token)
      assert {:error, _} = Sessions.verify_access_token(refreshed.access_token)
    end

    test "refuses a device that belongs to another user", %{
      user: user,
      other_user: other_user
    } do
      session = start(user)

      assert {:error, :not_found} =
               Sessions.end_session(other_user.id, session.device_id)

      assert {:error, :not_found} =
               Sessions.end_session(user.id, Ecto.UUID.generate())

      assert {:ok, _} = Sessions.verify_access_token(session.access_token)
    end
  end

  describe "end_session_with_refresh_token/2" do
    test "ends the session for the holder of the current refresh token",
         %{user: user} do
      session = start(user)

      assert {:error, :not_found} =
               Sessions.end_session_with_refresh_token(
                 session.device_id,
                 "wrong-token"
               )

      assert {:ok, _} = Sessions.verify_access_token(session.access_token)

      assert {:ok, :ended} =
               Sessions.end_session_with_refresh_token(
                 session.device_id,
                 session.refresh_token
               )

      assert {:error, _} = Sessions.verify_access_token(session.access_token)

      assert %UserDevice{revoked_at: nil} =
               Repo.get_by!(UserDevice, device_id: session.device_id)

      # No session is left to end.
      assert {:error, :not_found} =
               Sessions.end_session_with_refresh_token(
                 session.device_id,
                 session.refresh_token
               )
    end
  end

  describe "start_session/3 on a device that already exists" do
    test "starts a new session and the tokens of the earlier one stop working",
         %{user: user} do
      first = start(user)
      second = start(user, first.device_id)

      assert second.device_id == first.device_id
      assert {:error, _} = Sessions.verify_access_token(first.access_token)
      assert {:ok, _} = Sessions.verify_access_token(second.access_token)
    end

    test "a signed-out device signs in again with the same id and new tokens",
         %{user: user} do
      first = start(user)
      {:ok, :ended} = Sessions.end_session(user.id, first.device_id)

      second = start(user, first.device_id)

      assert {:error, _} = Sessions.verify_access_token(first.access_token)
      assert {:ok, _} = Sessions.verify_access_token(second.access_token)

      assert {:ok, _} =
               Sessions.refresh_session(second.device_id, second.refresh_token)
    end

    test "a revoked device id cannot start a session", %{user: user} do
      session = start(user)
      {:ok, :revoked} = Sessions.revoke_device(user.id, session.device_id)
      before = Repo.get_by!(UserDevice, device_id: session.device_id)

      assert {:error, :device_revoked} =
               Sessions.start_session(
                 user,
                 Map.put(@info, :id, session.device_id),
                 remember_device?: true
               )

      assert Repo.get_by!(UserDevice, device_id: session.device_id) == before
    end
  end

  describe "start_session_for_browser/4" do
    test "mints a device id when the browser remembers none", %{user: user} do
      assert {:ok, session} =
               Sessions.start_session_for_browser(user, nil, @info,
                 remember_device?: true
               )

      assert {:ok, _} = Ecto.UUID.cast(session.device_id)
      assert {:ok, _} = Sessions.verify_access_token(session.access_token)
    end

    test "reuses a remembered device that is active and belongs to the user",
         %{user: user} do
      first = start(user)
      {:ok, :ended} = Sessions.end_session(user.id, first.device_id)

      assert {:ok, second} =
               Sessions.start_session_for_browser(
                 user,
                 first.device_id,
                 @info,
                 remember_device?: true
               )

      assert second.device_id == first.device_id
    end

    test "mints a new id for a revoked, unknown or foreign remembered device",
         %{user: user, other_user: other_user} do
      revoked = start(user)
      {:ok, :revoked} = Sessions.revoke_device(user.id, revoked.device_id)
      foreign = start(other_user)
      unknown = Ecto.UUID.generate()

      for remembered <- [revoked.device_id, foreign.device_id, unknown, 42] do
        assert {:ok, session} =
                 Sessions.start_session_for_browser(user, remembered, @info,
                   remember_device?: true
                 )

        refute session.device_id == remembered

        assert Repo.get_by!(UserDevice, device_id: session.device_id).user_id ==
                 user.id
      end

      assert Repo.get_by!(UserDevice, device_id: revoked.device_id).revoked_at

      assert Repo.get_by!(UserDevice, device_id: foreign.device_id).user_id ==
               other_user.id

      assert {:ok, _} = Sessions.verify_access_token(foreign.access_token)
      refute Repo.get_by(UserDevice, device_id: unknown)
    end

    test "ignores an id in device_info", %{user: user} do
      chosen = Ecto.UUID.generate()

      for info <- [Map.put(@info, :id, chosen), Map.put(@info, "id", chosen)] do
        assert {:ok, session} =
                 Sessions.start_session_for_browser(user, nil, info,
                   remember_device?: true
                 )

        refute session.device_id == chosen
      end

      refute Repo.get_by(UserDevice, device_id: chosen)
    end
  end

  defp start(user, device_id \\ Ecto.UUID.generate()) do
    {:ok, session} =
      Sessions.start_session(user, Map.put(@info, :id, device_id),
        remember_device?: true
      )

    session
  end
end
