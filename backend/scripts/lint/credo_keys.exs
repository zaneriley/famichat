# Turns `mix credo --format json` output into ratchet keys, one per line:
#
#   lib/famichat/chat/message_service.ex|Readability.Specs|Famichat.Chat.MessageService.send|send|1
#
# The fields are file, check, scope (the function), trigger, and a counter
# that numbers equal keys in line order. The key holds no line number, so
# moving code does not change it, but a second equal finding in the same
# function is still new.
#
# Usage: elixir scripts/lint/credo_keys.exs <credo-output-file>
#
# Mix can print compile lines before the JSON, so the JSON is read from the
# first line that starts with "{". Exits 1 when there is no JSON, so a crash
# of Credo never reads as "no findings".

[path] = System.argv()
text = File.read!(path)

json =
  case Regex.run(~r/^\{.*/ms, text) do
    [json] ->
      json

    nil ->
      IO.puts(:stderr, "credo_keys: no JSON in Credo output:\n" <> text)
      System.halt(1)
  end

issues =
  case JSON.decode(json) do
    {:ok, %{"issues" => issues}} when is_list(issues) ->
      issues

    other ->
      IO.puts(:stderr, "credo_keys: cannot read Credo JSON: #{inspect(other)}")
      System.halt(1)
  end

clean = fn value ->
  value
  |> to_string()
  |> String.replace(~r/[\r\n|]+/, " ")
end

issues
|> Enum.sort_by(&{&1["filename"], &1["line_no"] || 0, &1["column"] || 0})
|> Enum.map(fn issue ->
  check = String.replace_prefix(issue["check"], "Credo.Check.", "")

  Enum.map_join(
    [issue["filename"], check, issue["scope"], issue["trigger"]],
    "|",
    clean
  )
end)
|> Enum.reduce({[], %{}}, fn key, {keys, seen} ->
  n = Map.get(seen, key, 0) + 1
  {["#{key}|#{n}" | keys], Map.put(seen, key, n)}
end)
|> elem(0)
|> Enum.reverse()
|> Enum.each(&IO.puts/1)
