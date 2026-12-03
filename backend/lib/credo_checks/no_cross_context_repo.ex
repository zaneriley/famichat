if Code.ensure_loaded?(Credo.Check) do
  defmodule Credo.Check.Custom.NoCrossContextRepo do
    use Boundary, top_level?: true, deps: [], exports: []

    use Credo.Check,
      base_priority: :high,
      category: :design,
      explanations: [
        check: """
        A context reads and writes only its own schemas. To change or read
        a row that another context owns, call that context.

        The contexts are in "Messaging Contexts and Aggregates" in
        `docs/ia-boundary-guardrails.md`:

          * Identity: `Famichat.Auth.*` and `Famichat.Accounts.*`
          * Family: the family modules in `Famichat.Auth`, `Famichat.Chat`
            and `Famichat.Accounts` (listed in `context_of/1` below)
          * Conversations: the rest of `Famichat.Chat.*`
          * Notifications: `Famichat.Notifications.*`

        This check reports, in a context module, a module of another context
        that appears:

          * in the arguments of a `Repo` call, or earlier in a pipe that ends
            in a `Repo` call (`Repo.get(User, id)`,
            `%Family{} |> Family.changeset(a) |> Repo.insert()`);
          * on the right of `in` in a query (`from f in Family`);
          * as the module of a `changeset` function (`User.changeset(u, a)`).

        It cannot follow a query or a changeset through a variable, so it
        misses some cases. Boundary still checks every call at compile time.

        Test files, mix tasks and the web layer are not checked here. The web
        layer has `NoRepoInWeb` and its boundary.
        """
      ]

    @impl true
    def run(%Credo.SourceFile{filename: filename} = source_file, params) do
      ast = Credo.SourceFile.ast(source_file)
      own = ast |> first_module_name() |> context_of()

      if own != nil and checked_file?(filename) do
        issues(ast, own, IssueMeta.for(source_file, params))
      else
        []
      end
    end

    defp issues(ast, own, issue_meta) do
      aliases = collect_aliases(ast)

      {_ast, issues} =
        Macro.prewalk(ast, [], fn node, acc ->
          {node, acc ++ find(node, own, aliases, issue_meta)}
        end)

      issues |> Enum.uniq() |> Enum.sort_by(& &1.line_no)
    end

    defp checked_file?(filename) do
      String.contains?(filename, "lib/famichat/") and
        not String.contains?(filename, "/test/")
    end

    @doc false
    # The context of a module name, or nil for shared modules such as Repo.
    def context_of(nil), do: nil

    def context_of(["Famichat", "Chat", "Family" | _]), do: :family
    # lexicon:allow household old name
    def context_of(["Famichat", "Auth", "Households" | _]), do: :family

    # lexicon:allow HouseholdMembership old name
    def context_of(["Famichat", "Accounts", "HouseholdMembership" | _]),
      do: :family

    def context_of(["Famichat", "Chat" | _]), do: :conversations
    def context_of(["Famichat", "Auth" | _]), do: :identity
    def context_of(["Famichat", "Accounts" | _]), do: :identity
    def context_of(["Famichat", "Notifications" | _]), do: :notifications
    def context_of(_), do: nil

    defp first_module_name(ast) do
      {_ast, name} =
        Macro.prewalk(ast, nil, fn
          {:defmodule, _, [{:__aliases__, _, parts} | _]} = node, nil ->
            {node, Enum.map(parts, &to_string/1)}

          node, acc ->
            {node, acc}
        end)

      name
    end

    # alias A.B.C            -> C => A.B.C
    # alias A.B.C, as: D     -> D => A.B.C
    # alias A.B.{C, D}       -> C => A.B.C, D => A.B.D
    defp collect_aliases(ast) do
      {_ast, aliases} =
        Macro.prewalk(ast, %{}, fn
          {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, [as]}]]} =
              node,
          acc ->
            {node, Map.put(acc, as, parts)}

          {:alias, _, [{:__aliases__, _, parts}]} = node, acc ->
            {node, Map.put(acc, List.last(parts), parts)}

          {:alias, _, [{{:., _, [{:__aliases__, _, base}, :{}]}, _, children}]} =
              node,
          acc ->
            acc =
              Enum.reduce(children, acc, fn
                {:__aliases__, _, child}, inner ->
                  Map.put(inner, List.last(child), base ++ child)

                _other, inner ->
                  inner
              end)

            {node, acc}

          node, acc ->
            {node, acc}
        end)

      aliases
    end

    defp resolve({:__aliases__, _, [first | rest]}, aliases)
         when is_atom(first) do
      parts = Map.get(aliases, first, [first]) ++ rest
      Enum.map(parts, &to_string/1)
    end

    defp resolve(_other, _aliases), do: nil

    defp repo?(node, aliases),
      do: resolve(node, aliases) == ["Famichat", "Repo"]

    # x |> ... |> Repo.fun(args)
    defp find(
           {:|>, _, [lhs, {{:., _, [repo, _fun]}, _, args}]},
           own,
           aliases,
           issue_meta
         ) do
      if repo?(repo, aliases) do
        foreign_modules([lhs | args], own, aliases, issue_meta)
      else
        []
      end
    end

    # Repo.fun(args) and Schema.changeset(args)
    defp find({{:., _, [module, fun]}, _, args}, own, aliases, issue_meta)
         when is_list(args) and is_atom(fun) do
      cond do
        repo?(module, aliases) ->
          foreign_modules(args, own, aliases, issue_meta)

        String.ends_with?(Atom.to_string(fun), "changeset") ->
          foreign_modules([module], own, aliases, issue_meta)

        true ->
          []
      end
    end

    # from x in Schema / join(q, :inner, [a], x in Schema, ...)
    defp find(
           {:in, _, [_binding, {:__aliases__, _, _} = schema]},
           own,
           aliases,
           issue_meta
         ) do
      foreign_modules([schema], own, aliases, issue_meta)
    end

    defp find(_node, _own, _aliases, _issue_meta), do: []

    defp foreign_modules(asts, own, aliases, issue_meta) do
      {_ast, found} =
        Macro.prewalk(asts, [], fn
          # The body of `Repo.transaction(fn -> ... end)` may call other
          # contexts; that is the right way to cross, so it is not read.
          {:fn, _, _}, acc ->
            {nil, acc}

          {:__aliases__, meta, _} = node, acc ->
            {node, maybe_issue(node, meta, own, aliases, issue_meta, acc)}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp maybe_issue(node, meta, own, aliases, issue_meta, acc) do
      case resolve(node, aliases) do
        nil ->
          acc

        parts ->
          other = context_of(parts)

          if other != nil and other != own do
            [
              issue_for(
                issue_meta,
                meta[:line],
                Enum.join(parts, "."),
                own,
                other
              )
              | acc
            ]
          else
            acc
          end
      end
    end

    defp issue_for(issue_meta, line_no, module, own, other) do
      format_issue(
        issue_meta,
        message:
          "The #{own} context uses Repo on #{module}, which the #{other} " <>
            "context owns. Call a function of that context instead.",
        trigger: module,
        line_no: line_no
      )
    end
  end
end
