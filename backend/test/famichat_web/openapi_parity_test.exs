defmodule FamichatWeb.OpenApiParityTest do
  @moduledoc """
  The OpenAPI file (`docs/api/openapi.json`) and the router must list the
  same `/api/v1` operations. Agents read the file; if it drifts from the
  router, they call routes that do not exist or miss routes that do.
  """
  use ExUnit.Case, async: true

  alias Mix.Tasks.Famichat.Requirements

  @spec_path "../docs/api/openapi.json"
  @register "../docs/requirements.yml"

  defp spec, do: @spec_path |> File.read!() |> Jason.decode!()

  @doc false
  def spec_operations(spec) do
    for {path, methods} <- spec["paths"],
        {method, _op} <- methods,
        into: MapSet.new() do
      {String.upcase(method), path}
    end
  end

  @doc false
  def router_operations(routes) do
    for %{path: "/api/v1" <> _ = path, verb: verb} <- routes,
        into: MapSet.new() do
      {verb |> to_string() |> String.upcase(),
       Regex.replace(~r/:(\w+)/, path, "{\\1}")}
    end
  end

  defp diff_message(a, b) do
    a
    |> MapSet.difference(b)
    |> Enum.sort()
    |> Enum.map_join("\n", fn {m, p} -> "  #{m} #{p}" end)
  end

  @tag req: "API-02"
  test "every /api/v1 route is in the OpenAPI file, and every operation is a route" do
    in_spec = spec_operations(spec())
    in_router = router_operations(FamichatWeb.Router.__routes__())

    assert MapSet.difference(in_router, in_spec) == MapSet.new(),
           "routes missing from docs/api/openapi.json:\n" <>
             diff_message(in_router, in_spec)

    assert MapSet.difference(in_spec, in_router) == MapSet.new(),
           "operations in docs/api/openapi.json with no route:\n" <>
             diff_message(in_spec, in_router)
  end

  @tag req: "API-03"
  test "every operation declares the one error shape" do
    for {path, methods} <- spec()["paths"], {method, op} <- methods do
      assert get_in(op, [
               "responses",
               "default",
               "content",
               "application/json",
               "schema",
               "$ref"
             ]) ==
               "#/components/schemas/Error",
             "#{method} #{path} does not use the Error schema"
    end
  end

  test "the messages read names every kind and every system event" do
    description =
      spec()["paths"]["/api/v1/conversations/{id}/messages"]["get"][
        "description"
      ]

    for value <-
          Ecto.Enum.values(Famichat.Chat.Message, :kind) ++
            Ecto.Enum.values(Famichat.Chat.Message, :event) do
      assert description =~ Atom.to_string(value),
             "GET /conversations/{id}/messages does not name #{value}"
    end
  end

  test "every x-requirements id is in the register" do
    known =
      Requirements.load_register!(@register)
      |> MapSet.new(& &1.id)

    for {path, methods} <- spec()["paths"],
        {method, op} <- methods,
        id <- op["x-requirements"] || [] do
      assert MapSet.member?(known, id),
             "#{method} #{path} names #{id}, which is not in the register"
    end
  end

  describe "the check itself" do
    test "a route that is not in the file is found" do
      routes = [%{path: "/api/v1/conversations/:id/pins", verb: :put}]

      assert router_operations(routes) ==
               MapSet.new([{"PUT", "/api/v1/conversations/{id}/pins"}])

      refute MapSet.subset?(router_operations(routes), spec_operations(spec()))
    end

    test "routes outside /api/v1 are ignored" do
      assert router_operations([%{path: "/en/login", verb: :get}]) ==
               MapSet.new()
    end
  end
end
