defmodule FamichatWeb.StableDeviceIdTest do
  # Not async: the sign-in routes share rate-limit buckets keyed by IP.
  use FamichatWeb.ConnCase, async: false

  alias Famichat.Accounts.{Passkey, UserDevice}
  alias Famichat.Auth.{Passkeys, Sessions}
  alias Famichat.ChatFixtures
  alias Famichat.Repo
  alias FamichatWeb.DeviceCookie
  alias FamichatWeb.SessionKeys

  @json "application/json"
  @webauthn_origin "http://localhost"
  @webauthn_rp_id "localhost"

  setup %{conn: conn} do
    prev_webauthn = Application.get_env(:famichat, :webauthn, [])

    Application.put_env(:famichat, :webauthn,
      origin: @webauthn_origin,
      rp_id: @webauthn_rp_id,
      rp_name: "Famichat Test"
    )

    on_exit(fn -> Application.put_env(:famichat, :webauthn, prev_webauthn) end)

    family = ChatFixtures.family_fixture()

    %{
      conn: put_req_header(conn, "content-type", @json),
      family: family,
      user: member(family),
      other_user: member(family)
    }
  end

  test "linking after a cookie copy leaves the approving session intact", %{
    conn: conn,
    user: user
  } do
    {original, first} = sign_in(conn, user)
    {copy, second} = sign_in(original, user, %{"link_new_device" => true})

    refute first["device_id"] == second["device_id"]
    assert remembered(original, user) == first["device_id"]
    assert remembered(copy, user) == second["device_id"]
    assert {:ok, _} = Sessions.verify_access_token(first["access_token"])
    assert {:ok, _} = Sessions.verify_access_token(second["access_token"])
    assert device_count(user) == 2
  end

  describe "sign out and sign in again in the same browser" do
    test "gives the same device id and working tokens, and the old tokens fail",
         %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)
      device_id = first["device_id"]

      assert {:ok, %{device_id: ^device_id}} =
               Sessions.verify_access_token(first["access_token"])

      conn = sign_out(conn)

      # Sign-out keeps the device and ends its session.
      assert %UserDevice{revoked_at: nil, refresh_token_hash: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)

      assert {:error, _} = Sessions.verify_access_token(first["access_token"])

      assert %{"error" => %{"code" => "invalid_refresh"}} =
               conn
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: device_id,
                 refresh_token: first["refresh_token"]
               })
               |> json_response(401)

      # A failed refresh after sign-out does not remove the device.
      assert %UserDevice{revoked_at: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)

      {conn, second} = sign_in(conn, user)

      assert second["device_id"] == device_id
      assert second["access_token"] != first["access_token"]

      assert {:ok, %{user_id: user_id, device_id: ^device_id}} =
               Sessions.verify_access_token(second["access_token"])

      assert user_id == user.id

      # The tokens of the ended session stay dead after the new sign-in.
      assert {:error, _} = Sessions.verify_access_token(first["access_token"])

      refreshed =
        conn
        |> post(~p"/api/v1/auth/sessions/refresh", %{
          device_id: device_id,
          refresh_token: second["refresh_token"]
        })
        |> json_response(200)

      assert refreshed["device_id"] == device_id

      assert {:ok, %{device_id: ^device_id}} =
               Sessions.verify_access_token(refreshed["access_token"])

      assert device_count(user) == 1
    end

    test "sign-out leaves the device cookie alone", %{conn: conn, user: user} do
      {conn, session} = sign_in(conn, user)

      logout_conn = get(conn, "/en/logout")

      assert redirected_to(logout_conn) == "/en/login"
      refute Map.has_key?(logout_conn.resp_cookies, DeviceCookie.name())
      refute get_session(logout_conn, SessionKeys.access_token())

      assert remembered(logout_conn, user) == session["device_id"]
    end

    test "sign-out with an expired access token still ends the session",
         %{conn: conn, user: user} do
      {_conn, session} = sign_in(conn, user)
      device_id = session["device_id"]

      logout_conn =
        build_conn()
        |> Plug.Test.init_test_session(%{
          access_token: "expired-or-garbage",
          refresh_token: session["refresh_token"],
          device_id: device_id
        })
        |> get("/en/logout")

      assert redirected_to(logout_conn) == "/en/login"

      assert %UserDevice{revoked_at: nil, refresh_token_hash: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)

      assert {:error, _} =
               Sessions.verify_access_token(session["access_token"])
    end

    test "sign-out with a wrong refresh token changes nothing",
         %{conn: conn, user: user} do
      {_conn, session} = sign_in(conn, user)
      device_id = session["device_id"]

      build_conn()
      |> Plug.Test.init_test_session(%{
        access_token: "garbage",
        refresh_token: "not-the-refresh-token",
        device_id: device_id
      })
      |> get("/en/logout")

      assert {:ok, %{device_id: ^device_id}} =
               Sessions.verify_access_token(session["access_token"])
    end
  end

  describe "refresh with a token that is not the current one" do
    test "a reused token ends the session, keeps the device and its id",
         %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)
      device_id = first["device_id"]

      rotated =
        build_conn()
        |> post(~p"/api/v1/auth/sessions/refresh", %{
          device_id: device_id,
          refresh_token: first["refresh_token"]
        })
        |> json_response(200)

      assert %{"error" => %{"code" => "invalid_refresh"}} =
               build_conn()
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: device_id,
                 refresh_token: first["refresh_token"]
               })
               |> json_response(401)

      assert %UserDevice{revoked_at: nil, refresh_token_hash: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)

      assert {:error, _} =
               Sessions.verify_access_token(rotated["access_token"])

      assert %{"error" => %{"code" => "invalid_refresh"}} =
               build_conn()
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: device_id,
                 refresh_token: rotated["refresh_token"]
               })
               |> json_response(401)

      {_conn, again} = sign_in(conn, user)
      assert again["device_id"] == device_id
    end

    test "a value that is no token of the session changes nothing",
         %{conn: conn, user: user} do
      {_conn, session} = sign_in(conn, user)
      device_id = session["device_id"]

      assert %{"error" => %{"code" => "invalid_refresh"}} =
               build_conn()
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: device_id,
                 refresh_token: "not-a-token-of-this-session"
               })
               |> json_response(401)

      assert %UserDevice{revoked_at: nil} =
               Repo.get_by!(UserDevice, device_id: device_id)

      assert {:ok, %{device_id: ^device_id}} =
               Sessions.verify_access_token(session["access_token"])

      assert %{"refresh_token" => _} =
               build_conn()
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: device_id,
                 refresh_token: session["refresh_token"]
               })
               |> json_response(200)
    end

    test "null values are refused, not a server error", %{conn: conn} do
      assert %{"error" => %{"code" => "invalid_parameters"}} =
               conn
               |> post(~p"/api/v1/auth/sessions/refresh", %{
                 device_id: nil,
                 refresh_token: nil
               })
               |> json_response(400)
    end
  end

  describe "the sign-in routes" do
    test "passkey register, passkey assert and a second passkey share one device id",
         %{conn: conn, user: user} do
      {conn, registered, passkey} = passkey_register(conn, user)
      device_id = registered["device_id"]
      assert is_binary(device_id)

      conn = sign_out(conn)

      assert {:error, _} =
               Sessions.verify_access_token(registered["access_token"])

      {conn, asserted} = passkey_assert(conn, user, passkey, 2)
      assert asserted["device_id"] == device_id

      conn = sign_out(conn)

      assert {:error, _} =
               Sessions.verify_access_token(asserted["access_token"])

      {_conn, verified} = sign_in(conn, user)
      assert verified["device_id"] == device_id

      assert {:ok, %{device_id: ^device_id}} =
               Sessions.verify_access_token(verified["access_token"])

      assert device_count(user) == 1
    end

    test "each route ignores device_id in params", %{
      conn: conn,
      user: user,
      other_user: other_user
    } do
      # A device that belongs to someone else, and an id nobody has.
      {:ok, other_session} =
        Sessions.start_session(
          other_user,
          %{id: Ecto.UUID.generate(), user_agent: "test", ip: "127.0.0.1"},
          remember_device?: true
        )

      wanted = [other_session.device_id, Ecto.UUID.generate()]
      before = Repo.get_by!(UserDevice, device_id: other_session.device_id)

      for device_param <- wanted do
        {_conn, registered, passkey} =
          passkey_register(conn, user, %{"device_id" => device_param})

        {_conn, asserted} =
          passkey_assert(conn, user, passkey, 2, %{"device_id" => device_param})

        {_conn, verified} =
          sign_in(conn, user, %{"device_id" => device_param})

        for body <- [registered, asserted, verified] do
          assert is_binary(body["device_id"])
          refute body["device_id"] in wanted

          assert {:ok, %{user_id: user_id}} =
                   Sessions.verify_access_token(body["access_token"])

          assert user_id == user.id
        end
      end

      # The other person's device is untouched and still theirs.
      assert Repo.get_by!(UserDevice, device_id: other_session.device_id) ==
               before

      assert {:ok, %{user_id: owner_id}} =
               Sessions.verify_access_token(other_session.access_token)

      assert owner_id == other_user.id
      assert Repo.get_by(UserDevice, device_id: List.last(wanted)) == nil
    end
  end

  describe "two people in one browser" do
    test "each gets their own device id and keeps it", %{
      conn: conn,
      user: user,
      other_user: other_user
    } do
      {conn, first} = sign_in(conn, user)
      conn = sign_out(conn)

      {conn, second} = sign_in(conn, other_user)
      conn = sign_out(conn)

      assert second["device_id"] != first["device_id"]

      assert Repo.get_by!(UserDevice, device_id: first["device_id"]).user_id ==
               user.id

      assert Repo.get_by!(UserDevice, device_id: second["device_id"]).user_id ==
               other_user.id

      {conn, first_again} = sign_in(conn, user)
      conn = sign_out(conn)
      {_conn, second_again} = sign_in(conn, other_user)

      assert first_again["device_id"] == first["device_id"]
      assert second_again["device_id"] == second["device_id"]
      assert device_count(user) == 1
      assert device_count(other_user) == 1
    end

    test "a second person signing in without a sign-out does not take the first device",
         %{conn: conn, user: user, other_user: other_user} do
      {conn, first} = sign_in(conn, user)
      {conn, second} = sign_in(conn, other_user)

      assert second["device_id"] != first["device_id"]

      assert remembered(conn, user) == first["device_id"]
      assert remembered(conn, other_user) == second["device_id"]
    end
  end

  describe "a revoked device" do
    test "gets a new device id at the next sign-in and the old id stays revoked",
         %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)
      revoked_id = first["device_id"]

      assert {:ok, :revoked} = Sessions.revoke_device(user.id, revoked_id)

      {conn, second} = sign_in(conn, user)
      new_id = second["device_id"]

      assert new_id != revoked_id
      assert Repo.get_by!(UserDevice, device_id: revoked_id).revoked_at

      assert {:error, _} = Sessions.verify_access_token(first["access_token"])

      assert {:ok, %{device_id: ^new_id}} =
               Sessions.verify_access_token(second["access_token"])

      # The browser now remembers the new id.
      conn = sign_out(conn)
      {_conn, third} = sign_in(conn, user)
      assert third["device_id"] == new_id
    end

    test "a device removed through the API gets a new id at the next sign-in",
         %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)

      conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{first["access_token"]}")
      |> delete(~p"/api/v1/auth/devices/#{first["device_id"]}")
      |> response(204)

      {_conn, second} = sign_in(conn, user)

      assert second["device_id"] != first["device_id"]
      assert Repo.get_by!(UserDevice, device_id: first["device_id"]).revoked_at
    end

    test "a remembered id whose device row is gone is not used again",
         %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)
      Repo.delete!(Repo.get_by!(UserDevice, device_id: first["device_id"]))

      {_conn, second} = sign_in(conn, user)
      assert second["device_id"] != first["device_id"]
    end
  end

  describe "a cookie the server did not write" do
    test "a tampered device cookie is ignored", %{conn: conn, user: user} do
      {conn, first} = sign_in(conn, user)
      signed = conn.resp_cookies[DeviceCookie.name()].value

      tampered = change_one_char(signed)

      {_conn, second} =
        build_conn()
        |> put_req_header("content-type", @json)
        |> put_req_cookie(DeviceCookie.name(), tampered)
        |> sign_in(user)

      assert second["device_id"] != first["device_id"]

      # The first device is untouched.
      assert %UserDevice{revoked_at: nil} =
               Repo.get_by!(UserDevice, device_id: first["device_id"])
    end

    test "an unsigned device cookie cannot choose a device id",
         %{conn: conn, user: user, other_user: other_user} do
      {:ok, other_session} =
        Sessions.start_session(
          other_user,
          %{id: Ecto.UUID.generate(), user_agent: "test", ip: "127.0.0.1"},
          remember_device?: true
        )

      wanted = Ecto.UUID.generate()

      for chosen <- [wanted, other_session.device_id],
          forged <- [
            chosen,
            Jason.encode!([[user.id, chosen]]),
            [{user.id, chosen}]
            |> :erlang.term_to_binary()
            |> Base.url_encode64()
          ] do
        {_conn, body} =
          conn
          |> put_req_cookie(DeviceCookie.name(), forged)
          |> sign_in(user)

        refute body["device_id"] in [wanted, other_session.device_id]
        Famichat.DataCase.clear_cache()
      end

      assert Repo.get_by(UserDevice, device_id: wanted) == nil

      assert Repo.get_by!(UserDevice, device_id: other_session.device_id).user_id ==
               other_user.id
    end
  end

  describe "the device cookie" do
    test "is signed, httpOnly, SameSite=Lax, Secure and long-lived",
         %{conn: conn, user: user} do
      {conn, session} = sign_in(conn, user)

      cookie = conn.resp_cookies[DeviceCookie.name()]

      assert cookie.http_only == true
      assert cookie.same_site == "Lax"
      assert cookie.secure == true
      assert cookie.max_age >= 365 * 24 * 60 * 60

      # The value is a signed token, not the bare device id.
      assert is_binary(cookie.value)
      assert cookie.value != session["device_id"]

      [set_cookie] =
        conn
        |> get_resp_header("set-cookie")
        |> Enum.filter(&String.starts_with?(&1, DeviceCookie.name() <> "="))

      assert set_cookie =~ "HttpOnly"
      assert set_cookie =~ "SameSite=Lax"
      assert set_cookie =~ "secure"
    end

    test "keeps at most max_entries/0 people and drops the oldest" do
      max = DeviceCookie.max_entries()

      pairs =
        for _ <- 1..(max + 1), do: {Ecto.UUID.generate(), Ecto.UUID.generate()}

      conn =
        Enum.reduce(pairs, with_secret(build_conn()), fn {user_id, device_id},
                                                         conn ->
          conn
          |> DeviceCookie.remember(user_id, device_id)
          |> recycle()
          |> with_secret()
        end)

      [{oldest_user, _} | kept] = pairs

      assert DeviceCookie.device_id_for(conn, oldest_user) == nil

      for {user_id, device_id} <- kept do
        assert DeviceCookie.device_id_for(conn, user_id) == device_id
      end
    end

    test "signing in again moves a person to the front, so they are not dropped" do
      max = DeviceCookie.max_entries()
      {first_user, first_device} = {Ecto.UUID.generate(), Ecto.UUID.generate()}

      remember = fn conn, user_id, device_id ->
        conn
        |> DeviceCookie.remember(user_id, device_id)
        |> recycle()
        |> with_secret()
      end

      conn = remember.(with_secret(build_conn()), first_user, first_device)

      conn =
        Enum.reduce(2..max, conn, fn _, conn ->
          remember.(conn, Ecto.UUID.generate(), Ecto.UUID.generate())
        end)

      conn = remember.(conn, first_user, first_device)
      conn = remember.(conn, Ecto.UUID.generate(), Ecto.UUID.generate())

      assert DeviceCookie.device_id_for(conn, first_user) == first_device
    end

    test "a cookie with a malformed payload reads as empty" do
      user_id = Ecto.UUID.generate()

      for payload <- [
            "not-a-list",
            [{user_id, "not-a-uuid"}],
            [{user_id}],
            [%{user_id => Ecto.UUID.generate()}],
            [{user_id, Ecto.UUID.generate()}, :extra]
          ] do
        conn =
          build_conn()
          |> with_secret()
          |> put_resp_cookie(DeviceCookie.name(), payload, sign: true)
          |> recycle()
          |> with_secret()

        assert DeviceCookie.device_id_for(conn, user_id) == nil
      end
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp member(family),
    do: ChatFixtures.user_fixture(%{family_id: family.id, role: :member})

  defp device_count(user) do
    UserDevice
    |> Repo.all()
    |> Enum.count(&(&1.user_id == user.id))
  end

  defp with_secret(conn) do
    Map.put(
      conn,
      :secret_key_base,
      FamichatWeb.Endpoint.config(:secret_key_base)
    )
  end

  # Changes one character in the middle of the value. Not the last one: the
  # last base64 character of a signature holds unused bits, so some changes
  # to it decode to the same bytes.
  defp change_one_char(value) do
    {head, <<char::utf8, tail::binary>>} =
      String.split_at(value, div(String.length(value), 2))

    head <> if(char == ?A, do: "B", else: "A") <> tail
  end

  defp sign_out(conn) do
    logout_conn = get(conn, "/en/logout")
    assert redirected_to(logout_conn) == "/en/login"
    logout_conn
  end

  # What the browser that received `conn` now remembers for `user`.
  defp remembered(conn, user) do
    conn |> recycle() |> with_secret() |> DeviceCookie.device_id_for(user.id)
  end

  # Each helper returns the response conn. Passing it to the next request
  # carries the cookies over, as one browser profile does.
  # Signs `user` in with a passkey assertion. The first call for a user
  # stores a passkey for them directly (no session, no device); later calls
  # reuse it. A sign count of 0 on both sides means "no counter", so the
  # same passkey can sign in any number of times.
  defp sign_in(conn, user, extra_params \\ %{}) do
    passkey_assert(conn, user, stored_passkey(user), 0, extra_params)
  end

  defp stored_passkey(user) do
    case Process.get({:stored_passkey, user.id}) do
      nil ->
        {private_key, pub_point} =
          :crypto.generate_key(:ecdh, :secp256r1) |> swap()

        <<4, x::binary-size(32), y::binary-size(32)>> = pub_point
        credential_id = :crypto.strong_rand_bytes(32)

        public_key =
          Jason.encode!(%{
            "1" => 2,
            "3" => -7,
            "-1" => 1,
            "-2" => Base.encode64(x),
            "-3" => Base.encode64(y)
          })

        Repo.insert!(%Passkey{
          user_id: user.id,
          credential_id: credential_id,
          public_key: public_key,
          sign_count: 0
        })

        passkey = %{private_key: private_key, credential_id: credential_id}
        Process.put({:stored_passkey, user.id}, passkey)
        passkey

      passkey ->
        passkey
    end
  end

  defp passkey_register(conn, user, extra_params \\ %{}) do
    {:ok, challenge} = Passkeys.issue_registration_challenge(user)
    handle = challenge["challenge_handle"]
    {:ok, record} = Passkeys.fetch_registration_challenge(handle)

    {private_key, pub_point} = :crypto.generate_key(:ecdh, :secp256r1) |> swap()
    credential_id = :crypto.strong_rand_bytes(32)

    <<4, x::binary-size(32), y::binary-size(32)>> = pub_point
    cose_key = CBOR.encode(%{1 => 2, 3 => -7, -1 => 1, -2 => x, -3 => y})

    # UP=1, UV=1, AT=1
    auth_data =
      <<rp_id_hash()::binary, 0x45, 1::unsigned-big-integer-32, 0::128,
        byte_size(credential_id)::unsigned-big-integer-16,
        credential_id::binary, cose_key::binary>>

    attestation_object =
      CBOR.encode(%{
        "fmt" => "none",
        "attStmt" => %{},
        "authData" => %CBOR.Tag{tag: :bytes, value: auth_data}
      })

    params = %{
      "challenge_handle" => handle,
      "challenge" => Base.url_encode64(record.challenge, padding: false),
      "credential_id" => Base.encode64(credential_id, padding: false),
      "attestation_object" => Base.encode64(attestation_object, padding: false),
      "client_data_json" =>
        Base.encode64(client_data_json("webauthn.create", record.challenge),
          padding: false
        )
    }

    register_conn =
      post(
        conn,
        ~p"/api/v1/auth/passkeys/register",
        Map.merge(params, extra_params)
      )

    {register_conn, json_response(register_conn, 201),
     %{private_key: private_key, credential_id: credential_id}}
  end

  defp passkey_assert(conn, user, passkey, sign_count, extra_params \\ %{}) do
    challenge_conn =
      post(conn, ~p"/api/v1/auth/passkeys/assert/challenge", %{
        username: user.username
      })

    handle = json_response(challenge_conn, 200)["challenge_handle"]
    {:ok, record} = Passkeys.fetch_assertion_challenge(handle)

    # UP=1, UV=1
    auth_data =
      <<rp_id_hash()::binary, 0x05, sign_count::unsigned-big-integer-32>>

    client_data = client_data_json("webauthn.get", record.challenge)

    signature =
      :crypto.sign(
        :ecdsa,
        :sha256,
        auth_data <> :crypto.hash(:sha256, client_data),
        [passkey.private_key, :secp256r1]
      )

    params = %{
      "challenge_handle" => handle,
      "challenge" => Base.url_encode64(record.challenge, padding: false),
      "credential_id" => Base.encode64(passkey.credential_id, padding: false),
      "authenticator_data" => Base.encode64(auth_data, padding: false),
      "client_data_json" => Base.encode64(client_data, padding: false),
      "signature" => Base.encode64(signature, padding: false)
    }

    assert_conn =
      post(
        challenge_conn,
        ~p"/api/v1/auth/passkeys/assert",
        Map.merge(params, extra_params)
      )

    {assert_conn, json_response(assert_conn, 201)}
  end

  defp swap({pub, priv}), do: {priv, pub}

  defp rp_id_hash, do: :crypto.hash(:sha256, @webauthn_rp_id)

  defp client_data_json(type, challenge_bytes) do
    Jason.encode!(%{
      "type" => type,
      "challenge" => Base.url_encode64(challenge_bytes, padding: false),
      "origin" => @webauthn_origin,
      "crossOrigin" => false
    })
  end
end
