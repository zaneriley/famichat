defmodule Famichat.Chat.CipherSuiteTest do
  @moduledoc """
  A harness check for SEC-01: the MLS cipher suite is named in two places
  only, one for each side of the protocol.

    * the client core: `famichat_mls_core::execute::CIPHERSUITE`;
    * the server: `famichat_mls_validator::check::CIPHERSUITE`. The Elixir
      code and the test-only client take it from there.

  The two must name the same suite. That they agree in fact is proven by
  `KeyPackagesTest`: the golden KeyPackage, which the core's suite made,
  passes the server check.

  Test code may name other suites (the validator tests name the classical
  suite to prove that it is refused). Production source may not.
  """
  use ExUnit.Case, async: true

  @definitions %{
    "infra/famichat_mls_core/src/execute.rs" => "the client core",
    "infra/mls_validator/src/check.rs" => "the server check"
  }

  @suite ~r/Ciphersuite::(MLS_\w+)/
  @elixir_suite ~r/@cipher_suite\b|cipher_suite:\s*0x/

  @tag req: "SEC-01"
  test "only the core and the server check name a cipher suite" do
    assert suite_names(production_rust()) == expected()

    assert Enum.filter(
             Path.wildcard("lib/**/*.ex"),
             &(File.read!(&1) =~ @elixir_suite)
           ) ==
             [],
           "Elixir reads the suite from the validator NIF; it has no copy"
  end

  @tag req: "SEC-05"
  test "the one suite is the hybrid post-quantum suite" do
    assert MapSet.new(Map.values(suite_names(production_rust()))) ==
             MapSet.new(["MLS_128_MLKEM768X25519_AES128GCM_SHA256_Ed25519"])
  end

  @tag req: "SEC-01"
  test "a planted third copy or a different suite fails the check" do
    files = production_rust()
    third = Map.put(files, "infra/outbox/src/lib.rs", "Ciphersuite::MLS_128_X")
    refute suite_names(third) == expected()

    changed =
      Map.update!(files, "infra/mls_validator/src/check.rs", fn source ->
        String.replace(source, "MLKEM768X25519", "DHKEMX25519")
      end)

    refute MapSet.size(MapSet.new(Map.values(suite_names(changed)))) == 1
  end

  # Production Rust source: each crate's `src`, not its tests or examples.
  defp production_rust do
    "infra/*/src/**/*.rs"
    |> Path.wildcard()
    |> Map.new(&{&1, File.read!(&1)})
  end

  # file => the one suite it names; a file that names two suites is kept as
  # a list, so it never equals `expected/0`.
  defp suite_names(files) do
    files
    |> Enum.flat_map(fn {file, source} ->
      case Regex.scan(@suite, source, capture: :all_but_first) |> Enum.uniq() do
        [] -> []
        [[name]] -> [{file, name}]
        many -> [{file, many}]
      end
    end)
    |> Map.new()
  end

  defp expected do
    names = suite_names(production_rust())
    Map.new(@definitions, fn {file, _side} -> {file, Map.get(names, file)} end)
  end
end
