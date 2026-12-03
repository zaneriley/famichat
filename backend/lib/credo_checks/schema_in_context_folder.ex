if Code.ensure_loaded?(Credo.Check) do
  defmodule Credo.Check.Custom.SchemaInContextFolder do
    use Boundary, top_level?: true, deps: [], exports: []

    use Credo.Check,
      base_priority: :high,
      category: :design,
      explanations: [
        check: """
        A schema with a table (`schema "table" do`) lives in the folder of
        the context that owns it, and its module name starts with that
        context:

            lib/famichat/accounts/       Famichat.Accounts.*
            lib/famichat/auth/           Famichat.Auth.*
            lib/famichat/chat/           Famichat.Chat.*
            lib/famichat/notifications/  Famichat.Notifications.*

        So a table never belongs to the web layer, to a mix task or to a
        shared module, and the folder of a file tells which context writes
        the table. See the folder tree in `docs/ia-boundary-guardrails.md`.

        An `embedded_schema` has no table and may live anywhere.
        """
      ]

    @folders %{
      "accounts" => "Famichat.Accounts",
      "auth" => "Famichat.Auth",
      "chat" => "Famichat.Chat",
      "notifications" => "Famichat.Notifications"
    }

    @impl true
    def run(%Credo.SourceFile{filename: filename} = source_file, params) do
      if String.contains?(filename, "/test/") or
           String.starts_with?(filename, "test/") do
        []
      else
        issue_meta = IssueMeta.for(source_file, params)

        source_file
        |> Credo.SourceFile.ast()
        |> schema_modules()
        |> Enum.reject(fn {module, _line} -> allowed?(filename, module) end)
        |> Enum.map(fn {module, line} ->
          issue_for(issue_meta, line, module)
        end)
      end
    end

    # Each module in the file that declares `schema "table" do`, with the
    # line of that declaration.
    defp schema_modules(ast) do
      {_ast, found} =
        Macro.prewalk(ast, [], fn
          {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, acc ->
            name = Enum.map_join(parts, ".", &to_string/1)
            {node, acc ++ Enum.map(schema_lines(body), &{name, &1})}

          node, acc ->
            {node, acc}
        end)

      found
    end

    defp schema_lines(body) do
      {_ast, lines} =
        Macro.prewalk(body, [], fn
          # A nested module is read on its own.
          {:defmodule, _, _}, acc ->
            {nil, acc}

          {:schema, meta, [source, _block]} = node, acc
          when is_binary(source) ->
            {node, [meta[:line] | acc]}

          node, acc ->
            {node, acc}
        end)

      lines
    end

    defp allowed?(filename, module) do
      case Regex.run(~r{(?:^|/)lib/famichat/([a-z_]+)/}, filename) do
        [_, folder] ->
          case Map.fetch(@folders, folder) do
            {:ok, prefix} -> String.starts_with?(module, prefix <> ".")
            :error -> false
          end

        nil ->
          false
      end
    end

    defp issue_for(issue_meta, line_no, module) do
      format_issue(
        issue_meta,
        message:
          "Schema #{module} has a table, so it must live in the folder of the " <>
            "context that owns it (lib/famichat/<context>/) and be named after it.",
        trigger: module,
        line_no: line_no
      )
    end
  end
end
