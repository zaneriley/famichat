defmodule FamichatWeb.Plugs.CSPHeader.Prod do
  @moduledoc """
  Production environment specific CSP functions.
  """

  # 'wasm-unsafe-eval' lets the page compile WebAssembly (the outbox, and
  # later the MLS client core). It does not allow eval() of JavaScript.
  @spec script_src(String.t()) :: String.t()
  def script_src(all_hosts), do: "'self' #{all_hosts} 'wasm-unsafe-eval'"

  @spec frame_src() :: String.t()
  def frame_src, do: "'none'"

  @spec maybe_add_upgrade_insecure_requests(keyword()) :: keyword()
  def maybe_add_upgrade_insecure_requests(directives) do
    [{"upgrade-insecure-requests", ""} | directives]
  end
end
