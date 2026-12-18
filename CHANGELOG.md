# Changelog

## 0.1.2

- Set `exit_status: 0` on `ExcellentMigrationsMissingIndex.CredoCheck` so findings are reported as warnings without failing `mix credo` / `mix credo --strict` (overrideable via `exit_status:` in `.credo.exs`).

## 0.1.1

- Fix false positives on composed queries (`base = from(...)` refined via `from(x in base, where: ...)` or `base |> where(...)`) and constant-false `where: false` queries.
- Fix false positives on `Repo.preload` / `Ecto.Query.preload` queries and private helpers only called from preload contexts.
- Fix false positives on `on_conflict:` upsert queries, `EXCLUDED.` fragments, and private helpers only called from `on_conflict:` contexts.
- Recognize non-soft-delete partial index `WHERE` predicates in `IndexCatalog.covered?/3`.

## 0.1.0

- Initial release: `missing_index_for_query` detection, Credo check, and `mix excellent_migrations.check_query_indexes`.
