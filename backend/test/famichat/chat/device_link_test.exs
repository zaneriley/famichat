defmodule Famichat.Chat.DeviceLinkTest do
  # Serial because the feature switch is application-wide.
  use Famichat.DataCase, async: false
  import Famichat.MlsFixtures

  alias Famichat.Chat.DeviceLink
  alias Famichat.ChatFixtures

  setup do
    previous = Application.fetch_env!(:famichat, :number_link)
    Application.put_env(:famichat, :number_link, true)
    on_exit(fn -> Application.put_env(:famichat, :number_link, previous) end)
    user = ChatFixtures.user_fixture()

    %{
      user: user,
      new: device_fixture(user, enrolled: false),
      trusted: device_fixture(user)
    }
  end

  defp request(op, id, body \\ "-"),
    do: %{"op" => op, "id" => id, "body" => body}

  defp id, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp start(id),
    do: request("start", id, Base.encode64(:crypto.strong_rand_bytes(32)))

  test "only one request and one reviewer, grants are readable only by that new device",
       %{user: user, new: new, trusted: trusted} do
    id = id()
    other = device_fixture(user)
    later = device_fixture(user, enrolled: false)
    foreign = ChatFixtures.user_fixture()
    outsider = device_fixture(foreign)

    send = fn device, message ->
      DeviceLink.exchange(user.id, device, message).status
    end

    assert send.(trusted, start(id)) == :closed
    assert send.(new, start(id)) == :ok
    assert send.(later, start(id())) == :occupied
    assert send.(later, request("answer", id)) == :closed
    assert send.(trusted, %{"op" => "peek"}) == :pending
    assert send.(outsider, %{"op" => "peek"}) == :closed

    assert DeviceLink.exchange(foreign.id, outsider, %{"op" => "peek"}).status ==
             :closed

    assert send.(new, request("reveal", id)) == :closed
    assert send.(trusted, request("answer", id)) == :ok
    assert send.(trusted, request("answer", id)) == :closed
    assert send.(other, request("answer", id)) == :closed
    assert send.(trusted, request("grant", id)) == :closed
    assert send.(new, request("reveal", id)) == :ok
    assert send.(trusted, request("grant", id, "sealed")) == :ok
    assert send.(trusted, request("grant", id)) == :closed
    assert send.(later, request("read", id)) == :closed
    assert send.(other, request("cancel", id)) == :closed

    refute Map.has_key?(
             DeviceLink.exchange(user.id, trusted, request("read", id)),
             :grant
           )

    assert %{grant: "sealed"} =
             DeviceLink.exchange(user.id, new, request("read", id))

    revoke_device(new)
    assert send.(new, request("read", id)) == :closed
  end

  test "only the requesting browser can select a live scan before review",
       %{user: user, new: new, trusted: trusted} do
    id = id()
    other = device_fixture(user, enrolled: false)
    send = fn device, msg -> DeviceLink.exchange(user.id, device, msg) end
    assert %{status: :ok} = send.(new, start(id))
    assert %{status: :closed} = send.(trusted, request("scanned", id))
    assert %{status: :closed} = send.(other, request("camera", id))
    assert %{status: :closed} = send.(trusted, request("camera", id))
    assert %{status: :ok} = send.(new, request("camera", id))
    assert %{status: :closed} = send.(new, request("camera", id))
    assert %{status: :pending, camera: true} = send.(trusted, %{"op" => "peek"})
    assert %{status: :closed} = send.(trusted, request("answer", id))
    assert %{status: :ok} = send.(trusted, request("scanned", id))
    assert %{status: :closed} = send.(trusted, request("scanned", id))
    assert %{status: :closed} = send.(trusted, request("grant", id))
    assert %{status: :ok} = send.(new, request("cancel", id))
    assert %{status: :closed} = send.(trusted, request("read", id))

    next = id()
    assert %{status: :ok} = send.(new, start(next))
    assert %{status: :ok} = send.(trusted, request("answer", next))
    assert %{status: :closed} = send.(new, request("camera", next))
  end

  test "cancellation, stale attempt, limits and disabled switch fail closed", %{
    user: user,
    new: new,
    trusted: trusted
  } do
    id = id()

    send = fn device, message ->
      DeviceLink.exchange(user.id, device, message).status
    end

    assert send.(new, start(id)) == :ok

    assert send.(trusted, request("answer", id, String.duplicate("a", 1025))) ==
             :closed

    assert send.(new, request("cancel", id)) == :ok
    assert send.(new, start(id)) == :closed

    for _ <- 1..5 do
      fresh = id()
      assert send.(new, start(fresh)) == :ok
      assert send.(trusted, request("answer", id)) == :closed
      assert send.(new, request("cancel", fresh)) == :ok
    end

    assert %{status: :limited, retry_ms: ms} =
             DeviceLink.exchange(user.id, new, start(id()))

    assert ms in 1..180_000
    Application.put_env(:famichat, :number_link, false)
    assert send.(trusted, %{"op" => "peek"}) == :closed
  end
end
