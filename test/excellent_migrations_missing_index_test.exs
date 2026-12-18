defmodule ExcellentMigrationsMissingIndexTest do
  use ExUnit.Case, async: true

  alias ExcellentMigrationsMissingIndex.{CredoCheck, IndexCatalog, SchemaRegistry}

  @migration """
  defmodule CreateWidgets do
    use Ecto.Migration

    def change do
      create table(:widgets) do
        add :facility_id, :binary_id
        add :sku, :string
        add :status, :string
        add :deleted_at, :utc_datetime
      end

      create index(:widgets, [:facility_id, :status])
    end
  end
  """

  @schema_source """
  defmodule MyApp.Widget do
    use Ecto.Schema

    schema "widgets" do
      field :facility_id, :binary_id
      field :sku, :string
      field :status, :string
      field :deleted_at, :utc_datetime
    end
  end
  """

  setup do
    catalog = IndexCatalog.apply_source(%{}, @migration)
    registry = SchemaRegistry.from_source(@schema_source)
    %{catalog: catalog, registry: registry}
  end

  describe "detect/4" do
    test "flags unindexed from/2 query", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku) do
          from(w in Widget, where: w.sku == ^sku)
        end
      end
      """

      assert [finding] =
               ExcellentMigrationsMissingIndex.detect(source, catalog, registry, file: "lib/my_app/widget_queries.ex")

      assert finding.type == :missing_index_for_query
      assert finding.table == "widgets"
      assert finding.columns == ["sku"]
      assert finding.line == 6
      assert finding.message =~ "widgets"
      assert finding.message =~ ":sku"
    end

    test "flags unindexed pipe query and Repo.get_by/2", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.{Repo, Widget}

        def by_status(status) do
          Widget.base_query()
          |> where([w], w.status == ^status)
          |> Repo.all()
        end

        def fetch_by_sku(sku) do
          Repo.get_by(Widget, sku: sku)
        end
      end
      """

      findings = ExcellentMigrationsMissingIndex.detect(source, catalog, registry)
      assert length(findings) == 2
      assert Enum.map(findings, & &1.columns) == [["status"], ["sku"]]
    end

    test "passes when leading index column or primary key is in where clause", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.{Repo, Widget}

        def by_facility_and_sku(facility_id, sku) do
          Widget.base_query()
          |> where([w], w.facility_id == ^facility_id)
          |> where([w], w.sku == ^sku)
          |> Repo.all()
        end

        def by_id(id) do
          from(w in Widget, where: w.id == ^id)
        end

        def get_by_facility(facility_id) do
          Repo.get_by!(Widget, %{facility_id: facility_id})
        end
      end
      """

      assert ExcellentMigrationsMissingIndex.detect(source, catalog, registry) == []
    end

    test "ignores base_query definitions and soft-delete-only filters", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.Widget do
        import Ecto.Query

        def base_query do
          from(w in __MODULE__, where: is_nil(w.deleted_at))
        end

        def all_active do
          from(w in __MODULE__, where: is_nil(w.deleted_at))
        end
      end
      """

      assert ExcellentMigrationsMissingIndex.detect(source, catalog, registry) == []
    end

    test "supports excellent_migrations safety-assured-for-next-line comments", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku) do
          # excellent_migrations:safety-assured-for-next-line missing_index_for_query
          from(w in Widget, where: w.sku == ^sku)
        end
      end
      """

      assert ExcellentMigrationsMissingIndex.detect(source, catalog, registry) == []
    end

    test "supports excellent_migrations safety-assured-for-this-file comments", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        # excellent_migrations:safety-assured-for-this-file missing_index_for_query
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku) do
          from(w in Widget, where: w.sku == ^sku)
        end
      end
      """

      assert ExcellentMigrationsMissingIndex.detect(source, catalog, registry) == []
    end

    test "respects skip_checks option", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku), do: from(w in Widget, where: w.sku == ^sku)
      end
      """

      assert ExcellentMigrationsMissingIndex.detect(source, catalog, registry, skip_checks: [:missing_index_for_query]) ==
               []
    end
  end

  describe "check_project/1" do
    @tag :tmp_dir
    test "reads migrations and sources from disk", %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "migrations"))
      File.mkdir_p!(Path.join(dir, "lib"))
      File.write!(Path.join(dir, "migrations/20240101000000_create_widgets.exs"), @migration)
      File.write!(Path.join(dir, "lib/widget.ex"), @schema_source)

      File.write!(Path.join(dir, "lib/widget_queries.ex"), """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.{Repo, Widget}

        def by_facility(id), do: Repo.get_by(Widget, facility_id: id)
        def by_sku(sku), do: Repo.get_by(Widget, sku: sku)
      end
      """)

      assert [finding] =
               ExcellentMigrationsMissingIndex.check_project(
                 migrations_glob: Path.join(dir, "migrations/*.exs"),
                 source_glob: Path.join(dir, "lib/**/*.ex")
               )

      assert finding.file == Path.join(dir, "lib/widget_queries.ex")
      assert finding.line == 6
      assert finding.columns == ["sku"]
    end
  end

  describe "CredoCheck.run/2" do
    setup do
      {:ok, _} = Application.ensure_all_started(:credo)
      :ok
    end

    test "emits a Credo issue for unindexed queries in lib/ files", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueries do
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku) do
          from(w in Widget, where: w.sku == ^sku)
        end
      end
      """

      source_file = Credo.SourceFile.parse(source, "lib/my_app/widget_queries.ex")
      issues = CredoCheck.run(source_file, catalog: catalog, schema_registry: registry)

      assert [issue] = issues
      assert issue.line_no == 6
      assert issue.message =~ "widgets"
      assert issue.message =~ ":sku"
    end

    test "skips files under test/", %{catalog: catalog, registry: registry} do
      source = """
      defmodule MyApp.WidgetQueriesTest do
        import Ecto.Query
        alias MyApp.Widget

        def by_sku(sku), do: from(w in Widget, where: w.sku == ^sku)
      end
      """

      source_file = Credo.SourceFile.parse(source, "test/my_app/widget_queries_test.exs")
      assert CredoCheck.run(source_file, catalog: catalog, schema_registry: registry) == []
    end
  end
end
