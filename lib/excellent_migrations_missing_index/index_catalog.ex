defmodule ExcellentMigrationsMissingIndex.IndexCatalog do
  @moduledoc """
  Reconstructs the active set of database indexes per table by replaying
  Ecto migration files in chronological order.

  Only `up/0` (or `change/0` when `up/0` is absent) is replayed so rollback
  operations in `down/0` do not erase indexes created during migration.
  """

  @type index_entry :: %{
          columns: [String.t()],
          where_columns: [String.t()],
          name: String.t() | nil,
          unique: boolean(),
          partial: boolean(),
          source: :primary_key | :index | :unique_index | :raw_sql
        }

  @type t :: %{String.t() => [index_entry()]}

  @create_ops [:create, :create_if_not_exists]
  @drop_ops [:drop, :drop_if_exists]
  @index_types [:index, :unique_index]

  @create_index_regex ~r/CREATE\s+(UNIQUE\s+)?INDEX\s+(?:CONCURRENTLY\s+)?(?:IF\s+NOT\s+EXISTS\s+)?(?:"?([a-zA-Z0-9_]+)"?\s+)?ON\s+(?:[a-zA-Z0-9_]+\.)?"?([a-zA-Z0-9_]+)"?\s+(?:USING\s+[a-zA-Z0-9_]+\s+)?\(([^;]+?)\)(?:\s+INCLUDE\s*\([^)]*\))?(?:\s+WITH\s*\([^)]*\))?(?:\s+TABLESPACE\s+\S+)?(?:\s+WHERE\s+([^;]+?))?(?:\s*;|\s*$)/is
  @drop_index_regex ~r/DROP\s+INDEX\s+(?:CONCURRENTLY\s+)?(?:IF\s+EXISTS\s+)?(?:[a-zA-Z0-9_]+\.)?"?([a-zA-Z0-9_]+)"?/i
  @where_column_regex ~r/\b"?([a-zA-Z_][a-zA-Z0-9_]*)"?\s+(?:IS\s+(?:NOT\s+)?NULL|=|!=|<>|IN\s*\()/i
  @sql_keywords MapSet.new(["and", "or", "not", "null", "true", "false", "is", "in", "deleted_at"])

  @doc """
  Builds an index catalog from all migration files matching `migrations_glob`.
  """
  @spec build(String.t()) :: t()
  def build(migrations_glob \\ "priv/repo/migrations/*.exs") do
    migrations_glob
    |> Path.wildcard()
    |> Enum.sort_by(&Path.basename/1)
    |> Enum.reduce(%{}, &apply_migration_file/2)
  end

  @doc """
  Applies a single migration source string to an existing catalog.
  """
  @spec apply_source(t(), String.t()) :: t()
  def apply_source(catalog, source_code) do
    case Code.string_to_quoted(source_code) do
      {:ok, ast} -> apply_ast(catalog, ast)
      {:error, _} -> catalog
    end
  end

  @doc """
  Returns true if `table` is known to the catalog.
  """
  @spec known_table?(t(), String.t()) :: boolean()
  def known_table?(catalog, table) when is_binary(table) do
    Map.has_key?(catalog, table)
  end

  @doc """
  Returns the list of active indexes for `table`.
  """
  @spec indexes_for(t(), String.t()) :: [index_entry()]
  def indexes_for(catalog, table) when is_binary(table) do
    Map.get(catalog, table, [])
  end

  @doc """
  Returns true if at least one column in `filter_columns` is the leading column
  of an active index on `table`, or if a partial index's non-soft-delete `WHERE`
  predicate columns are all present in `filter_columns`.
  """
  @spec covered?(t(), String.t(), [String.t()]) :: boolean()
  def covered?(catalog, table, filter_columns) when is_binary(table) and is_list(filter_columns) do
    entries = indexes_for(catalog, table)
    filter_set = MapSet.new(filter_columns)

    leading_covered?(entries, filter_set) or partial_predicate_covered?(entries, filter_set)
  end

  defp leading_covered?(entries, filter_set) do
    Enum.any?(entries, fn entry ->
      case leading_column(entry) do
        nil -> false
        col -> MapSet.member?(filter_set, col)
      end
    end)
  end

  defp partial_predicate_covered?(entries, filter_set) do
    Enum.any?(entries, fn
      %{where_columns: [_ | _] = where_cols} ->
        Enum.all?(where_cols, &MapSet.member?(filter_set, &1))

      _ ->
        false
    end)
  end

  defp leading_column(%{columns: [first | _]}), do: first
  defp leading_column(_), do: nil

  defp apply_migration_file(path, catalog) do
    case File.read(path) do
      {:ok, source} -> apply_source(catalog, source)
      {:error, _} -> catalog
    end
  end

  defp apply_ast(catalog, ast) do
    target_asts = select_migration_bodies(ast)
    Enum.reduce(target_asts, catalog, &walk_body/2)
  end

  defp select_migration_bodies(ast) do
    up_bodies = extract_def_bodies(ast, :up)
    change_bodies = extract_def_bodies(ast, :change)

    cond do
      up_bodies != [] -> up_bodies
      change_bodies != [] -> change_bodies
      true -> [ast]
    end
  end

  defp extract_def_bodies(ast, fn_name) do
    {_ast, bodies} =
      Macro.prewalk(ast, [], fn
        {:def, _, [{^fn_name, _, args}, [do: body]]} = node, acc when args in [nil, []] ->
          {node, [body | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(bodies)
  end

  defp walk_body(body_ast, catalog) do
    {_ast, updated_catalog} =
      Macro.prewalk(body_ast, catalog, fn node, acc ->
        {node, handle_node(node, acc)}
      end)

    updated_catalog
  end

  defp handle_node({op, _, [{:table, _, [table_name | table_opts]}, [do: block]]}, catalog)
       when op in @create_ops do
    table = normalize_name(table_name)
    pk_columns = extract_primary_key_columns(table_opts, block)
    catalog = Map.put_new(catalog, table, [])

    Enum.reduce(pk_columns, catalog, fn col, acc ->
      add_index(acc, table, %{
        columns: [col],
        where_columns: [],
        name: "#{table}_pkey",
        unique: true,
        partial: false,
        source: :primary_key
      })
    end)
  end

  defp handle_node({op, _, [{:table, _, [table_name | _]}]}, catalog) when op in @drop_ops do
    Map.delete(catalog, normalize_name(table_name))
  end

  defp handle_node({:rename, _, [{:table, _, [old_name | _]}, [to: {:table, _, [new_name | _]}]]}, catalog) do
    old_table = normalize_name(old_name)
    new_table = normalize_name(new_name)

    case Map.pop(catalog, old_table) do
      {nil, catalog} -> catalog
      {indexes, catalog} -> Map.put(catalog, new_table, indexes)
    end
  end

  defp handle_node({:rename, _, [{idx_type, _, args}, [to: new_name]]}, catalog)
       when idx_type in @index_types do
    case parse_index_args(args) do
      {:ok, table, columns, opts} ->
        old_name = extract_opt_name(opts)
        renamed = normalize_name(new_name)

        Map.update(catalog, table, [], fn entries ->
          Enum.map(entries, &rename_matching_entry(&1, old_name, columns, renamed))
        end)

      :error ->
        catalog
    end
  end

  defp handle_node({op, _, [{idx_type, _, args}]}, catalog)
       when op in @create_ops and idx_type in @index_types do
    case parse_index_args(args) do
      {:ok, table, columns, opts} ->
        where_clause = Keyword.get(opts, :where)

        entry = %{
          columns: columns,
          where_columns: extract_where_columns(where_clause),
          name: extract_opt_name(opts),
          unique: idx_type == :unique_index or Keyword.get(opts, :unique, false) == true,
          partial: Keyword.has_key?(opts, :where),
          source: idx_type
        }

        add_index(catalog, table, entry)

      :error ->
        catalog
    end
  end

  defp handle_node({op, _, [{idx_type, _, args}]}, catalog)
       when op in @drop_ops and idx_type in @index_types do
    case parse_index_args(args) do
      {:ok, table, columns, opts} ->
        drop_index(catalog, table, columns, extract_opt_name(opts))

      :error ->
        catalog
    end
  end

  defp handle_node({:execute, _, [sql | _]}, catalog) when is_binary(sql) do
    apply_raw_sql(catalog, sql)
  end

  defp handle_node(_node, catalog), do: catalog

  defp extract_primary_key_columns(table_opts, block) do
    opts = List.first(table_opts) || []
    explicit_pks = extract_explicit_pk_adds(block)

    cond do
      explicit_pks != [] -> explicit_pks
      is_list(opts) and Keyword.get(opts, :primary_key) == false -> []
      true -> ["id"]
    end
  end

  defp extract_explicit_pk_adds(block) do
    {_ast, pks} =
      Macro.prewalk(block, [], fn
        {:add, _, [col_name, _type, opts]} = node, acc when is_list(opts) ->
          if Keyword.get(opts, :primary_key) == true do
            {node, [normalize_name(col_name) | acc]}
          else
            {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(pks)
  end

  defp parse_index_args([table_name, columns]) do
    parse_index_args([table_name, columns, []])
  end

  defp parse_index_args([table_name, columns, opts]) do
    table = normalize_name(table_name)
    parsed_cols = normalize_columns(columns)
    safe_opts = if is_list(opts), do: opts, else: []

    if is_binary(table) and parsed_cols != [] do
      {:ok, table, parsed_cols, safe_opts}
    else
      :error
    end
  end

  defp parse_index_args(_), do: :error

  defp extract_opt_name(opts) do
    case Keyword.get(opts, :name) do
      nil -> nil
      name -> normalize_name(name)
    end
  end

  defp normalize_columns(columns) when is_list(columns) do
    columns
    |> Enum.map(&normalize_column_expr/1)
    |> Enum.reject(&is_nil/1)
  end

  defp normalize_columns(column) when is_atom(column) or is_binary(column) do
    case normalize_column_expr(column) do
      nil -> []
      col -> [col]
    end
  end

  defp normalize_columns(_), do: []

  defp normalize_column_expr(col) when is_atom(col), do: Atom.to_string(col)

  defp normalize_column_expr(col) when is_binary(col) do
    cleaned =
      col
      |> String.trim()
      |> String.replace(~r/\s+(?:ASC|DESC|NULLS\s+FIRST|NULLS\s+LAST)\b/i, "")
      |> String.replace(~r/\s+COLLATE\s+\S+/i, "")
      |> String.trim()

    extract_identifier_from_sql_expr(cleaned)
  end

  defp normalize_column_expr(_), do: nil

  defp extract_identifier_from_sql_expr(expr) do
    cond do
      Regex.match?(~r/^"?([a-zA-Z_][a-zA-Z0-9_]*)"?$/, expr) ->
        String.trim(expr, "\"")

      match = Regex.run(~r/\(\s*"?([a-zA-Z_][a-zA-Z0-9_]*)"?\s*\)/, expr) ->
        Enum.at(match, 1)

      match = Regex.run(~r/\(\s*"?([a-zA-Z_][a-zA-Z0-9_]*)"?\s*->/, expr) ->
        Enum.at(match, 1)

      true ->
        nil
    end
  end

  defp apply_raw_sql(catalog, sql) do
    catalog =
      @create_index_regex
      |> Regex.scan(sql)
      |> Enum.reduce(catalog, &apply_raw_sql_create(&1, &2, sql))

    @drop_index_regex
    |> Regex.scan(sql)
    |> Enum.reduce(catalog, fn match, acc ->
      drop_index_by_name(acc, Enum.at(match, 1))
    end)
  end

  defp apply_raw_sql_create(match, catalog, sql) do
    unique? = match |> Enum.at(1, "") |> String.trim() != ""
    name = Enum.at(match, 2)
    table = Enum.at(match, 3)
    cols = match |> Enum.at(4, "") |> split_sql_columns()
    where_clause = Enum.at(match, 5)

    if cols != [] do
      entry = %{
        columns: cols,
        where_columns: extract_where_columns(where_clause),
        name: if(name == "", do: nil, else: name),
        unique: unique?,
        partial: (is_binary(where_clause) and String.trim(where_clause) != "") or Regex.match?(~r/\bWHERE\b/i, sql),
        source: :raw_sql
      }

      add_index(catalog, table, entry)
    else
      catalog
    end
  end

  defp extract_where_columns(where_clause) when is_binary(where_clause) do
    @where_column_regex
    |> Regex.scan(where_clause)
    |> Enum.map(&Enum.at(&1, 1))
    |> Enum.reject(&MapSet.member?(@sql_keywords, String.downcase(&1)))
    |> Enum.uniq()
  end

  defp extract_where_columns(_), do: []

  defp split_sql_columns(raw_cols) do
    raw_cols
    |> split_top_level_commas()
    |> Enum.map(&normalize_column_expr/1)
    |> Enum.reject(&is_nil/1)
  end

  defp split_top_level_commas(str) do
    str
    |> String.graphemes()
    |> Enum.reduce({0, "", []}, fn
      "(", {depth, current, acc} -> {depth + 1, current <> "(", acc}
      ")", {depth, current, acc} -> {max(depth - 1, 0), current <> ")", acc}
      ",", {0, current, acc} -> {0, "", [current | acc]}
      char, {depth, current, acc} -> {depth, current <> char, acc}
    end)
    |> then(fn {_depth, current, acc} -> Enum.reverse([current | acc]) end)
  end

  defp add_index(catalog, table, entry) do
    Map.update(catalog, table, [entry], fn existing ->
      if Enum.any?(existing, &same_index?(&1, entry)) do
        existing
      else
        [entry | existing]
      end
    end)
  end

  defp rename_matching_entry(entry, old_name, columns, renamed) do
    if (old_name != nil and entry.name == old_name) or entry.columns == columns do
      %{entry | name: renamed}
    else
      entry
    end
  end

  defp same_index?(a, b) do
    (a.name != nil and a.name == b.name) or
      (a.columns == b.columns and a.unique == b.unique and a.partial == b.partial)
  end

  defp drop_index(catalog, table, columns, name) do
    Map.update(catalog, table, [], fn entries ->
      Enum.reject(entries, fn entry ->
        (name != nil and entry.name == name) or
          (columns != [] and entry.columns == columns)
      end)
    end)
  end

  defp drop_index_by_name(catalog, name) do
    Map.new(catalog, fn {table, entries} ->
      {table, Enum.reject(entries, &(&1.name == name))}
    end)
  end

  defp normalize_name(name) when is_atom(name), do: Atom.to_string(name)
  defp normalize_name(name) when is_binary(name), do: name
  defp normalize_name(_), do: nil
end
