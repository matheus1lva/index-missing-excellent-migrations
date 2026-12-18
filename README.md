# ExcellentMigrationsMissingIndex

A companion to [ExcellentMigrations](https://hex.pm/packages/excellent_migrations).
It flags Ecto queries in `lib/` whose filter columns have no index in your migrations.

ExcellentMigrations checks that migrations are safe to run.
This package checks the queries that run against them.

```elixir
# priv/repo/migrations/20240101000000_create_users.exs
create table(:users) do
  add :email, :string
end

# lib/my_app/accounts.ex
Repo.get_by(User, email: email)
# => lib/my_app/accounts.ex:12 Ecto query on table `users` filters by [:email],
#    none of which is the leading column of an index in the migrations.
```

## How it works

Everything is static: no database connection, no compiled app.

1. Replays `priv/repo/migrations/*.exs` in filename order to build the current index set per table.
   It reads `up/0` (or `change/0`) and skips `down/0`.
   It tracks primary keys, `index`/`unique_index`, `drop`/`drop_if_exists`, `rename table`, `rename index`,
   and raw SQL `CREATE [UNIQUE] INDEX` / `DROP INDEX` in `execute/1`, including expression indexes.
2. Maps Ecto schema modules in `lib/` to their table names, resolving aliases and `__MODULE__`.
3. Extracts the filtered columns from:
   - `from(x in Schema, where: ...)`
   - pipes from `Schema`, `Schema.base_query()` or `from/2` into `where/3` / `or_where/3`
   - `Repo.get_by/2,3` and `Repo.get_by!/2,3`
4. A query passes when at least one of its filter columns is the leading column of an index
   (PostgreSQL leading-column rule).

The check skips queries on tables it does not know, `base_query` definitions, and filters on `deleted_at` alone.

## Installation

```elixir
def deps do
  [
    {:excellent_migrations_missing_index, "~> 0.1", only: [:dev, :test], runtime: false}
  ]
end
```

## Usage

### Credo

Add the check to `.credo.exs`:

```elixir
%{
  configs: [
    %{
      name: "default",
      checks: %{
        extra: [
          {ExcellentMigrationsMissingIndex.CredoCheck, []}
        ]
      }
    }
  ]
}
```

Parameters (all optional):

| Param             | Default                       |
| ----------------- | ----------------------------- |
| `migrations_glob` | `"priv/repo/migrations/*.exs"` |
| `source_glob`     | `"lib/**/*.ex"`               |

### Mix task

```shell
mix excellent_migrations.check_query_indexes
mix excellent_migrations.check_query_indexes --paths lib/my_app/accounts.ex,lib/my_app/orders.ex
mix excellent_migrations.check_query_indexes --migrations "priv/other_repo/migrations/*.exs"
```

It exits with status 1 when it finds unindexed queries.

### ExUnit gate

When you cannot edit `.credo.exs` or CI config, run the check from a test.
List existing findings in a baseline so only new queries fail:

```elixir
defmodule MyApp.QueryIndexCoverageTest do
  use ExUnit.Case, async: true

  @baseline MapSet.new([
              {"lib/my_app/legacy.ex", "orders", ["external_ref"]}
            ])

  test "new Ecto queries are covered by an index" do
    unexpected =
      ExcellentMigrationsMissingIndex.check_project()
      |> Enum.reject(&MapSet.member?(@baseline, {&1.file, &1.table, &1.columns}))

    assert unexpected == [], Enum.map_join(unexpected, "\n", &"#{&1.file}:#{&1.line} #{&1.message}")
  end
end
```

### Programmatic

```elixir
ExcellentMigrationsMissingIndex.check_project(
  migrations_glob: "priv/repo/migrations/*.exs",
  source_glob: "lib/**/*.ex"
)
#=> [%{type: :missing_index_for_query, file: "lib/...", line: 12, table: "users", columns: ["email"], message: "..."}]
```

## Suppressing

It uses the ExcellentMigrations directives and config, with the danger type `missing_index_for_query`:

```elixir
# excellent_migrations:safety-assured-for-next-line missing_index_for_query
Repo.get_by(User, email: email)
```

```elixir
# excellent_migrations:safety-assured-for-this-file missing_index_for_query
```

```elixir
config :excellent_migrations, skip_checks: [:missing_index_for_query]
```

## Limitations

- PostgreSQL leading-column semantics only.
- One migrations glob per run. For several repos, run the mix task once per repo.
- Dynamic queries (`dynamic/2`, queries built in helper functions, string table names) are not analyzed.
- Partial indexes count as coverage without checking their `WHERE` predicate.
