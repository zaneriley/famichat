# Loads every test file the way `mix test` does, without running a test and
# without a database, and writes one ratchet key per compiler warning:
#
#   test/famichat/chat/message_service_test.exs|variable "m1" is unused|1
#
# The fields are file, the first line of the warning, and a counter that
# numbers equal keys. There is no line number.
#
# Usage (MIX_ENV=test): mix run --no-start scripts/lint/test_warnings.exs <keys-file>
#
# A warning in a test file often hides a broken test: an unused variable is
# usually a value the test meant to assert on.

[keys_file] = System.argv()

ExUnit.start(autorun: false)

files = "test/**/*_test.exs" |> Path.wildcard() |> Enum.sort()
root = File.cwd!() <> "/"

warnings =
  case Kernel.ParallelCompiler.require(files, return_diagnostics: true) do
    {:ok, _modules, %{compile_warnings: compile, runtime_warnings: runtime}} ->
      compile ++ runtime

    {:error, errors, _warnings} ->
      for error <- errors do
        IO.puts(:stderr, "test_warnings: #{error.file}: #{error.message}")
      end

      System.halt(1)
  end

keys =
  warnings
  |> Enum.sort_by(&{&1.file, &1.position})
  |> Enum.map(fn warning ->
    file = String.replace_prefix(to_string(warning.file), root, "")
    message = warning.message |> String.split("\n") |> hd() |> String.trim()
    "#{file}|#{String.replace(message, "|", "/")}"
  end)
  |> Enum.reduce({[], %{}}, fn key, {keys, seen} ->
    n = Map.get(seen, key, 0) + 1
    {["#{key}|#{n}" | keys], Map.put(seen, key, n)}
  end)
  |> elem(0)
  |> Enum.reverse()

File.write!(keys_file, Enum.map(keys, &[&1, "\n"]))
IO.puts("test_warnings: #{length(files)} test files, #{length(keys)} warnings")
