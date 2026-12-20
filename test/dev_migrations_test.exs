# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.DevMigrationsTest do
  use AshPostgres.RepoCase, async: false
  @moduletag :migration
  @moduletag :tmp_dir

  alias Ecto.Adapters.SQL.Sandbox

  setup %{tmp_dir: tmp_dir} do
    current_shell = Mix.shell()

    :ok = Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      Mix.shell(current_shell)
    end)

    Sandbox.checkout(AshPostgres.DevTestRepo)

    # Copy existing snapshots to tmp dir so the generator doesn't
    # re-generate extensions or delete orphan snapshots from test_priv/
    snapshot_path = Path.join(tmp_dir, "snapshots")
    source = AshPostgres.TestPaths.path("resource_snapshots")

    if File.exists?(source) do
      File.cp_r!(source, snapshot_path)
    end

    %{snapshot_path: snapshot_path}
  end

  defmacrop defresource(mod, do: body) do
    quote do
      Code.compiler_options(ignore_module_conflict: true)

      defmodule unquote(mod) do
        use Ash.Resource,
          domain: nil,
          data_layer: AshPostgres.DataLayer

        unquote(body)
      end

      Code.compiler_options(ignore_module_conflict: false)
    end
  end

  defmacrop defposts(do: body) do
    quote do
      defresource Post do
        postgres do
          table "posts"
          repo(AshPostgres.DevTestRepo)

          custom_indexes do
            # need one without any opts
            index(["id"])
            index(["id"], unique: true, name: "test_unique_index")
          end
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        unquote(body)
      end
    end
  end

  defmacrop defdomain(resources) do
    quote do
      Code.compiler_options(ignore_module_conflict: true)

      defmodule Domain do
        use Ash.Domain

        resources do
          for resource <- unquote(resources) do
            resource(resource)
          end
        end
      end

      Code.compiler_options(ignore_module_conflict: false)
    end
  end

  setup do
    migrations_dev_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])

    initial_migration_files =
      if File.exists?(migrations_dev_path), do: File.ls!(migrations_dev_path), else: []

    tenant_migrations_dev_path =
      AshPostgres.TestPaths.path(["dev_test_repo", "tenant_migrations"])

    initial_tenant_migration_files =
      if File.exists?(tenant_migrations_dev_path),
        do: File.ls!(tenant_migrations_dev_path),
        else: []

    clean = fn ->
      if File.exists?(migrations_dev_path) do
        current_migration_files = File.ls!(migrations_dev_path)
        new_migration_files = current_migration_files -- initial_migration_files
        Enum.each(new_migration_files, &File.rm!(Path.join(migrations_dev_path, &1)))
      end

      if File.exists?(tenant_migrations_dev_path) do
        current_tenant_migration_files = File.ls!(tenant_migrations_dev_path)

        new_tenant_migration_files =
          current_tenant_migration_files -- initial_tenant_migration_files

        Enum.each(
          new_tenant_migration_files,
          &File.rm!(Path.join(tenant_migrations_dev_path, &1))
        )
      end

      AshPostgres.DevTestRepo.query!("DROP TABLE IF EXISTS posts")
    end

    clean.()

    on_exit(clean)
  end

  describe "--dev option" do
    test "rolls back dev migrations before deleting", %{snapshot_path: snapshot_path} do
      defposts do
        attributes do
          uuid_primary_key(:id)
          attribute(:title, :string, public?: true)
        end
      end

      defdomain([Post])

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
        dev: true,
        auto_name: true
      )

      # `migrate/1` replays every file sorted after its argument, so anchor on the
      # last committed migration to run only the newly generated one.
      {existing, [_new_migration]} =
        Path.wildcard(
          AshPostgres.TestPaths.path([
            "dev_test_repo",
            "migrations/**/*_migrate_resources*.exs"
          ])
        )
        |> Enum.split(-1)

      last_committed = List.last(existing)

      migrate(last_committed)
      assert table_exists?("posts")

      # Generating without dev: true rolls back the dev migration (dropping the table)
      # and creates a permanent migration in its place
      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
        auto_name: true
      )

      refute table_exists?("posts")

      migrate(last_committed)
      assert table_exists?("posts")
    end
  end

  describe "--dev option tenant" do
    test "rolls back dev migrations before deleting", %{snapshot_path: snapshot_path} do
      defposts do
        attributes do
          uuid_primary_key(:id)
          attribute(:title, :string, public?: true, primary_key?: true, allow_nil?: false)
        end

        multitenancy do
          strategy(:context)
        end
      end

      defdomain([Post])

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
        tenant_migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "tenant_migrations"]),
        dev: true,
        auto_name: true
      )

      org =
        AshPostgres.MultitenancyTest.DevMigrationsOrg
        |> Ash.Changeset.for_create(:create, %{name: "test1"}, authorize?: false)
        |> Ash.create!()

      assert [_] =
               Enum.sort(
                 Path.wildcard(
                   AshPostgres.TestPaths.path([
                     "dev_test_repo",
                     "migrations/**/*_migrate_resources*.exs"
                   ])
                 )
               )
               |> Enum.reject(&String.contains?(&1, "extensions"))

      assert [_tenant_migration] =
               Enum.sort(
                 Path.wildcard(
                   AshPostgres.TestPaths.path([
                     "dev_test_repo",
                     "tenant_migrations/**/*_migrate_resources*.exs"
                   ])
                 )
               )
               |> Enum.reject(&String.contains?(&1, "extensions"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
        tenant_migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "tenant_migrations"]),
        auto_name: true
      )

      assert [_tenant_migration] =
               Enum.sort(
                 Path.wildcard(
                   AshPostgres.TestPaths.path([
                     "dev_test_repo",
                     "tenant_migrations/**/*_migrate_resources*.exs"
                   ])
                 )
               )
               |> Enum.reject(&String.contains?(&1, "extensions"))

      tenant_migrate()
      assert table_exists?("posts", "org_#{org.id}")
    end
  end

  describe "composite foreign keys" do
    # https://github.com/ash-project/ash_postgres/issues/805
    #
    # The exact resource/table names are load-bearing: the bug was an
    # ordering tie-break in the generator's dependency resolution, and
    # renaming these resources made it disappear.
    test "a match_with reference's generated migration applies cleanly", %{
      snapshot_path: snapshot_path
    } do
      defresource Site do
        postgres do
          table "sites"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      defresource A do
        postgres do
          table "as"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end

        relationships do
          belongs_to :site, Site do
            allow_nil?(false)
            primary_key?(true)
          end
        end
      end

      defresource Junction do
        postgres do
          table "junctions"
          repo(AshPostgres.DevTestRepo)

          references do
            reference(:a, match_with: [site_id: :site_id])
          end
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end

        relationships do
          belongs_to :a, A do
            allow_nil?(false)
          end

          belongs_to :site, Site do
            allow_nil?(false)
            primary_key?(true)
          end
        end
      end

      defdomain([Site, A, Junction])

      # The copied snapshots include tables (e.g. multitenant_orgs) that are
      # not in this domain; without this the generator prompts about
      # renaming/dropping them as orphans.
      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(
          ~s(DROP TABLE IF EXISTS "junctions", "as", "sites" CASCADE)
        )
      end)

      existing_files =
        Path.wildcard(AshPostgres.TestPaths.path(["dev_test_repo", "migrations/**/*.exs"]))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
        auto_name: true
      )

      assert [_new_file] =
               Path.wildcard(AshPostgres.TestPaths.path(["dev_test_repo", "migrations/**/*.exs"])) --
                 existing_files

      migrate(existing_files |> Enum.sort() |> List.last())

      assert table_exists?("sites")
      assert table_exists?("as")
      assert table_exists?("junctions")
    end

    test "adding a composite match_with reference to an existing table migrates up and rolls back cleanly",
         %{snapshot_path: snapshot_path} do
      defresource CellParent do
        postgres do
          table "cell_parents"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:cell_id, :string, primary_key?: true, allow_nil?: false, public?: true)
        end
      end

      defresource CellChild do
        postgres do
          table "cell_children"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      defdomain([CellParent, CellChild])

      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(
          ~s(DROP TABLE IF EXISTS "cell_children", "cell_parents" CASCADE)
        )
      end)

      migrations_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])
      existing_files = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [file1] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- existing_files
      migrate(existing_files |> Enum.sort() |> List.last())

      # Ensure second migration gets a strictly greater timestamp than file1
      Process.sleep(1_100)

      defresource CellChild do
        postgres do
          table "cell_children"
          repo(AshPostgres.DevTestRepo)

          references do
            reference(:cell_parent, match_with: [parent_cell_id: :cell_id])
          end
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:parent_id, :uuid, public?: true)
          attribute(:parent_cell_id, :string, public?: true)
        end

        relationships do
          belongs_to :cell_parent, CellParent do
            source_attribute(:parent_id)
            define_attribute?(false)
            public?(true)
          end
        end
      end

      defdomain([CellParent, CellChild])

      before_second = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [file2] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- before_second

      migrate(file1)
      assert column_exists?("cell_children", "parent_id")
      assert column_exists?("cell_children", "parent_cell_id")

      rollback_file(file2)
      refute column_exists?("cell_children", "parent_id")
      refute column_exists?("cell_children", "parent_cell_id")
    end

    test "adding a column while renaming and modifying another migrates up and rolls back cleanly",
         %{snapshot_path: snapshot_path} do
      defresource RenameItem do
        postgres do
          table "rename_items"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:title, :string, public?: true)
        end
      end

      defdomain([RenameItem])

      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(~s(DROP TABLE IF EXISTS "rename_items" CASCADE))
      end)

      migrations_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])
      existing_files = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [file1] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- existing_files
      migrate(existing_files |> Enum.sort() |> List.last())

      Process.sleep(1_100)

      defresource RenameItem do
        postgres do
          table "rename_items"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:note, :string, public?: true)
          attribute(:name, :string, allow_nil?: false, default: "untitled", public?: true)
        end
      end

      defdomain([RenameItem])

      send(self(), {:mix_shell_input, :yes?, true})
      send(self(), {:mix_shell_input, :prompt, "name"})

      before_second = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [file2] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- before_second

      migrate(file1)
      assert column_exists?("rename_items", "note")
      assert column_exists?("rename_items", "name")
      refute column_exists?("rename_items", "title")

      rollback_file(file2)
      refute column_exists?("rename_items", "note")
      refute column_exists?("rename_items", "name")
      assert column_exists?("rename_items", "title")
    end

    test "composite primary key with an identity and self-reference keeps all PK columns in create table",
         %{snapshot_path: snapshot_path} do
      defresource PhaseTemplate do
        postgres do
          table "phase_templates"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      defresource PhaseStep do
        postgres do
          table "phase_steps"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end
      end

      defresource TemplatePhaseEntry do
        postgres do
          table "template_phase_entries"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:name, :string, allow_nil?: false, public?: true)
        end

        identities do
          identity(:unique_id, [:id])
        end

        relationships do
          belongs_to(:template, PhaseTemplate,
            primary_key?: true,
            allow_nil?: false,
            public?: true
          )

          belongs_to(:step, PhaseStep, primary_key?: true, allow_nil?: false, public?: true)

          belongs_to :previous_entry, __MODULE__ do
            source_attribute(:follows)
            destination_attribute(:id)
            attribute_writable?(true)
            allow_nil?(true)
            public?(true)
          end
        end
      end

      defdomain([PhaseTemplate, PhaseStep, TemplatePhaseEntry])

      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(
          ~s(DROP TABLE IF EXISTS "template_phase_entries", "phase_steps", "phase_templates" CASCADE)
        )
      end)

      migrations_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])
      existing_files = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [new_file] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- existing_files
      contents = File.read!(new_file)
      [up_side, _down_side] = String.split(contents, "def down", parts: 2)

      assert [[create_block]] =
               Regex.scan(~r/create table\(:template_phase_entries.*?\) do.*?end/s, up_side)

      assert create_block =~ ~r/add\s*\(?\s*:id,/
      assert create_block =~ ~r/add\s*\(?\s*:template_id,/
      assert create_block =~ ~r/add\s*\(?\s*:step_id,/
      assert create_block =~ ~r/add\s*\(?\s*:follows,/

      migrate(existing_files |> Enum.sort() |> List.last())
      assert table_exists?("template_phase_entries")

      rollback_file(new_file)
      refute table_exists?("template_phase_entries")
    end

    test "a cross-table FK from an earlier resource does not split a later table's create table",
         %{snapshot_path: snapshot_path} do
      defresource LaterPlan do
        postgres do
          table "later_plans"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:code, :string, allow_nil?: false, public?: true)
          attribute(:label, :string, public?: true)
        end

        identities do
          identity(:unique_code, [:code])
        end
      end

      defresource EarlyInvite do
        postgres do
          table "early_invites"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end

        relationships do
          belongs_to(:later_plan, LaterPlan, allow_nil?: false, public?: true)
        end
      end

      defdomain([EarlyInvite, LaterPlan])

      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(
          ~s(DROP TABLE IF EXISTS "early_invites", "later_plans" CASCADE)
        )
      end)

      migrations_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])
      existing_files = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [new_file] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- existing_files
      contents = File.read!(new_file)
      [up_side, _down_side] = String.split(contents, "def down", parts: 2)

      assert [[create_block]] =
               Regex.scan(~r/create table\(:later_plans.*?\) do.*?end/s, up_side)

      assert create_block =~ ~r/add\s*\(?\s*:id,/
      assert create_block =~ ~r/add\s*\(?\s*:code,/
      assert create_block =~ ~r/add\s*\(?\s*:label,/
      refute up_side =~ "alter table(:later_plans)"

      migrate(existing_files |> Enum.sort() |> List.last())
      assert table_exists?("early_invites")
      assert table_exists?("later_plans")

      rollback_file(new_file)
      refute table_exists?("early_invites")
      refute table_exists?("later_plans")
    end

    test "belongs_to followed by regular attributes still streamlines inline into create table",
         %{snapshot_path: snapshot_path} do
      defresource StreamlineOwner do
        postgres do
          table "a_streamline_owners"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
          attribute(:name, :string, public?: true)
        end
      end

      defresource StreamlineItem do
        postgres do
          table "b_streamline_items"
          repo(AshPostgres.DevTestRepo)
        end

        actions do
          defaults([:create, :read, :update, :destroy])
        end

        attributes do
          uuid_primary_key(:id)
        end

        relationships do
          belongs_to(:parent, __MODULE__, allow_nil?: true, public?: true)
          belongs_to(:owner, StreamlineOwner, allow_nil?: false, public?: true)
        end

        attributes do
          attribute(:title, :string, public?: true)
        end
      end

      defdomain([StreamlineOwner, StreamlineItem])

      File.rm_rf!(Path.join(snapshot_path, "dev_test_repo/multitenant_orgs"))

      on_exit(fn ->
        AshPostgres.DevTestRepo.query!(
          ~s(DROP TABLE IF EXISTS "b_streamline_items", "a_streamline_owners" CASCADE)
        )
      end)

      migrations_path = AshPostgres.TestPaths.path(["dev_test_repo", "migrations"])
      existing_files = Path.wildcard(Path.join(migrations_path, "**/*.exs"))

      AshPostgres.MigrationGenerator.generate(Domain,
        snapshot_path: snapshot_path,
        migration_path: migrations_path,
        auto_name: true
      )

      assert [new_file] = Path.wildcard(Path.join(migrations_path, "**/*.exs")) -- existing_files
      contents = File.read!(new_file)
      [up_side, _down_side] = String.split(contents, "def down", parts: 2)

      assert [[create_block]] =
               Regex.scan(~r/create table\(:b_streamline_items.*?\) do.*?end/s, up_side)

      assert create_block =~ ~r/add\s*\(?\s*:owner_id,\s*references\(:a_streamline_owners/
      assert create_block =~ ~r/add\s*\(?\s*:parent_id,\s*references\(:b_streamline_items/
      assert create_block =~ ~r/add\s*\(?\s*:title,/
      refute up_side =~ "alter table(:b_streamline_items)"

      migrate(existing_files |> Enum.sort() |> List.last())
      assert table_exists?("a_streamline_owners")
      assert table_exists?("b_streamline_items")

      rollback_file(new_file)
      refute table_exists?("b_streamline_items")
      refute table_exists?("a_streamline_owners")
    end
  end

  defp rollback_file(file) do
    {version, "_" <> _} = file |> Path.basename() |> Path.rootname() |> Integer.parse()
    [{mod, _}] = Code.compile_file(file)

    Ecto.Migration.Runner.run(
      AshPostgres.DevTestRepo,
      [],
      version,
      mod,
      :forward,
      :down,
      :down,
      all: true
    )

    Ecto.Migration.SchemaMigration.down(
      AshPostgres.DevTestRepo,
      AshPostgres.DevTestRepo.config(),
      version,
      prefix: nil
    )
  end

  defp column_exists?(table, column, schema \\ "public") do
    %{rows: [[exists]]} =
      AshPostgres.DevTestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = $1 AND table_name = $2 AND column_name = $3)",
        [schema, table, column]
      )

    exists
  end

  defp migrate(after_file) do
    AshPostgres.MultiTenancy.migrate_tenant(
      nil,
      AshPostgres.DevTestRepo,
      AshPostgres.TestPaths.path(["dev_test_repo", "migrations"]),
      after_file
    )
  end

  defp tenant_migrate do
    for tenant <- AshPostgres.DevTestRepo.all_tenants() do
      AshPostgres.MultiTenancy.migrate_tenant(
        tenant,
        AshPostgres.DevTestRepo,
        AshPostgres.TestPaths.path(["dev_test_repo", "tenant_migrations"])
      )
    end
  end

  defp table_exists?(table, schema \\ "public") do
    %{rows: [[exists]]} =
      AshPostgres.DevTestRepo.query!(
        "SELECT EXISTS (SELECT 1 FROM information_schema.tables WHERE table_schema = $1 AND table_name = $2)",
        [schema, table]
      )

    exists
  end
end
