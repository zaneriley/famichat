defmodule FamichatWeb.ChannelCase do
  @moduledoc """
  This module defines the test case to be used by
  channel tests.

  Such tests rely on `Phoenix.ChannelTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use FamichatWeb.ChannelCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import FamichatWeb.ChannelCase

      @endpoint FamichatWeb.Endpoint
    end
  end

  @doc """
  Connects to `FamichatWeb.UserSocket` with an access token, as a client
  that is not a browser does: in the `x-famichat-access-token` header.
  """
  defmacro connect_with_access_token(token) do
    quote do
      connect(FamichatWeb.UserSocket, %{},
        connect_info: %{
          x_headers: [{"x-famichat-access-token", unquote(token)}]
        }
      )
    end
  end

  setup tags do
    pid =
      Ecto.Adapters.SQL.Sandbox.start_owner!(Famichat.Repo,
        shared: not tags[:async]
      )

    Famichat.DataCase.check_constraints_now()
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    :ok
  end
end
