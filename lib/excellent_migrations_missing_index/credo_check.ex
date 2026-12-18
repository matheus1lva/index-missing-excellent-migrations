if Code.ensure_loaded?(Credo.Check) do
  defmodule ExcellentMigrationsMissingIndex.CredoCheck do
    @moduledoc """
    Credo check extending [ExcellentMigrations](https://hex.pm/packages/excellent_migrations) to detect Ecto queries whose
    filter columns are not covered by any index in `priv/repo/migrations`.

    Supports the same suppression directives as ExcellentMigrations:

        # excellent_migrations:safety-assured-for-next-line missing_index_for_query
        # excellent_migrations:safety-assured-for-this-file missing_index_for_query
    """

    use Credo.Check,
      id: "EMMI001",
      base_priority: :high,
      category: :warning,
      exit_status: 0,
      param_defaults: [
        migrations_glob: "priv/repo/migrations/*.exs",
        source_glob: "lib/**/*.ex",
        catalog: nil,
        schema_registry: nil
      ],
      explanations: [
        check: """
        Checks that Ecto queries (`from/2`, `where/3`, `Repo.get_by/2`) filter by at least one
        column that is the leading column of an index defined in `priv/repo/migrations`.
        """
      ]

    alias ExcellentMigrationsMissingIndex.{IndexCatalog, SchemaRegistry}

    @doc false
    @impl Credo.Check
    def run(%SourceFile{} = source_file, params \\ []) do
      if relevant_file?(source_file.filename) do
        check_source_file(source_file, params)
      else
        []
      end
    end

    defp relevant_file?(filename) do
      String.ends_with?(filename, ".ex") and
        not String.starts_with?(filename, ["deps/", "_build/", "test/", "priv/", "config/"]) and
        not String.contains?(filename, ["/deps/", "/_build/", "/test/", "/priv/", "/config/"])
    end

    defp check_source_file(source_file, params) do
      issue_meta = IssueMeta.for(source_file, params)
      {catalog, registry} = resolve_context(params)
      source_code = SourceFile.source(source_file)

      source_code
      |> ExcellentMigrationsMissingIndex.detect(catalog, registry, file: source_file.filename)
      |> Enum.map(fn finding ->
        format_issue(
          issue_meta,
          message: finding.message,
          line_no: finding.line
        )
      end)
    end

    defp resolve_context(params) do
      catalog = Params.get(params, :catalog, __MODULE__)
      registry = Params.get(params, :schema_registry, __MODULE__)

      if catalog != nil and registry != nil do
        {catalog, registry}
      else
        migrations_glob = Params.get(params, :migrations_glob, __MODULE__)
        source_glob = Params.get(params, :source_glob, __MODULE__)
        cached_context(migrations_glob, source_glob)
      end
    end

    defp cached_context(migrations_glob, source_glob) do
      key = {__MODULE__, migrations_glob, source_glob}

      case :persistent_term.get(key, :miss) do
        :miss ->
          context = {IndexCatalog.build(migrations_glob), SchemaRegistry.build(source_glob)}
          :persistent_term.put(key, context)
          context

        context ->
          context
      end
    end
  end
end
