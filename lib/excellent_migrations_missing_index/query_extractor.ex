defmodule ExcellentMigrationsMissingIndex.QueryExtractor do
  @moduledoc """
  Extracts Ecto queries and their filtered columns from Elixir source ASTs.

  Recognizes:
  - `from(x in Schema, where: ...)` and `from(x in Schema.base_query(), where: ...)`
  - Composed queries via local variable bindings (`base = from(...); from(x in base, where: ...)`
    or `base |> where(...)`)
  - Pipe chains starting from a schema, `Schema.base_query()`, or `from/1,2` into
    `Ecto.Query.where/3` / `or_where/3`
  - `Repo.get_by/2,3` and `Repo.get_by!/2,3` with keyword list or map clauses

  Skips queries that do not perform standalone table scans:
  - `Repo.preload/2,3` and `Ecto.Query.preload` queries (and private helpers only called from them)
  - `on_conflict:` upsert queries and `EXCLUDED.` fragments (and private helpers only called from them)
  - Constant-false queries (`where: false`)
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

  @excluded_fragment_regex ~r/\bEXCLUDED\./i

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
    skipped_defps = find_safe_helper_defps(ast)

    ctx = %{
      registry: schema_registry,
      aliases: aliases,
      current_module: current_module,
      skipped_defps: skipped_defps
    }

    ast
    |> walk_ast(ctx, new_scope_state())
    |> finalize_scope_queries()
    |> Enum.reject(&soft_delete_only?/1)
  end

  defp new_scope_state do
    %{queries: [], bindings: %{}, refined_ids: MapSet.new(), next_id: 1}
  end

  defp finalize_scope_queries(%{queries: queries, refined_ids: refined_ids}) do
    queries
    |> Enum.reverse()
    |> Enum.reject(fn {id, _query} -> MapSet.member?(refined_ids, id) end)
    |> Enum.map(fn {_id, query} -> query end)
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

  # Pre-pass: find private helper functions (`defp`) that are only ever called
  # inside `preload` or `on_conflict:` contexts in the same module.
  defp find_safe_helper_defps(ast) do
    defps = collect_defp_signatures(ast)

    if MapSet.size(defps) == 0 do
      MapSet.new()
    else
      {safe_calls, other_calls} = collect_local_calls(ast, false, {MapSet.new(), MapSet.new()})
      MapSet.intersection(defps, MapSet.difference(safe_calls, other_calls))
    end
  end

  defp collect_defp_signatures(ast) do
    {_ast, sigs} =
      Macro.prewalk(ast, MapSet.new(), fn
        {:defp, _, [head, _body]} = node, acc ->
          updated = Enum.reduce(extract_fun_signatures(head), acc, &MapSet.put(&2, &1))
          {node, updated}

        node, acc ->
          {node, acc}
      end)

    sigs
  end

  defp extract_fun_signatures({:when, _, [head | _]}), do: extract_fun_signatures(head)

  defp extract_fun_signatures({name, _, args}) when is_atom(name) and is_list(args) do
    defaults = Enum.count(args, &match?({:\\, _, _}, &1))
    max_arity = length(args)
    min_arity = max_arity - defaults
    for arity <- min_arity..max_arity, do: {name, arity}
  end

  defp extract_fun_signatures({name, _, nil}) when is_atom(name), do: [{name, 0}]
  defp extract_fun_signatures(_), do: []

  defp collect_local_calls({def_type, _, [_head, body]}, safe?, acc) when def_type in [:def, :defp] do
    collect_local_calls(body, safe?, acc)
  end

  defp collect_local_calls({:on_conflict, value}, _safe?, acc) do
    collect_local_calls(value, true, acc)
  end

  defp collect_local_calls({:preload, value}, _safe?, acc) do
    collect_local_calls(value, true, acc)
  end

  defp collect_local_calls({{:., _, [_, :preload]}, _, [preloads]}, _safe?, acc) do
    collect_local_calls(preloads, true, acc)
  end

  defp collect_local_calls({{:., _, [_, :preload]}, _, [first, preloads | rest]}, safe?, acc) do
    acc = collect_local_calls(first, safe?, acc)
    acc = collect_local_calls(preloads, true, acc)
    collect_local_calls(rest, safe?, acc)
  end

  defp collect_local_calls({:preload, _, [preloads]}, _safe?, acc) do
    collect_local_calls(preloads, true, acc)
  end

  defp collect_local_calls({:preload, _, [first, preloads | rest]}, safe?, acc) do
    acc = collect_local_calls(first, safe?, acc)
    acc = collect_local_calls(preloads, true, acc)
    collect_local_calls(rest, safe?, acc)
  end

  defp collect_local_calls({fun, _, args}, safe?, {safe_calls, other_calls})
       when is_atom(fun) and is_list(args) do
    acc =
      if safe? do
        {MapSet.put(safe_calls, {fun, length(args)}), other_calls}
      else
        {safe_calls, MapSet.put(other_calls, {fun, length(args)})}
      end

    collect_local_calls(args, safe?, acc)
  end

  defp collect_local_calls({left, right}, safe?, acc) do
    acc = collect_local_calls(left, safe?, acc)
    collect_local_calls(right, safe?, acc)
  end

  defp collect_local_calls({_form, _meta, args}, safe?, acc) when is_list(args) do
    collect_local_calls(args, safe?, acc)
  end

  defp collect_local_calls(list, safe?, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_local_calls(&1, safe?, &2))
  end

  defp collect_local_calls(_other, _safe?, acc), do: acc

  # Main AST walk with per-function local query binding tracking.
  defp walk_ast({:def, _, [{:base_query, _, _}, _]}, _ctx, state), do: state
  defp walk_ast({:defp, _, [{:base_query, _, _}, _]}, _ctx, state), do: state

  defp walk_ast({:defp, _, [head, body]}, ctx, state) do
    sigs = extract_fun_signatures(head)

    if Enum.any?(sigs, &MapSet.member?(ctx.skipped_defps, &1)) do
      state
    else
      walk_function_body(body, ctx, state)
    end
  end

  defp walk_ast({:def, _, [_head, body]}, ctx, state) do
    walk_function_body(body, ctx, state)
  end

  defp walk_ast({:on_conflict, _value}, _ctx, state), do: state
  defp walk_ast({:preload, _value}, _ctx, state), do: state

  defp walk_ast({{:., _, [_, :preload]}, _, [_preloads]}, _ctx, state), do: state

  defp walk_ast({{:., _, [_, :preload]}, _, [first, _preloads | _rest]}, ctx, state) do
    walk_ast(first, ctx, state)
  end

  defp walk_ast({:preload, _, [_preloads]}, _ctx, state), do: state

  defp walk_ast({:preload, _, [first, _preloads | _rest]}, ctx, state) do
    walk_ast(first, ctx, state)
  end

  defp walk_ast({:=, _, [{var, _, var_ctx}, rhs]}, ctx, state)
       when is_atom(var) and is_atom(var_ctx) do
    case inspect_query_node(rhs, ctx, state.bindings) do
      {:found, query, refined_id} ->
        {id, state} = record_query(state, query, refined_id)
        put_in(state.bindings[var], {id, query})

      {:base_only, base_query, refined_id} ->
        state = mark_refined(state, refined_id)
        put_in(state.bindings[var], {nil, base_query})

      {:prune, refined_id} ->
        mark_refined(state, refined_id)

      :skip ->
        walk_ast(rhs, ctx, state)
    end
  end

  defp walk_ast({:|>, _, _} = pipe_node, ctx, state) do
    case inspect_query_node(pipe_node, ctx, state.bindings) do
      {:found, query, refined_id} ->
        {_id, state} = record_query(state, query, refined_id)
        state

      {:base_only, _base_query, refined_id} ->
        mark_refined(state, refined_id)

      {:prune, refined_id} ->
        mark_refined(state, refined_id)

      :skip ->
        walk_children(pipe_node, ctx, state)
    end
  end

  defp walk_ast({:from, _, _} = from_node, ctx, state) do
    case inspect_query_node(from_node, ctx, state.bindings) do
      {:found, query, refined_id} ->
        {_id, state} = record_query(state, query, refined_id)
        state

      {:base_only, _base_query, refined_id} ->
        mark_refined(state, refined_id)

      {:prune, refined_id} ->
        mark_refined(state, refined_id)

      :skip ->
        walk_children(from_node, ctx, state)
    end
  end

  defp walk_ast({{:., meta, [repo_ast, fun]}, _, [schema_ast, clauses | _]} = node, ctx, state)
       when fun in [:get_by, :get_by!] do
    if repo_call?(repo_ast) do
      case inspect_get_by(schema_ast, clauses, meta, ctx) do
        {:found, query} ->
          {_id, state} = record_query(state, query, nil)
          state

        :skip ->
          walk_children(node, ctx, state)
      end
    else
      walk_children(node, ctx, state)
    end
  end

  defp walk_ast(node, ctx, state), do: walk_children(node, ctx, state)

  defp walk_function_body(body, ctx, outer_state) do
    fn_queries =
      body
      |> walk_ast(ctx, new_scope_state())
      |> finalize_scope_queries()

    Enum.reduce(fn_queries, outer_state, fn query, acc ->
      {_id, next} = record_query(acc, query, nil)
      next
    end)
  end

  defp walk_children({left, right}, ctx, state) do
    state = walk_ast(left, ctx, state)
    walk_ast(right, ctx, state)
  end

  defp walk_children({form, _meta, args}, ctx, state) when is_list(args) do
    state = walk_ast(form, ctx, state)
    Enum.reduce(args, state, &walk_ast(&1, ctx, &2))
  end

  defp walk_children(list, ctx, state) when is_list(list) do
    Enum.reduce(list, state, &walk_ast(&1, ctx, &2))
  end

  defp walk_children(_other, _ctx, state), do: state

  defp record_query(state, query, refined_id) do
    id = state.next_id
    state = mark_refined(state, refined_id)

    updated = %{
      state
      | queries: [{id, query} | state.queries],
        next_id: id + 1
    }

    {id, updated}
  end

  defp mark_refined(state, nil), do: state
  defp mark_refined(state, id), do: %{state | refined_ids: MapSet.put(state.refined_ids, id)}

  defp inspect_query_node({:|>, _, _} = pipe_node, ctx, bindings) do
    pipe_node
    |> unroll_pipe()
    |> inspect_pipe(ctx, bindings)
  end

  defp inspect_query_node({:from, meta, args}, ctx, bindings) do
    case parse_from(args, meta, ctx, bindings) do
      {:ok, _table, _binding, _cols, _line, refined_id, :skip_query} ->
        {:prune, refined_id}

      {:ok, table, _binding, cols, line, refined_id, :check} when cols != [] ->
        {:found, %{table: table, columns: cols, line: line, kind: :from}, refined_id}

      {:ok, table, _binding, [], line, refined_id, :check} ->
        {:base_only, %{table: table, columns: [], line: line, kind: :from}, refined_id}

      :error ->
        :skip
    end
  end

  defp inspect_query_node(_node, _ctx, _bindings), do: :skip

  defp inspect_get_by(schema_ast, clauses, meta, ctx) do
    table = SchemaRegistry.resolve_table(schema_ast, ctx.registry, ctx.aliases, ctx.current_module)
    cols = extract_clause_keys(clauses)

    if is_binary(table) and cols != [] do
      line = Keyword.get(meta, :line, 1)
      {:found, %{table: table, columns: cols, line: line, kind: :get_by}}
    else
      :skip
    end
  end

  defp inspect_pipe([head | rest], ctx, bindings) do
    case parse_pipe_head(head, ctx, bindings) do
      {:ok, _table, _initial_cols, _line, refined_id, :skip_query} ->
        {:prune, refined_id}

      {:ok, table, initial_cols, line, refined_id, :check} ->
        inspect_pipe_steps(table, initial_cols, line, refined_id, rest)

      :error ->
        :skip
    end
  end

  defp inspect_pipe(_, _ctx, _bindings), do: :skip

  defp inspect_pipe_steps(table, initial_cols, line, refined_id, rest) do
    cond do
      Enum.any?(rest, &constant_false_where_step?/1) ->
        {:prune, refined_id}

      not all_known_pipe_steps?(rest) ->
        {:prune, refined_id}

      true ->
        step_cols = Enum.flat_map(rest, &extract_where_step_columns/1)
        all_cols = Enum.uniq(initial_cols ++ step_cols)

        if all_cols != [] do
          {:found, %{table: table, columns: all_cols, line: line, kind: :pipe}, refined_id}
        else
          {:base_only, %{table: table, columns: [], line: line, kind: :pipe}, refined_id}
        end
    end
  end

  defp parse_pipe_head({:from, meta, args}, ctx, bindings) do
    case parse_from(args, meta, ctx, bindings) do
      {:ok, table, _binding, cols, line, refined_id, status} ->
        {:ok, table, cols, line, refined_id, status}

      :error ->
        :error
    end
  end

  defp parse_pipe_head({var, meta, var_ctx}, _ctx, bindings)
       when is_atom(var) and is_atom(var_ctx) do
    case Map.fetch(bindings, var) do
      {:ok, {id, %{table: table, columns: cols}}} ->
        {:ok, table, cols, Keyword.get(meta, :line, 1), id, :check}

      :error ->
        :error
    end
  end

  defp parse_pipe_head({:__aliases__, meta, _} = schema_ast, ctx, _bindings) do
    resolve_pipe_head_table(schema_ast, meta, ctx)
  end

  defp parse_pipe_head({:__MODULE__, meta, _} = mod_ast, ctx, _bindings) do
    resolve_pipe_head_table(mod_ast, meta, ctx)
  end

  defp parse_pipe_head({{:., meta, [mod_ast, :base_query]}, _, _}, ctx, _bindings) do
    resolve_pipe_head_table(mod_ast, meta, ctx)
  end

  defp parse_pipe_head({:base_query, meta, _}, ctx, _bindings) do
    resolve_pipe_head_table({:__MODULE__, meta, nil}, meta, ctx)
  end

  defp parse_pipe_head(_, _ctx, _bindings), do: :error

  defp resolve_pipe_head_table(ast, meta, ctx) do
    case SchemaRegistry.resolve_table(ast, ctx.registry, ctx.aliases, ctx.current_module) do
      table when is_binary(table) -> {:ok, table, [], Keyword.get(meta, :line, 1), nil, :check}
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

  defp constant_false_where_step?({:where, _, [false]}), do: true
  defp constant_false_where_step?({:where, _, [_bindings, false]}), do: true
  defp constant_false_where_step?({{:., _, [_, :where]}, _, [false]}), do: true
  defp constant_false_where_step?({{:., _, [_, :where]}, _, [_bindings, false]}), do: true
  defp constant_false_where_step?(_), do: false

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

  defp parse_from([{:in, _, [binding_ast, source_ast]}], meta, ctx, bindings) do
    parse_from([{:in, [], [binding_ast, source_ast]}, []], meta, ctx, bindings)
  end

  defp parse_from([{:in, _, [binding_ast, source_ast]}, kw], meta, ctx, bindings) when is_list(kw) do
    with {:ok, binding} <- extract_root_binding(binding_ast),
         {:ok, table, base_cols, refined_id} <- resolve_from_source(source_ast, ctx, bindings) do
      where_clauses = Keyword.get_values(kw, :where)
      all_where_clauses = where_clauses ++ Keyword.get_values(kw, :or_where)
      line = Keyword.get(meta, :line, 1)

      if Enum.any?(where_clauses, &(&1 == false)) or Enum.any?(all_where_clauses, &contains_excluded_fragment?/1) do
        {:ok, table, binding, [], line, refined_id, :skip_query}
      else
        new_cols = Enum.flat_map(all_where_clauses, &extract_where_clause(&1, binding))
        cols = Enum.uniq(base_cols ++ new_cols)
        {:ok, table, binding, cols, line, refined_id, :check}
      end
    else
      _ -> :error
    end
  end

  defp parse_from(_, _meta, _ctx, _bindings), do: :error

  defp contains_excluded_fragment?(ast) do
    {_ast, found?} =
      Macro.prewalk(ast, false, fn
        {:fragment, _, [sql | _]} = node, acc when is_binary(sql) ->
          {node, acc or Regex.match?(@excluded_fragment_regex, sql)}

        node, acc ->
          {node, acc}
      end)

    found?
  end

  defp extract_root_binding({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {:ok, name}
  defp extract_root_binding([{name, _, ctx} | _]) when is_atom(name) and is_atom(ctx), do: {:ok, name}
  defp extract_root_binding(_), do: :error

  defp resolve_from_source({var, _, var_ctx}, _ctx, bindings)
       when is_atom(var) and is_atom(var_ctx) do
    case Map.fetch(bindings, var) do
      {:ok, {id, %{table: table, columns: cols}}} -> {:ok, table, cols, id}
      :error -> :error
    end
  end

  defp resolve_from_source({{:., _, [mod_ast, :base_query]}, _, _}, ctx, _bindings) do
    case SchemaRegistry.resolve_table(mod_ast, ctx.registry, ctx.aliases, ctx.current_module) do
      table when is_binary(table) -> {:ok, table, [], nil}
      _ -> :error
    end
  end

  defp resolve_from_source({:base_query, _, _}, ctx, _bindings) do
    case SchemaRegistry.resolve_table({:__MODULE__, [], nil}, ctx.registry, ctx.aliases, ctx.current_module) do
      table when is_binary(table) -> {:ok, table, [], nil}
      _ -> :error
    end
  end

  defp resolve_from_source(source_ast, ctx, _bindings) do
    case SchemaRegistry.resolve_table(source_ast, ctx.registry, ctx.aliases, ctx.current_module) do
      table when is_binary(table) -> {:ok, table, [], nil}
      _ -> :error
    end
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
