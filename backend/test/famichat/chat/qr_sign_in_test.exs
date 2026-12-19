defmodule Famichat.Chat.QrSignInTest do
  use Famichat.DataCase, async: false
  import Famichat.MlsFixtures
  alias Famichat.Accounts.UserDevice
  alias Famichat.Auth.Sessions
  alias Famichat.Chat.QrSignIn
  alias Famichat.ChatFixtures

  @moduletag req: "DEV-07"

  setup do
    previous = Application.fetch_env!(:famichat, :number_link)
    Application.put_env(:famichat, :number_link, true)
    on_exit(fn -> Application.put_env(:famichat, :number_link, previous) end)
    user = ChatFixtures.user_fixture()
    %{user: user, trusted: browser(user, true)}
  end

  defp browser(user, enrolled) do
    id = device_fixture(user, enrolled: enrolled)
    {:ok, tokens} = Sessions.start_session(user, %{id: id})
    Sessions.browser_device(tokens.access_token, id, tokens.refresh_token)
  end

  defp token, do: Base.encode64(:crypto.strong_rand_bytes(32))

  defp actor(session, role) do
    fields = %{
      "cap" => token(),
      "role" => role,
      "key" => Base.encode64(:crypto.strong_rand_bytes(65))
    }

    fn op, id, attrs ->
      QrSignIn.exchange(
        session,
        "browser",
        Map.merge(fields, Map.merge(%{"op" => op, "id" => id}, attrs))
      )
    end
  end

  test "the QR can be claimed once, only by the opposite role and never as tab authority",
       %{trusted: trusted, user: user} do
    create = actor(:signed_out, "new")
    scan = actor(trusted, "trusted")
    code = %{"proof" => token()}
    %{id: id} = create.("show", nil, code)
    assert %{status: :closed} = actor(:signed_out, "trusted").("scan", id, code)
    assert %{status: :closed} = actor(:signed_out, "new").("scan", id, code)

    assert %{status: :closed} =
             actor(browser(user, false), "trusted").("scan", id, code)

    assert %{status: :closed} = scan.("scan", id, %{"proof" => token()})
    assert %{status: :paired} = scan.("scan", id, code)
    assert %{status: :closed} = scan.("scan", id, code)
    assert %{status: :closed} = actor(trusted, "trusted").("read", id, code)
    assert %{status: :closed} = actor(:signed_out, "new").("read", id, code)
    assert %{username: nil, grant: nil} = create.("read", id, %{})
    assert %{status: :closed} = scan.("grant", id, %{"value" => "too early"})
    assert %{status: :closed} = create.("finish", id, %{})
    create.("cancel", id, %{})
    assert %{status: :closed} = scan.("read", id, %{})
  end

  test "an invalid signature rolls back the session and even a failed redemption consumes the grant",
       %{trusted: {:ok, device} = trusted} do
    create = actor(trusted, "trusted")
    scan = actor(:signed_out, "new")
    code = %{"proof" => token()}
    %{id: id} = create.("show", nil, code)
    assert %{status: :paired} = scan.("scan", id, code)
    %{target: target} = scan.("read", id, %{})
    proof = %{"value" => "one"}
    assert %{status: :waiting} = scan.("reveal", id, proof)
    assert %{status: :closed} = scan.("reveal", id, proof)
    assert %{status: :closed} = scan.("grant", id, proof)
    assert %{status: :released} = create.("grant", id, proof)
    assert %{status: :closed} = create.("grant", id, proof)
    new_client(target)

    claim = %{
      "approval" => %{
        "by" => device.device_id,
        "signature" => Base.encode64(:crypto.strong_rand_bytes(64))
      },
      "package" => Base.encode64(key_package(target)),
      "last" => Base.encode64(key_package(target))
    }

    assert %{status: :closed} = scan.("finish", id, claim)
    assert %{status: :closed} = scan.("finish", id, claim)
    assert %{status: :closed} = scan.("read", id, %{})
    refute Repo.get_by(UserDevice, device_id: target)
  end

  test "expiry is enforced on access before the cleanup timer runs" do
    new = actor(:signed_out, "new")
    %{id: id} = new.("show", nil, %{"proof" => token()})

    :sys.replace_state(QrSignIn, fn slots ->
      put_in(slots, [id, :until], System.monotonic_time(:millisecond))
    end)

    assert %{status: :closed} = new.("read", id, %{})
    Application.put_env(:famichat, :number_link, false)
    assert %{status: :closed} = new.("show", nil, %{"proof" => token()})
  end
end
