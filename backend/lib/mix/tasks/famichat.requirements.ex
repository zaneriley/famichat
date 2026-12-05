defmodule Mix.Tasks.Famichat.Requirements do
  @shortdoc "Fails when a built requirement has no test, or a test names an unknown id"

  @moduledoc """
  Checks that the messaging requirements register and the tests agree.

  The register is `docs/requirements.yml`. A test claims a requirement with
  `@tag req: "MSG-07"`, `@tag req: ["MSG-07", "MSG-09"]`, or the same on
  `@moduletag` or `@describetag`. A claim counts only for a test that CI
  runs and that asserts something (see `claimed_ids/1`).

  A Rust test of the client core claims one with a `// req: MSG-07` line
  (ids split by `, `) right above `#[test]`, and counts only when its body
  calls an `assert` macro (see `rust_claimed_ids/1`).

  A JavaScript test of the page (vitest) claims one with a `// req: ATT-05`
  line right above `it(`, and counts only when its body calls `expect(`
  (see `js_claimed_ids/1`).

  The check fails when:

    * the register is malformed (an id twice, a bad id, an unknown status);
    * a requirement with status `done` or `partial` has no test;
    * a test names an id that is not in the register.

  Usage:

      mix famichat.requirements
      mix famichat.requirements --register path/to.yml --tests "test/**/*.exs" \\
        --rust "infra/*/src/**/*.rs"
  """

  use Boundary, top_level?: true, deps: [], exports: []
  use Mix.Task

  @statuses ~w(done partial missing later)
  @needs_test ~w(done partial)
  @id ~r/^[A-Z]{3}-\d{2}$/

  @impl Mix.Task
  def run(args) do
    {opts, _rest, _invalid} =
      OptionParser.parse(args,
        strict: [
          register: :string,
          tests: :string,
          rust: :string,
          js: :string
        ]
      )

    register = Keyword.get(opts, :register, "../docs/requirements.yml")
    requirements = load_register!(register)
    claims = all_claims(opts)

    case check(requirements, claims) do
      {:ok, summary} ->
        Mix.shell().info(summary)

      {:error, problems} ->
        Enum.each(problems, fn problem -> Mix.shell().error(problem) end)
        Mix.raise("requirements check failed: #{length(problems)} problem(s)")
    end
  end

  # Claims of the ExUnit tests, the Rust tests of the client core and the
  # JavaScript tests of the page.
  defp all_claims(opts) do
    tests = Keyword.get(opts, :tests, "test/**/*.exs")
    rust = Keyword.get(opts, :rust, "infra/*/{src,tests}/**/*.rs")
    js = Keyword.get(opts, :js, "assets/tests/js/**/*.{js,ts}")

    [
      scan_tests(Path.wildcard(tests)),
      scan_tests(Path.wildcard(rust), &rust_claimed_ids/1),
      scan_tests(Path.wildcard(js), &js_claimed_ids/1)
    ]
    |> Enum.reduce(&Map.merge(&2, &1, fn _id, a, b -> a ++ b end))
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
  @spec scan_tests([Path.t()], (String.t() -> [String.t()])) ::
          %{String.t() => [Path.t()]}
  def scan_tests(files, claimed \\ &claimed_ids/1) do
    files
    |> Enum.flat_map(fn file ->
      file
      |> File.read!()
      |> claimed.()
      |> Enum.map(&{&1, file})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {id, files} -> {id, Enum.uniq(files)} end)
  end

  @doc """
  Returns the requirement ids that the tests in `source` claim.

  The file is parsed, not searched as text, so a tag inside a string or a
  comment claims nothing. A `req` tag (`@tag`, `@describetag` or
  `@moduletag`) counts for a test only when that test:

    * is not tagged `known_failure`, `pending` or `skip` (CI excludes those);
    * has a body that calls `assert*`, `refute*` or `flunk`, directly or
      through a function of the same file that does.
  """
  @spec claimed_ids(String.t()) :: [String.t()]
  def claimed_ids(source) do
    ast = Code.string_to_quoted!(source)
    helpers = asserting_functions(ast)

    ast
    |> statements()
    |> walk(%{module: [], describe: [], next: []}, helpers)
    |> elem(0)
    |> Enum.uniq()
  end

  @rust_test ~r/^([ \t]*)\/\/ req: ([A-Z]{3}-\d{2}(?:, [A-Z]{3}-\d{2})*)[ \t]*\n\1#\[test\]\n\1fn \w+\(\) \{\n(.*?)\n\1\}$/ms

  @doc """
  Returns the requirement ids that the Rust tests in `source` claim: a
  `// req: ...` line right above `#[test]` and a `fn` at the same indent,
  whose body (up to the `}` at that indent) calls `assert!`, `assert_eq!`
  or `assert_ne!`.
  """
  @spec rust_claimed_ids(String.t()) :: [String.t()]
  def rust_claimed_ids(source) do
    @rust_test
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.filter(fn [_indent, _ids, body] ->
      Regex.match?(~r/\bassert(_eq|_ne)?!/, body)
    end)
    |> Enum.flat_map(fn [_indent, ids, _body] -> String.split(ids, ", ") end)
    |> Enum.uniq()
  end

  @js_test ~r/^([ \t]*)\/\/ req: ([A-Z]{3}-\d{2}(?:, [A-Z]{3}-\d{2})*)[ \t]*\n\1it\((.*?)\n\1\}\);$/ms

  @doc """
  Returns the requirement ids that the JavaScript tests in `source` claim:
  a `// req: ...` line right above `it(` at the same indent, whose body (up
  to the `});` at that indent) calls `expect(`.
  """
  @spec js_claimed_ids(String.t()) :: [String.t()]
  def js_claimed_ids(source) do
    @js_test
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.filter(fn [_indent, _ids, body] -> body =~ "expect(" end)
    |> Enum.flat_map(fn [_indent, ids, _body] -> String.split(ids, ", ") end)
    |> Enum.uniq()
  end

  @excluded [:known_failure, :pending, :skip]

  defp walk(statements, tags, helpers) do
    Enum.reduce(statements, {[], tags}, fn statement, {ids, tags} ->
      {found, tags} = visit(statement, tags, helpers)
      {ids ++ found, tags}
    end)
  end

  defp visit({:defmodule, _, [_name, [do: body]]}, tags, helpers) do
    {ids, _} =
      walk(statements(body), %{module: [], describe: [], next: []}, helpers)

    {ids, tags}
  end

  defp visit({:describe, _, [_name, [do: body]]}, tags, helpers) do
    {ids, _} = walk(statements(body), %{tags | describe: [], next: []}, helpers)
    {ids, %{tags | next: []}}
  end

  defp visit({:@, _, [{attr, _, [value]}]}, tags, _helpers)
       when attr in [:moduletag, :describetag, :tag] do
    key = %{moduletag: :module, describetag: :describe, tag: :next}[attr]
    {[], Map.update!(tags, key, &(&1 ++ tag_entries(value)))}
  end

  defp visit({kind, _, args}, tags, helpers)
       when kind in [:test, :property] and is_list(args) do
    all = tags.module ++ tags.describe ++ tags.next
    {claims(all, test_body(args), helpers), %{tags | next: []}}
  end

  defp visit(_statement, tags, _helpers), do: {[], tags}

  defp claims(tags, body, helpers) do
    excluded? = Enum.any?(tags, fn {key, _} -> key in @excluded end)

    if excluded? or not asserts?(body, helpers) do
      []
    else
      for {:req, value} <- tags, id <- List.wrap(value), is_binary(id), do: id
    end
  end

  defp tag_entries(value) when is_list(value) do
    Enum.flat_map(value, fn
      {key, v} -> [{key, v}]
      key when is_atom(key) -> [{key, true}]
      _ -> []
    end)
  end

  defp tag_entries(key) when is_atom(key), do: [{key, true}]
  defp tag_entries(_value), do: []

  defp test_body(args) do
    case List.last(args) do
      [{:do, body} | _] -> body
      _ -> nil
    end
  end

  # Names of the functions in the file whose body asserts directly.
  defp asserting_functions(ast) do
    {_, names} =
      Macro.prewalk(ast, MapSet.new(), fn
        {kind, _, [head, [{:do, body} | _]]} = node, acc
        when kind in [:def, :defp] ->
          if asserts?(body, MapSet.new()),
            do: {node, MapSet.put(acc, function_name(head))},
            else: {node, acc}

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp function_name({:when, _, [head | _]}), do: function_name(head)
  defp function_name({name, _, _}) when is_atom(name), do: name
  defp function_name(_head), do: nil

  defp asserts?(nil, _helpers), do: false

  defp asserts?(body, helpers) do
    {_, found?} =
      Macro.prewalk(body, false, fn
        {name, _, args} = node, false when is_atom(name) and is_list(args) ->
          {node, assertion?(name) or MapSet.member?(helpers, name)}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp assertion?(name) do
    text = Atom.to_string(name)
    String.starts_with?(text, ["assert", "refute"]) or name == :flunk
  end

  defp statements({:__block__, _, list}), do: list
  defp statements(nil), do: []
  defp statements(other), do: [other]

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
