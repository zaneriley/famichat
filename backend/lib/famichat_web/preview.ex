defmodule FamichatWeb.Preview do
  @moduledoc """
  Private test builds. The publisher replaces one pointer after both assets
  are complete. An open page keeps its own URLs through the next publish.
  """
  @enabled Application.compile_env(:famichat, :environment) in [:dev, :test]

  def current do
    with true <- @enabled,
         {:ok, data} <- File.read(".tmp/preview/current.json"),
         {:ok, %{"id" => id} = build} <- Jason.decode(data),
         true <- is_binary(id) and Regex.match?(~r/\A[A-Z2-7]{8}\z/, id) do
      Map.put(build, "phoenix", server_id())
    else
      _ -> nil
    end
  end

  # The publisher and serving VM measure the application BEAMs independently.
  # A shared checkout or a Git revision alone does not identify a running VM.
  def server_id do
    key = __MODULE__

    :persistent_term.get(key, nil) ||
      begin_snapshot(key)
  end

  defp begin_snapshot(key) do
    digest =
      :famichat
      |> Application.app_dir("ebin")
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Enum.map(&File.read!/1)
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    :persistent_term.put(key, digest)
    digest
  end
end
