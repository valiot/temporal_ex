defmodule TemporalEx.MixProject do
  use Mix.Project

  @source_url "https://github.com/valiot/temporal_ex"

  def project do
    [
      app: :temporal_ex,
      version: "0.4.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      description: "Ergonomic Temporal client SDK for Elixir",
      source_url: @source_url,
      package: package(),
      docs: docs(),
      deps: deps(),
      elixirc_paths: elixirc_paths(Mix.env())
    ]
  end

  def application do
    [
      extra_applications: [:logger]
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url}
    ]
  end

  defp docs do
    [
      main: "readme",
      extras: ["README.md", "CHANGELOG.md", "LICENSE"]
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  defp deps do
    [
      {:temporalio, "~> 1.64"},
      {:grpc, "~> 1.0 and >= 1.0.6"},
      {:gun, "~> 2.4"},
      {:castore, "~> 1.0"},
      {:jason, "~> 1.4"},

      # Dev/Test
      {:ex_doc, "~> 0.31", only: :dev, runtime: false},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false}
    ]
  end
end
