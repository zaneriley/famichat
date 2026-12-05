defmodule FamichatWeb.DevRoutesTest do
  use FamichatWeb.ConnCase, async: true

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

      assert dev_paths == []
    end
  end

  defp dev_path?(path) do
    String.starts_with?(path, ["/api/test", "/admin"]) and
      not String.starts_with?(path, "/admin/dashboard")
  end
end
