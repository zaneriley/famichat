defmodule Famichat.Auth.Sessions.DeviceStoreTest do
  use Famichat.DataCase, async: true

  import Ecto.Query

  alias Famichat.Accounts.UserDevice
  alias Famichat.Auth.Sessions
  alias Famichat.Auth.Sessions.DeviceStore
  alias Famichat.ChatFixtures
  alias Famichat.Repo

  @refresh_ttl 3600

  setup do
    family = ChatFixtures.family_fixture()
    owner = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
    other = ChatFixtures.user_fixture(%{family_id: family.id, role: :member})
    device_id = "device-store-#{System.unique_integer([:positive])}"

    {:ok, owner: owner, other: other, device_id: device_id}
  end

  describe "upsert/4" do
    test "inserts a new device bound to the user", ctx do
      assert {:ok, %UserDevice{} = device} =
               DeviceStore.upsert(
                 ctx.owner,
                 info(ctx.device_id),
                 true,
                 @refresh_ttl
               )

      assert device.user_id == ctx.owner.id
      assert device.device_id == ctx.device_id
      assert %DateTime{} = device.trusted_until
    end

    test "the same user can upsert the same device id again", ctx do
      {:ok, first} =
        DeviceStore.upsert(
          ctx.owner,
          info(ctx.device_id, "agent-one"),
          false,
          @refresh_ttl
        )

      assert {:ok, second} =
               DeviceStore.upsert(
                 ctx.owner,
                 info(ctx.device_id, "agent-two"),
                 true,
                 @refresh_ttl
               )

      assert second.id == first.id
      assert second.user_id == ctx.owner.id
      assert second.user_agent == "agent-two"
      assert %DateTime{} = second.trusted_until

      assert Repo.aggregate(
               from(d in UserDevice, where: d.device_id == ^ctx.device_id),
               :count,
               :id
             ) == 1
    end

    test "a different user is rejected and the row is unchanged", ctx do
      {:ok, _} =
        DeviceStore.upsert(
          ctx.owner,
          info(ctx.device_id, "owner-agent"),
          true,
          @refresh_ttl
        )

      before = Repo.get_by!(UserDevice, device_id: ctx.device_id)

      assert {:error, :device_owner_mismatch} =
               DeviceStore.upsert(
                 ctx.other,
                 info(ctx.device_id, "other-agent"),
                 true,
                 @refresh_ttl
               )

      assert Repo.get_by!(UserDevice, device_id: ctx.device_id) == before
    end
  end

  describe "Sessions.start_session/3" do
    test "rejects a device id bound to another user and keeps the owner's session",
         ctx do
      {:ok, owner_session} =
        Sessions.start_session(ctx.owner, info(ctx.device_id),
          remember_device?: true
        )

      before = Repo.get_by!(UserDevice, device_id: ctx.device_id)

      assert {:error, :device_owner_mismatch} =
               Sessions.start_session(ctx.other, info(ctx.device_id),
                 remember_device?: true
               )

      assert Repo.get_by!(UserDevice, device_id: ctx.device_id) == before

      owner_id = ctx.owner.id

      assert {:ok, %{user_id: ^owner_id}} =
               Sessions.verify_access_token(owner_session.access_token)
    end
  end

  describe "defence in depth" do
    setup ctx do
      {:ok, device} =
        DeviceStore.upsert(ctx.owner, info(ctx.device_id), true, @refresh_ttl)

      {:ok, device: device}
    end

    test "the changeset refuses to move a device to another user", ctx do
      changeset = UserDevice.changeset(ctx.device, %{user_id: ctx.other.id})

      refute changeset.valid?
      assert %{user_id: ["cannot be changed once set"]} = errors_on(changeset)
    end

    test "the database refuses to move a device to another user", ctx do
      # Bypasses the changeset on purpose. The failed statement aborts the
      # sandbox transaction, so this must stay the last database call.
      assert_raise Postgrex.Error, ~r/user_devices\.user_id is immutable/, fn ->
        Repo.update_all(
          from(d in UserDevice, where: d.id == ^ctx.device.id),
          set: [user_id: ctx.other.id]
        )
      end
    end
  end

  defp info(device_id, user_agent \\ "DeviceStoreTest") do
    %{id: device_id, user_agent: user_agent, ip: "127.0.0.1"}
  end
end
