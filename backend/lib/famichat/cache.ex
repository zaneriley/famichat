defmodule Famichat.Cache do
  @moduledoc """
  Starts the Cachex table `:content_cache`. Its only user is
  `Famichat.Auth.RateLimit`, which calls Cachex directly.

  Set `config :famichat, :cache, disabled: true` to start no table and turn
  rate limiting off (dev does this).
  """

  @cache_name :content_cache

  @spec child_spec(any()) :: Supervisor.child_spec()
  def child_spec(_opts) do
    if disabled?() do
      %{id: __MODULE__, start: {__MODULE__, :start_link_disabled, []}}
    else
      cache_opts = Application.get_env(:famichat, :cache, [])
      %{id: __MODULE__, start: {Cachex, :start_link, [@cache_name, cache_opts]}}
    end
  end

  @doc false
  @spec start_link_disabled() :: Agent.on_start()
  def start_link_disabled do
    Agent.start_link(fn -> %{} end, name: @cache_name)
  end

  @doc "True when the cache, and so rate limiting, is turned off."
  @spec disabled?() :: boolean()
  def disabled? do
    Application.get_env(:famichat, :cache, [])[:disabled] == true
  end
end
