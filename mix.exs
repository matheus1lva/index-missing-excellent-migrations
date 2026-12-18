defmodule ExcellentMigrationsMissingIndex.MixProject do
  use Mix.Project

  @version "0.1.2"
  @source_url "https://github.com/matheus1lva/index-missing-excellent-migrations"

  def project do
    [
      app: :excellent_migrations_missing_index,
      version: @version,
      elixir: "~> 1.14",
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description:
        "ExcellentMigrations companion check: flags Ecto queries that filter on columns with no index in your migrations.",
      package: package(),
      docs: docs(),
      source_url: @source_url
    ]
  end

  def application do
    [extra_applications: [:logger]]
  end

  defp deps do
    [
      {:credo, "~> 1.7", optional: true},
      {:ex_doc, "~> 0.34", only: :dev, runtime: false}
    ]
  end

  defp package do
    [
      licenses: ["MIT"],
      links: %{"GitHub" => @source_url, "ExcellentMigrations" => "https://hex.pm/packages/excellent_migrations"},
      files: ~w(lib mix.exs README.md CHANGELOG.md LICENSE .formatter.exs)
    ]
  end

  defp docs do
    [
      main: "readme",
      source_ref: "v#{@version}",
      extras: ["README.md", "CHANGELOG.md"]
    ]
  end
end
