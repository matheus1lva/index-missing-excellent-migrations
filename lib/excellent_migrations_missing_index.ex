defmodule ExcellentMigrationsMissingIndex do
  @moduledoc """
  Detects Ecto queries whose `where` / `get_by` filter columns have no covering
  index in the repository's migrations.

  Extends [ExcellentMigrations](https://hex.pm/packages/excellent_migrations) conventions:
  - Respects `config :excellent_migrations, skip_checks: [:missing_index_for_query]`
  - Supports `# excellent_migrations:safety-assured-for-this-file missing_index_for_query`
  - Supports `# excellent_migrations:safety-assured-for-next-line missing_index_for_query`
  """

  alias ExcellentMigrationsMissingIndex.{
    IndexCatalog,
    QueryExtractor,
    SchemaRegistry
  }

  @danger_type :missing_index_for_query

  @type finding :: %{
          type: :missing_index_for_query,
          file: String.t() | nil,
          line: pos_integer(),
          table: String.t(),
          columns: [String.t()],
          message: String.t()
        }

  @doc """
  Checks a single Elixir source string for Ecto queries missing index coverage.
  """
  @spec detect(String.t(), IndexCatalog.t(), SchemaRegistry.t(), keyword()) :: [finding()]
  def detect(source_code, catalog, schema_registry, opts \\ []) do
    file = Keyword.get(opts, :file)
    skipped_checks = Keyword.get(opts, :skip_checks, Application.get_env(:excellent_migrations, :skip_checks, []))

    if @danger_type in skipped_checks do
      []
    else
      safety_assured = parse_safety_comments(source_code)

      source_code
      |> QueryExtractor.extract(schema_registry)
      |> Enum.reject(&(covered_or_unknown?(&1, catalog) or suppressed?(&1.line, safety_assured)))
      |> Enum.map(&build_finding(&1, file))
    end
  end

  @doc """
  Scans all files matching `source_glob` (default `"lib/**/*.ex"`) against
  the migration index catalog built from `migrations_glob`.
  """
  @spec check_project(keyword()) :: [finding()]
  def check_project(opts \\ []) do
    migrations_glob = Keyword.get(opts, :migrations_glob, "priv/repo/migrations/*.exs")
    source_glob = Keyword.get(opts, :source_glob, "lib/**/*.ex")
    paths = Keyword.get(opts, :paths, Path.wildcard(source_glob))
    excluded_files = opts |> Keyword.get(:excluded_files, []) |> MapSet.new()

    catalog = Keyword.get_lazy(opts, :catalog, fn -> IndexCatalog.build(migrations_glob) end)
    registry = Keyword.get_lazy(opts, :schema_registry, fn -> SchemaRegistry.build(source_glob) end)

    paths
    |> Enum.sort()
    |> Enum.reject(&MapSet.member?(excluded_files, &1))
    |> Enum.flat_map(&check_file(&1, catalog, registry, opts))
  end

  @doc """
  Checks a single file on disk.
  """
  @spec check_file(String.t(), IndexCatalog.t(), SchemaRegistry.t(), keyword()) :: [finding()]
  def check_file(path, catalog, schema_registry, opts \\ []) do
    case File.read(path) do
      {:ok, source} -> detect(source, catalog, schema_registry, Keyword.put(opts, :file, path))
      {:error, _} -> []
    end
  end

  @doc """
  Formats a human-readable warning message for a finding.
  """
  @spec format_message(String.t(), [String.t()]) :: String.t()
  def format_message(table, columns) do
    cols = Enum.map_join(columns, ", ", &":#{&1}")

    "Ecto query on table `#{table}` filters by [#{cols}], none of which is the leading column of an index in the migrations. " <>
      "Add an index or suppress with `# excellent_migrations:safety-assured-for-next-line #{@danger_type}`."
  end

  defp covered_or_unknown?(%{table: table, columns: columns}, catalog) do
    not IndexCatalog.known_table?(catalog, table) or IndexCatalog.covered?(catalog, table, columns)
  end

  defp build_finding(%{table: table, columns: columns, line: line}, file) do
    %{
      type: @danger_type,
      file: file,
      line: line,
      table: table,
      columns: columns,
      message: format_message(table, columns)
    }
  end

  defp parse_safety_comments(source_code) do
    source_code
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {content, _line} ->
      Regex.match?(~r/^\s*#\s*excellent_migrations\s*:/, content)
    end)
    |> Enum.flat_map(fn {content, line} ->
      cleaned = String.replace(content, ~r/^\s*#\s*excellent_migrations\s*:\s*/, "")
      extract_safety_directive(cleaned, line)
    end)
    |> advance_consecutive_comments()
  end

  defp extract_safety_directive("safety-assured-for-this-file" <> types, _line) do
    parse_types(types, :all)
  end

  defp extract_safety_directive("safety-assured-for-next-line" <> types, line) do
    parse_types(types, line)
  end

  defp extract_safety_directive(_, _line), do: []

  defp parse_types(types, target) do
    types
    |> String.trim()
    |> String.split(~r/[\s,]+/, trim: true)
    |> Enum.map(fn raw ->
      normalized = raw |> String.trim() |> String.replace("-", "_")
      {normalized, target}
    end)
  end

  defp advance_consecutive_comments(entries) do
    {file_level, line_level} = Enum.split_with(entries, fn {_type, target} -> target == :all end)

    advanced =
      line_level
      |> Enum.sort_by(&elem(&1, 1))
      |> Enum.reduce([], fn
        {_type, line} = current, [{_, prev_line} | _] = acc when line - 1 == prev_line ->
          [current | Enum.map(acc, &increment_matching_line(&1, prev_line))]

        current, acc ->
          [current | acc]
      end)

    file_level ++ advanced
  end

  defp increment_matching_line({type, line}, line), do: {type, line + 1}
  defp increment_matching_line(entry, _line), do: entry

  defp suppressed?(query_line, safety_assured) do
    danger_str = Atom.to_string(@danger_type)

    Enum.any?(safety_assured, fn
      {^danger_str, :all} -> true
      {^danger_str, comment_line} when is_integer(comment_line) -> comment_line + 1 == query_line
      _ -> false
    end)
  end
end
