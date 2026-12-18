defmodule Mix.Tasks.ExcellentMigrations.CheckQueryIndexes do
  @moduledoc """
  Runs static analysis on Ecto queries in `lib/` against the active index
  catalog reconstructed from `priv/repo/migrations/`.

  ## Usage

      mix excellent_migrations.check_query_indexes
      mix excellent_migrations.check_query_indexes --paths lib/my_app/accounts.ex,lib/my_app/orders.ex
      mix excellent_migrations.check_query_indexes --migrations priv/repo/migrations/*.exs

  ## Options

    * `--paths` - Comma-separated list of Elixir files to check (defaults to `lib/**/*.ex`).
    * `--migrations` - Glob pattern for migration files (defaults to `priv/repo/migrations/*.exs`).
  """

  use Mix.Task

  @shortdoc "Detects Ecto queries without covering database indexes in migrations"

  @impl Mix.Task
  def run(args) do
    {parsed, _rest, _invalid} =
      OptionParser.parse(args, strict: [paths: :string, migrations: :string])

    opts = build_opts(parsed)

    case ExcellentMigrationsMissingIndex.check_project(opts) do
      [] ->
        Mix.shell().info("No unindexed Ecto queries detected.")

      findings ->
        Enum.each(findings, fn finding ->
          Mix.shell().error("#{finding.file}:#{finding.line} #{finding.message}")
        end)

        Mix.shell().error("\nFound #{length(findings)} Ecto query/queries without covering index.")
        exit({:shutdown, 1})
    end
  end

  defp build_opts(parsed) do
    []
    |> maybe_put_paths(Keyword.get(parsed, :paths))
    |> maybe_put_migrations(Keyword.get(parsed, :migrations))
  end

  defp maybe_put_paths(opts, nil), do: opts

  defp maybe_put_paths(opts, paths) do
    Keyword.put(opts, :paths, String.split(paths, ",", trim: true))
  end

  defp maybe_put_migrations(opts, nil), do: opts

  defp maybe_put_migrations(opts, migrations_glob) do
    Keyword.put(opts, :migrations_glob, migrations_glob)
  end
end
