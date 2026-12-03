# Turns `mix dialyzer --format ignore_file_strict` output into ratchet keys,
# one per line:
#
#   lib/famichat/auth/onboarding.ex|The function call issue will not succeed.|1
#
# The fields are file, the short warning text (white space folded to one
# space), and a counter that numbers equal keys in output order. There is no
# line number, so moving code does not change a key.
#
# Usage: elixir scripts/lint/dialyzer_keys.exs <dialyzer-output-file>
#
# Exits 1 when the output has no "Total errors:" line: Dialyzer did not get
# to the analysis (a PLT or compile failure), which must not read as "no
# warnings".

[path] = System.argv()
text = File.read!(path)

unless text =~ ~r/^Total errors: \d+/m do
  IO.puts(:stderr, "dialyzer_keys: Dialyzer did not finish:\n" <> text)
  System.halt(1)
end

# An entry is {"file", "text"}, and the text may run over several lines.
~r/^\{"([^"\n]+)", "(.*?)"\},\s*$/ms
|> Regex.scan(text, capture: :all_but_first)
|> Enum.map(fn [file, warning] ->
  warning = warning |> String.split() |> Enum.join(" ") |> String.replace("|", "/")
  "#{file}|#{warning}"
end)
|> Enum.reduce({[], %{}}, fn key, {keys, seen} ->
  n = Map.get(seen, key, 0) + 1
  {["#{key}|#{n}" | keys], Map.put(seen, key, n)}
end)
|> elem(0)
|> Enum.reverse()
|> Enum.each(&IO.puts/1)
