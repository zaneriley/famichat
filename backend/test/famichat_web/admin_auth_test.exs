defmodule FamichatWeb.AdminAuthTest do
  use FamichatWeb.ConnCase, async: true

  import Plug.Conn, only: [put_req_header: 3]

  defp with_credentials(conn, username, password) do
    put_req_header(
      conn,
      "authorization",
      Plug.BasicAuth.encode_basic_auth(username, password)
    )
  end

  describe "GET /admin/dashboard" do
    test "returns 401 without credentials", %{conn: conn} do
      conn = get(conn, "/admin/dashboard")
      assert conn.status == 401
    end

    # The dashboard sends its root to its home page: past basic auth.
    test "lets the right credentials through", %{conn: conn} do
      conn =
        conn
        |> with_credentials("test-admin", "test-secret")
        |> get("/admin/dashboard")

      assert conn.status == 302
      assert redirected_to(conn) =~ "/admin/dashboard/"
    end

    test "returns 401 with wrong password", %{conn: conn} do
      conn =
        conn
        |> with_credentials("test-admin", "wrong")
        |> get("/admin/dashboard")

      assert conn.status == 401
    end
  end
end
