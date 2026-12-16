defmodule PhoenixKitInstagram.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/mdon/phoenix_kit_instagram"

  def project do
    [
      app: :phoenix_kit_instagram,
      version: @version,
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      aliases: aliases(),
      description:
        "Instagram importer for PhoenixKit: follows public accounts and copies their posts into PhoenixKit storage. Not an official BeamLabEU module.",
      package: package(),
      dialyzer: [plt_add_apps: [:phoenix_kit, :mix]],
      name: "PhoenixKitInstagram",
      source_url: @source_url,
      docs: [main: "PhoenixKitInstagram", source_ref: @version]
    ]
  end

  # `:phoenix_kit` must be listed: PhoenixKit.ModuleDiscovery only scans
  # applications whose .app file names it, and without it the admin routes 404.
  def application do
    [extra_applications: [:logger, :phoenix_kit]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp aliases do
    [
      quality: ["format", "credo --strict"],
      "quality.ci": ["format --check-formatted", "credo --strict"],
      precommit: [
        "compile --force --warnings-as-errors",
        "deps.unlock --check-unused",
        "quality.ci"
      ]
    ]
  end

  # PhoenixKit resolves from Hex by default. For work against a local checkout,
  # export PHOENIX_KIT_PATH=../phoenix_kit (the same convention the official
  # modules use).
  defp pk_dep(app, requirement, opts \\ []) do
    case System.get_env(String.upcase(Atom.to_string(app)) <> "_PATH") do
      nil when opts == [] -> {app, requirement}
      nil -> {app, requirement, opts}
      path -> {app, [path: path, override: true] ++ opts}
    end
  end

  defp deps do
    [
      pk_dep(:phoenix_kit, ">= 3.12.0 and < 4.0.0"),
      {:phoenix_live_view, "~> 1.1"},
      {:req, "~> 0.5"},
      {:oban, "~> 2.20"},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:lazy_html, ">= 0.1.0", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md LICENSE)
    ]
  end
end
