defmodule ExcellentMigrationsMissingIndex.QueryExtractor do
  @moduledoc """
  Extracts Ecto queries and their filtered columns from Elixir source ASTs.

  Recognizes:
  - `from(x in Schema, where: ...)` and `from(x in Schema.base_query(), where: ...)`
  - Pipe chains starting from a schema, `Schema.base_query()`, or `from/1,2` into
    `Ecto.Query.where/3` / `or_where/3`
  - `Repo.get_by/2,3` and `Repo.get_by!/2,3` with keyword list or map clauses
  """

  alias ExcellentMigrationsMissingIndex.SchemaRegistry

  @type query_info :: %{
          table: String.t(),
          columns: [String.t()],
          line: pos_integer(),
          kind: :from | :pipe | :get_by
        }

  @terminal_or_safe_pipe_funs MapSet.new([
                                :where,
                                :or_where,
                                :select,
                                :select_merge,
                                :order_by,
                                :group_by,
                                :having,
                                :limit,
                                :offset,
                                :preload,
                                :distinct,
                                :lock,
                                :join,
                                :inner_join,
                                :left_join,
                                :right_join,
                                :full_join,
                                :cross_join,
                                :windows,
                                :exclude,
                                :all,
                                :one,
                                :one!,
                                :exists?,
                                :aggregate,
                                :delete_all,
                                :update_all,
                                :stream,
                                :paginate
                              ])

  @doc """
  Extracts all analyzable Ecto queries from `source_code` using `schema_registry`.
  """
  @spec extract(String.t(), SchemaRegistry.t()) :: [query_info()]
  def extract(source_code, schema_registry) do
    case Code.string_to_quoted(source_code) do
      {:ok, ast} -> extract_from_ast(ast, schema_registry)
      {:error, _} -> []
    end
  end

  @doc """
  Extracts all analyzable Ecto queries from an Elixir `ast` using `schema_registry`.
  """
  @spec extract_from_ast(Macro.t(), SchemaRegistry.t()) :: [query_info()]
  def extract_from_ast(ast, schema_registry) do
    aliases = SchemaRegistry.extract_aliases(ast)
    current_module = extract_module_name(ast)
    ctx = %{registry: schema_registry, aliases: aliases, current_module: current_module}

    {_ast, queries} =
      Macro.prewalk(ast, [], fn node, acc ->
        case inspect_node(node, ctx) do
          {:found, query, :prune} -> {nil, [query | acc]}
          {:prune} -> {nil, acc}
          :skip -> {node, acc}
        end
      end)

    queries
    |> Enum.reverse()
    |> Enum.reject(&soft_delete_only?/1)
  end

  defp soft_delete_only?(%{columns: ["deleted_at"]}), do: true
  defp soft_delete_only?(_), do: false

  defp extract_module_name(ast) do
    {_ast, name} =
      Macro.prewalk(ast, nil, fn
        {:defmodule, _, [{:__aliases__, _, parts}, _]} = node, nil ->
          {node, SchemaRegistry.module_to_string(parts)}

        node, acc ->
          {node, acc}
      end)

    name
  end

  defp inspect_node({:def, _, [{:base_query, _, _}, _]}, _ctx), do: {:prune}
  defp inspect_node({:defp, _, [{:base_query, _, _}, _]}, _ctx), do: {:prune}

  defp inspect_node({:|>, _, _} = pipe_node, ctx) do
    pipe_node
    |> unroll_pipe()
    |> inspect_pipe(ctx)
  end

  defp inspect_node({:from, meta, args}, ctx) do
    case parse_from(args, meta, ctx) do
      {:ok, table, _binding, cols, line} when cols != [] ->
        {:found, %{table: table, columns: cols, line: line, kind: :from}, :prune}

      _ ->
        :skip
    end
  end

  defp inspect_node({{:., meta, [repo_ast, fun]}, _, [schema_ast, clauses | _]}, ctx)
       when fun in [:get_by, :get_by!] do
    if repo_call?(repo_ast) do
      inspect_get_by(schema_ast, clauses, meta, ctx)
    else
      :skip
    end
  end

  defp inspect_node(_node, _ctx), do: :skip

  defp inspect_get_by(schema_ast, clauses, meta, ctx) do
    table = SchemaRegistry.resolve_table(schema_ast, ctx.registry, ctx.aliases, ctx.current_module)
    cols = extract_clause_keys(clauses)

    if is_binary(table) and cols != [] do
      line = Keyword.get(meta, :line, 1)
      {:found, %{table: table, columns: cols, line: line, kind: :get_by}, :prune}
    else
      :skip
    end
  end

  defp inspect_pipe([head | rest], ctx) do
    case parse_pipe_head(head, ctx) do
      {:ok, table, initial_cols, line} ->
        inspect_pipe_steps(table, initial_cols, line, rest)

      :error ->
        :skip
    end
  end

  defp inspect_pipe(_, _ctx), do: :skip

  defp inspect_pipe_steps(table, initial_cols, line, rest) do
    if all_known_pipe_steps?(rest) do
      step_cols = Enum.flat_map(rest, &extract_where_step_columns/1)
      all_cols = Enum.uniq(initial_cols ++ step_cols)

      if all_cols != [] do
        {:found, %{table: table, columns: all_cols, line: line, kind: :pipe}, :prune}
      else
        {:prune}
      end
    else
      {:prune}
    end
  end

  defp parse_pipe_head({:from, meta, args}, ctx) do
    case parse_from(args, meta, ctx) do
      {:ok, table, _binding, cols, line} -> {:ok, table, cols, line}
      :error -> :error
    end
  end

  defp parse_pipe_head({:__aliases__, meta, _} = schema_ast, ctx) do
    resolve_pipe_head_table(schema_ast, meta, ctx)
  end

  defp parse_pipe_head({:__MODULE__, meta, _} = mod_ast, ctx) do
    resolve_pipe_head_table(mod_ast, meta, ctx)
  end

  defp parse_pipe_head({{:., meta, [mod_ast, :base_query]}, _, _}, ctx) do
    resolve_pipe_head_table(mod_ast, meta, ctx)
  end

  defp parse_pipe_head({:base_query, meta, _}, ctx) do
    resolve_pipe_head_table({:__MODULE__, meta, nil}, meta, ctx)
  end

  defp parse_pipe_head(_, _ctx), do: :error

  defp resolve_pipe_head_table(ast, meta, ctx) do
    case SchemaRegistry.resolve_table(ast, ctx.registry, ctx.aliases, ctx.current_module) do
      table when is_binary(table) -> {:ok, table, [], Keyword.get(meta, :line, 1)}
      _ -> :error
    end
  end

  defp all_known_pipe_steps?(steps) do
    Enum.all?(steps, fn
      {{:., _, [_, fun]}, _, _} -> MapSet.member?(@terminal_or_safe_pipe_funs, fun)
      {fun, _, _} when is_atom(fun) -> MapSet.member?(@terminal_or_safe_pipe_funs, fun)
      _ -> false
    end)
  end

  defp extract_where_step_columns({fun, _, args}) when fun in [:where, :or_where] do
    extract_pipe_where_args(args)
  end

  defp extract_where_step_columns({{:., _, [_, fun]}, _, args}) when fun in [:where, :or_where] do
    extract_pipe_where_args(args)
  end

  defp extract_where_step_columns(_), do: []

  defp extract_pipe_where_args([[{binding, _, _} | _], expr]) when is_atom(binding) do
    extract_columns_from_expr(expr, binding)
  end

  defp extract_pipe_where_args([clauses]) when is_list(clauses) do
    extract_clause_keys(clauses)
  end

  defp extract_pipe_where_args(_), do: []

  defp parse_from([{:in, _, [binding_ast, source_ast]}], meta, ctx) do
    parse_from([{:in, [], [binding_ast, source_ast]}, []], meta, ctx)
  end

  defp parse_from([{:in, _, [binding_ast, source_ast]}, kw], meta, ctx) when is_list(kw) do
    with {:ok, binding} <- extract_root_binding(binding_ast),
         table when is_binary(table) <- resolve_from_source(source_ast, ctx) do
      cols =
        kw
        |> Keyword.get_values(:where)
        |> Kernel.++(Keyword.get_values(kw, :or_where))
        |> Enum.flat_map(&extract_where_clause(&1, binding))
        |> Enum.uniq()

      line = Keyword.get(meta, :line, 1)
      {:ok, table, binding, cols, line}
    else
      _ -> :error
    end
  end

  defp parse_from(_, _meta, _ctx), do: :error

  defp extract_root_binding({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {:ok, name}
  defp extract_root_binding([{name, _, ctx} | _]) when is_atom(name) and is_atom(ctx), do: {:ok, name}
  defp extract_root_binding(_), do: :error

  defp resolve_from_source({{:., _, [mod_ast, :base_query]}, _, _}, ctx) do
    SchemaRegistry.resolve_table(mod_ast, ctx.registry, ctx.aliases, ctx.current_module)
  end

  defp resolve_from_source({:base_query, _, _}, ctx) do
    SchemaRegistry.resolve_table({:__MODULE__, [], nil}, ctx.registry, ctx.aliases, ctx.current_module)
  end

  defp resolve_from_source(source_ast, ctx) do
    SchemaRegistry.resolve_table(source_ast, ctx.registry, ctx.aliases, ctx.current_module)
  end

  defp extract_where_clause(clauses, _binding) when is_list(clauses) do
    extract_clause_keys(clauses)
  end

  defp extract_where_clause(expr, binding) do
    extract_columns_from_expr(expr, binding)
  end

  defp extract_columns_from_expr(expr, binding) do
    {_ast, cols} =
      Macro.prewalk(expr, [], fn
        {{:., _, [{^binding, _, _}, field]}, _, []} = node, acc when is_atom(field) ->
          {node, [Atom.to_string(field) | acc]}

        {:field, _, [{^binding, _, _}, field]} = node, acc when is_atom(field) ->
          {node, [Atom.to_string(field) | acc]}

        node, acc ->
          {node, acc}
      end)

    cols |> Enum.reverse() |> Enum.uniq()
  end

  defp extract_clause_keys(clauses) when is_list(clauses) do
    clauses
    |> Enum.flat_map(fn
      {key, _val} when is_atom(key) -> [Atom.to_string(key)]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp extract_clause_keys({:%{}, _, pairs}) when is_list(pairs) do
    pairs
    |> Enum.flat_map(fn
      {key, _val} when is_atom(key) -> [Atom.to_string(key)]
      {key, _val} when is_binary(key) -> [key]
      _ -> []
    end)
    |> Enum.uniq()
  end

  defp extract_clause_keys(_), do: []

  defp repo_call?({:__aliases__, _, parts}), do: List.last(parts) == :Repo
  defp repo_call?(_), do: false

  defp unroll_pipe(node), do: unroll_pipe(node, [])
  defp unroll_pipe({:|>, _, [left, right]}, acc), do: unroll_pipe(left, [right | acc])
  defp unroll_pipe(node, acc), do: [node | acc]
end
