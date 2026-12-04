defmodule FamichatWeb.AdminMessageRoutesTest do
  use FamichatWeb.ConnCase, async: true

  import Plug.Conn, only: [put_req_header: 3]

  defp with_admin_auth(conn) do
    put_req_header(
      conn,
      "authorization",
      Plug.BasicAuth.encode_basic_auth("test-admin", "test-secret")
    )
  end

  describe "admin message tester routes" do
    test "serves /admin/message", %{conn: conn} do
      page = conn |> with_admin_auth() |> get("/admin/message")
      assert html_response(page, 200) =~ "message-test"
    end
  end

  # The dev and test router scopes hold exactly these routes. A new dev page
  # or alias has to be added here on purpose; a removed one stays removed.
  describe "dev and test routes" do
    test "are exactly the known set" do
      dev_paths =
        FamichatWeb.Router
        |> Phoenix.Router.routes()
        |> Enum.map(& &1.path)
        |> Enum.filter(&dev_path?/1)
        |> Enum.sort()
        |> Enum.uniq()

      assert dev_paths == ["/admin/message", "/api/test/broadcast"]
    end
  end

  defp dev_path?(path) do
    String.starts_with?(path, ["/api/test", "/admin"]) and
      not String.starts_with?(path, "/admin/dashboard")
  end
end
