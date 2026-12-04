defmodule Mix.Tasks.Famichat.Requirements do
  @shortdoc "Fails when a built requirement has no test, or a test names an unknown id"

  @moduledoc """
  Checks that the messaging requirements register and the tests agree.

  The register is `docs/requirements.yml`. A test claims a requirement with
  `@tag req: "MSG-07"`, `@tag req: ["MSG-07", "MSG-09"]`, or the same on
  `@moduletag` or `@describetag`.

  The check fails when:

    * the register is malformed (an id twice, a bad id, an unknown status);
    * a requirement with status `done` or `partial` has no test;
    * a test names an id that is not in the register.

  Usage:

      mix famichat.requirements
      mix famichat.requirements --register path/to.yml --tests "test/**/*.exs"
  """

  use Boundary, top_level?: true, deps: [], exports: []
  use Mix.Task

  @statuses ~w(done partial missing later)
  @needs_test ~w(done partial)
  @id ~r/^[A-Z]{3}-\d{2}$/
  @tag_line ~r/@(?:module|describe)?tag\s+req:\s*(\[[^\]]*\]|"[^"]*")/
  @quoted_id ~r/"([^"]*)"/

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args, strict: [register: :string, tests: :string])

    register = Keyword.get(opts, :register, "../docs/requirements.yml")
    tests = Keyword.get(opts, :tests, "test/**/*.exs")

    requirements = load_register!(register)
    claims = scan_tests(Path.wildcard(tests))

    case check(requirements, claims) do
      {:ok, summary} ->
        Mix.shell().info(summary)

      {:error, problems} ->
        Enum.each(problems, fn problem -> Mix.shell().error(problem) end)
        Mix.raise("requirements check failed: #{length(problems)} problem(s)")
    end
  end

  @doc """
  Reads the register. Returns a list of `%{id: id, status: status}` maps.
  """
  @spec load_register!(Path.t()) :: [%{id: String.t(), status: String.t()}]
  def load_register!(path) do
    {:ok, _apps} = Application.ensure_all_started(:yamerl)

    [doc] =
      :yamerl_constr.file(String.to_charlist(path), detailed_constr: false)

    doc
    |> to_map()
    |> Map.fetch!("requirements")
    |> Enum.map(fn entry ->
      entry = to_map(entry)
      %{id: entry["id"], status: entry["status"]}
    end)
  end

  @doc """
  Finds every requirement id claimed by a test file.
  Returns a map of id to the files that claim it.
  """
  @spec scan_tests([Path.t()]) :: %{String.t() => [Path.t()]}
  def scan_tests(files) do
    files
    |> Enum.flat_map(fn file ->
      file
      |> File.read!()
      |> claimed_ids()
      |> Enum.map(&{&1, file})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, files} -> {id, Enum.uniq(files)} end)
  end

  @doc """
  Returns the requirement ids that `@tag req:` lines in `source` claim.
  """
  @spec claimed_ids(String.t()) :: [String.t()]
  def claimed_ids(source) do
    @tag_line
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.flat_map(fn [value] ->
      Regex.scan(@quoted_id, value, capture: :all_but_first) |> List.flatten()
    end)
  end

  @doc """
  Compares the register with the claimed ids.
  """
  @spec check([%{id: term(), status: term()}], %{String.t() => [Path.t()]}) ::
          {:ok, String.t()} | {:error, [String.t()]}
  def check(requirements, claims) do
    problems =
      malformed(requirements) ++
        untested(requirements, claims) ++ unknown(requirements, claims)

    if problems == [] do
      built = Enum.count(requirements, &(&1.status in @needs_test))

      {:ok,
       "requirements ok: #{length(requirements)} in the register, " <>
         "#{built} built, each with at least one test"}
    else
      {:error, problems}
    end
  end

  defp malformed(requirements) do
    duplicates =
      requirements
      |> Enum.frequencies_by(& &1.id)
      |> Enum.filter(fn {_id, n} -> n > 1 end)
      |> Enum.map(fn {id, _n} ->
        "register: id #{inspect(id)} appears twice"
      end)

    bad =
      Enum.flat_map(requirements, fn %{id: id, status: status} ->
        id_problem =
          if is_binary(id) and Regex.match?(@id, id),
            do: [],
            else: ["register: bad id #{inspect(id)} (use AAA-00)"]

        status_problem =
          if status in @statuses,
            do: [],
            else: [
              "register: #{inspect(id)} has unknown status #{inspect(status)}"
            ]

        id_problem ++ status_problem
      end)

    duplicates ++ bad
  end

  defp untested(requirements, claims) do
    for %{id: id, status: status} <- requirements,
        status in @needs_test,
        not Map.has_key?(claims, id) do
      "#{id} is #{status} but no test is tagged req: \"#{id}\""
    end
  end

  defp unknown(requirements, claims) do
    known = MapSet.new(requirements, & &1.id)

    for {id, files} <- Enum.sort(claims), not MapSet.member?(known, id) do
      "tests name #{inspect(id)}, which is not in the register: #{Enum.join(files, ", ")}"
    end
  end

  defp to_map(proplist) when is_list(proplist) do
    Map.new(proplist, fn {k, v} -> {to_string(k), to_value(v)} end)
  end

  defp to_value(v) when is_list(v) do
    cond do
      v == [] -> []
      Enum.all?(v, &is_integer/1) -> List.to_string(v)
      true -> v
    end
  end

  defp to_value(v), do: v
end
