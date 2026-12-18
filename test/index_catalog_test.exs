defmodule ExcellentMigrationsMissingIndex.IndexCatalogTest do
  use ExUnit.Case, async: true

  alias ExcellentMigrationsMissingIndex.IndexCatalog

  describe "apply_source/2 and covered?/3" do
    test "tracks default primary key on create table" do
      migration = """
      defmodule CreateWidgets do
        use Ecto.Migration

        def change do
          create table(:widgets) do
            add :name, :string
          end
        end
      end
      """

      catalog = IndexCatalog.apply_source(%{}, migration)

      assert IndexCatalog.known_table?(catalog, "widgets")
      assert IndexCatalog.covered?(catalog, "widgets", ["id"])
      refute IndexCatalog.covered?(catalog, "widgets", ["name"])
    end

    test "tracks explicit binary_id primary key when primary_key: false" do
      migration = """
      defmodule CreateGadgets do
        use Ecto.Migration

        def up do
          create table(:gadgets, primary_key: false) do
            add :gadget_uuid, :binary_id, primary_key: true
            add :sku, :string
          end
        end

        def down do
          drop table(:gadgets)
        end
      end
      """

      catalog = IndexCatalog.apply_source(%{}, migration)

      assert IndexCatalog.known_table?(catalog, "gadgets")
      assert IndexCatalog.covered?(catalog, "gadgets", ["gadget_uuid"])
      refute IndexCatalog.covered?(catalog, "gadgets", ["id"])
      refute IndexCatalog.covered?(catalog, "gadgets", ["sku"])
    end

    test "replays only up/0 when both up/0 and down/0 exist" do
      migration = """
      defmodule AddSkuIndex do
        use Ecto.Migration

        def up do
          create table(:items) do
            add :sku, :string
          end

          create unique_index(:items, [:sku], concurrently: true)
        end

        def down do
          drop unique_index(:items, [:sku], concurrently: true)
          drop table(:items)
        end
      end
      """

      catalog = IndexCatalog.apply_source(%{}, migration)

      assert IndexCatalog.known_table?(catalog, "items")
      assert IndexCatalog.covered?(catalog, "items", ["sku"])
    end

    test "enforces leading-column semantics for composite indexes" do
      migration = """
      defmodule AddCompositeIndex do
        use Ecto.Migration

        def change do
          create table(:orders) do
            add :facility_id, :binary_id
            add :status, :string
            add :external_ref, :string
          end

          create index(:orders, [:facility_id, :status])
        end
      end
      """

      catalog = IndexCatalog.apply_source(%{}, migration)

      assert IndexCatalog.covered?(catalog, "orders", ["facility_id"])
      assert IndexCatalog.covered?(catalog, "orders", ["facility_id", "status"])
      assert IndexCatalog.covered?(catalog, "orders", ["external_ref", "facility_id"])
      refute IndexCatalog.covered?(catalog, "orders", ["status"])
      refute IndexCatalog.covered?(catalog, "orders", ["external_ref"])
    end

    test "handles dropping indexes, renaming indexes, and renaming tables across migrations" do
      m1 = """
      defmodule M1 do
        use Ecto.Migration
        def change do
          create table(:old_actors) do
            add :auth0_id, :string
            add :email, :string
          end
          create index(:old_actors, [:auth0_id], name: :old_auth0_idx)
          create index(:old_actors, [:email], name: :old_email_idx)
        end
      end
      """

      m2 = """
      defmodule M2 do
        use Ecto.Migration
        def up do
          rename table(:old_actors), to: table(:actors)
          rename index(:actors, [:email], name: :old_email_idx), to: :actors_email_idx
          drop index(:actors, [:auth0_id], name: :old_auth0_idx)
        end
      end
      """

      catalog =
        %{}
        |> IndexCatalog.apply_source(m1)
        |> IndexCatalog.apply_source(m2)

      refute IndexCatalog.known_table?(catalog, "old_actors")
      assert IndexCatalog.known_table?(catalog, "actors")
      assert IndexCatalog.covered?(catalog, "actors", ["email"])
      refute IndexCatalog.covered?(catalog, "actors", ["auth0_id"])
    end

    test "parses raw SQL CREATE INDEX and DROP INDEX including expressions" do
      m1 = """
      defmodule RawSqlCreate do
        use Ecto.Migration
        def up do
          create table(:networks) do
            add :name, :string
            add :code, :string
          end

          execute(\"\"\"
          CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS networks_lower_name_idx
          ON public.networks (lower(trim(name)))
          WHERE deleted_at IS NULL
          \"\"\")

          execute("CREATE INDEX networks_code_idx ON networks (code DESC)")
        end
      end
      """

      m2 = """
      defmodule RawSqlDrop do
        use Ecto.Migration
        def up do
          execute("DROP INDEX CONCURRENTLY IF EXISTS networks_code_idx")
        end
      end
      """

      catalog =
        %{}
        |> IndexCatalog.apply_source(m1)
        |> IndexCatalog.apply_source(m2)

      assert IndexCatalog.covered?(catalog, "networks", ["name"])
      refute IndexCatalog.covered?(catalog, "networks", ["code"])
    end

    test "treats non-soft-delete partial index WHERE predicates as covering when all predicate columns match" do
      migration = """
      defmodule CreateAreaManagers do
        use Ecto.Migration

        def change do
          create table(:area_managers) do
            add :user_id, :string
            add :active_to, :date
            add :deleted_at, :utc_datetime
            add :role, :string
          end

          create unique_index(:area_managers, [:user_id],
                   where: "active_to IS NULL",
                   name: :area_managers_open_idx
                 )

          create index(:area_managers, [:user_id],
                   where: "deleted_at IS NULL",
                   name: :area_managers_live_idx
                 )

          create index(:area_managers, [:user_id],
                   where: "deleted_at IS NULL AND active_to IS NULL AND role = 'manager'",
                   name: :area_managers_open_mgr_idx
                 )
        end
      end
      """

      catalog = IndexCatalog.apply_source(%{}, migration)

      # Single non-soft-delete predicate matches
      assert IndexCatalog.covered?(catalog, "area_managers", ["active_to"])
      # Soft-delete-only predicate (`deleted_at IS NULL`) must NOT mask other unindexed columns
      refute IndexCatalog.covered?(catalog, "area_managers", ["role", "deleted_at"])
      refute IndexCatalog.covered?(catalog, "area_managers", ["role"])
    end
  end
end
