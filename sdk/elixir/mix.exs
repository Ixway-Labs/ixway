defmodule IxwayClient.MixProject do
  use Mix.Project

  @source_url "https://github.com/Ixway-Labs/ixway"
  @version "0.1.0"

  def project do
    [
      app: :ixway_client,
      version: @version,
      elixir: "~> 1.17",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      test_ignore_filters: ["test/plumbline/standard.exs"],
      description: "First-party Elixir client conventions for the ixway model gateway",
      package: package(),
      name: "Ixway Client",
      source_url: @source_url,
      homepage_url: @source_url,
      docs: docs(),
      dialyzer: [plt_file: {:no_warn, "priv/plts/dialyzer.plt"}]
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:jason, "~> 1.4"},
      {:opentelemetry_api, "~> 1.5"},
      {:req, "~> 0.5"},
      {:plug, "~> 1.18", only: :test},
      {:plumbline, "== 0.9.0", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: [:dev, :test], runtime: false},
      {:opentelemetry, "~> 1.7", only: :test}
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url},
      files: ~w(lib .formatter.exs mix.exs README.md CHANGELOG.md LICENSE NOTICE)
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md"],
      source_ref: "main",
      source_url: @source_url
    ]
  end
end
