defmodule ExcellentMigrationsMissingIndex.SchemaRegistry do
  @moduledoc """
  Scans Elixir source files for Ecto `schema/2` definitions and maps
  schema module names to their underlying database table names.
  """

  @type t :: %{String.t() => String.t()}

  @doc """
  Builds a schema registry from all Elixir files matching `source_glob`.
  """
  @spec build(String.t()) :: t()
  def build(source_glob \\ "lib/**/*.ex") do
    source_glob
    |> Path.wildcard()
    |> Enum.reduce(%{}, &index_file/2)
  end

  @doc """
  Extracts `{module_name, table_name}` mappings from a source code string.
  """
  @spec from_source(String.t()) :: t()
  def from_source(source_code) do
    case Code.string_to_quoted(source_code) do
      {:ok, ast} -> extract_from_ast(ast)
      {:error, _} -> %{}
    end
  end

  @doc """
  Extracts alias mappings (`short_name => full_module_name`) from an AST.
  """
  @spec extract_aliases(Macro.t()) :: %{String.t() => String.t()}
  def extract_aliases(ast) do
    {_ast, aliases} =
      Macro.prewalk(ast, %{}, fn
        {:alias, _, [{:__aliases__, _, parts}]}, acc ->
          full = module_to_string(parts)
          short = parts |> List.last() |> Atom.to_string()
          {nil, Map.put(acc, short, full)}

        {:alias, _, [{:__aliases__, _, parts}, [as: {:__aliases__, _, as_parts}]]}, acc ->
          full = module_to_string(parts)
          short = module_to_string(as_parts)
          {nil, Map.put(acc, short, full)}

        {:alias, _, [{{:., _, [{:__aliases__, _, prefix_parts}, :{}]}, _, sub_aliases}]}, acc ->
          updated =
            Enum.reduce(sub_aliases, acc, fn
              {:__aliases__, _, sub_parts}, inner_acc ->
                full = module_to_string(prefix_parts ++ sub_parts)
                short = sub_parts |> List.last() |> Atom.to_string()
                Map.put(inner_acc, short, full)

              _, inner_acc ->
                inner_acc
            end)

          {nil, updated}

        node, acc ->
          {node, acc}
      end)

    aliases
  end

  @doc """
  Resolves an AST module reference (`{:__aliases__, _, parts}` or `{:__MODULE__, _, _}`)
  into a table name using `registry`, `aliases`, and `current_module`.
  """
  @spec resolve_table(Macro.t(), t(), %{String.t() => String.t()}, String.t() | nil) :: String.t() | nil
  def resolve_table({:__MODULE__, _, _}, registry, _aliases, current_module) when is_binary(current_module) do
    Map.get(registry, current_module)
  end

  def resolve_table({:__aliases__, _, [single]}, registry, aliases, _current_module) when is_atom(single) do
    short = Atom.to_string(single)
    full = Map.get(aliases, short, short)
    Map.get(registry, full)
  end

  def resolve_table({:__aliases__, _, [first | rest] = parts}, registry, aliases, _current_module)
      when is_atom(first) do
    full = module_to_string(parts)

    case Map.get(registry, full) do
      nil ->
        expanded = Map.get(aliases, Atom.to_string(first), Atom.to_string(first)) <> "." <> module_to_string(rest)
        Map.get(registry, expanded)

      table ->
        table
    end
  end

  def resolve_table(table, _registry, _aliases, _current_module) when is_binary(table), do: table
  def resolve_table(_, _registry, _aliases, _current_module), do: nil

  @doc """
  Converts an alias parts list like `[:MyApp, :Accounts, :User]` to `"MyApp.Accounts.User"`.
  """
  @spec module_to_string([atom()]) :: String.t()
  def module_to_string(parts) do
    Enum.map_join(parts, ".", &Atom.to_string/1)
  end

  defp index_file(path, acc) do
    case File.read(path) do
      {:ok, source} -> Map.merge(acc, from_source(source))
      {:error, _} -> acc
    end
  end

  defp extract_from_ast(ast) do
    {_ast, acc} =
      Macro.prewalk(ast, %{}, fn
        {:defmodule, _, [{:__aliases__, _, parts}, [do: body]]} = node, acc ->
          mod_name = module_to_string(parts)

          case find_schema_table(body) do
            nil -> {node, acc}
            table -> {node, Map.put(acc, mod_name, table)}
          end

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp find_schema_table(body) do
    {_ast, table} =
      Macro.prewalk(body, nil, fn
        {:schema, _, [table_name, [do: _block]]} = node, nil when is_binary(table_name) ->
          {node, table_name}

        node, acc ->
          {node, acc}
      end)

    table
  end
end
