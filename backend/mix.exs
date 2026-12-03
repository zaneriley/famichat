defmodule Famichat.MixProject do
  use Mix.Project

  def project do
    [
      app: :famichat,
      version: "0.0.1",
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      compilers: compilers(Mix.env()),
      start_permanent: Mix.env() == :prod,
      build_path:
        if(System.get_env("DOCKER_BUILD"), do: "/mix/_build", else: "_build"),
      deps_path:
        if(System.get_env("DOCKER_BUILD"), do: "/mix/deps", else: "deps"),
      aliases: aliases(),
      deps: deps(),
      dialyzer: [
        # :credo is here for the custom checks in lib/credo_checks.
        plt_add_apps: [:ex_unit, :mix, :credo],
        ignore_warnings: ".dialyzer_ignore.exs",
        # Keep the core PLTs next to the project PLT, so that CI caches one
        # folder (see .github/workflows/lint.yml).
        plt_core_path: "priv/plts",
        plt_file: {:no_warn, "priv/plts/dialyzer.plt"}
      ],

      # Documentation
      name: "Famichat",
      source_url: "https://github.com/your-user/famichat",
      homepage_url: "https://github.com/your-user/famichat",
      docs: docs()
    ]
  end

  def application do
    [
      mod: {Famichat.Application, []},
      extra_applications: [:logger, :runtime_tools, :cloak]
    ]
  end

  defp compilers(:test), do: Mix.compilers()
  defp compilers(_), do: [:boundary] ++ Mix.compilers()

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:bcrypt_elixir, "~> 4.0"},
      {:cachex, "~> 4.1"},
      {:cowboy, "~> 2.21"},
      {:credo, "~> 1.7.19", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4.9", only: [:dev, :test], runtime: false},
      {:dns_cluster, "~> 0.3.1"},
      {:earmark, "~> 1.4.50"},
      {:ecto_sql, "~> 3.14.0"},
      {:ex_doc, "~> 0.40.5", only: :dev, runtime: false},
      {:ex_machina, "~> 2.8.2", only: :test},
      {:finch, "~> 0.25.0"},
      {:file_system, "~> 1.1.1"},
      {:lazy_html, "~> 0.1.16", only: :test},
      {:gettext, "~> 1.0.2"},
      {:heroicons, "~> 0.5.7"},
      {:jason, "~> 1.4.5"},
      {:logfmt_ex, "~> 0.4.2"},
      {:mox, "~> 1.3.2", only: :test},
      {:stream_data, "~> 1.4", only: :test},
      {:phoenix, "~> 1.8.17"},
      {:phoenix_ecto, "~> 4.7.0"},
      {:phoenix_html, "~> 4.4.0"},
      {:phoenix_live_dashboard, "~> 0.9.1"},
      {:phoenix_live_reload, "~> 1.7.0", only: :dev},
      {:phoenix_live_view, "~> 1.2.15"},
      {:plug_cowboy, "~> 2.9"},
      {:postgrex, "~> 0.23.0"},
      {:rustler, "~> 0.38.0", runtime: false},
      {:sobelow, "~> 0.19", only: [:dev, :test], runtime: false},
      {:swoosh, "~> 1.30.0"},
      {:telemetry_metrics, "~> 1.2.0"},
      {:telemetry_poller, "~> 1.3.0"},
      {:timex, "~> 4.0"},
      {:yamerl, "~> 0.10.0"},
      {:uuid, "~> 1.1.8"},
      {:telemetry_test, "~> 0.1.2", only: :test},
      {:cloak_ecto, "~> 1.3"},
      {:wax_, "~> 0.7"},
      {:boundary, "~> 0.12", runtime: false}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ecto.setup", "cmd npm install --prefix assets"],
      "ecto.setup": ["ecto.create", "ecto.migrate"],
      "ecto.setup_with_seed": ["ecto.setup", "ecto.seed"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"],
      "ecto.seed": ["run priv/repo/seeds.exs"]
    ]
  end

  defp docs do
    [
      # The main page in the docs
      main: "overview",
      extras: [
        "guides/overview.md": [title: "Project Overview"],
        "guides/messaging.md": [title: "Messaging Implementation"],
        "guides/telemetry.md": [title: "Telemetry & Performance"]
      ],
      groups_for_extras: [
        Guides: ~r/guides\/.*/
      ],
      groups_for_modules: [
        Chat: [
          Famichat.Chat,
          ~r/Famichat\.Chat\..*/
        ],
        Accounts: [
          Famichat.Accounts,
          ~r/Famichat\.Accounts\..*/
        ],
        Web: [
          FamichatWeb,
          ~r/FamichatWeb\..*/
        ]
      ]
    ]
  end
end
