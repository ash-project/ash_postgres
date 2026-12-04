# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.DynamicRepoTest do
  use AshPostgres.RepoCase, async: false

  import Ash.Expr

  alias AshPostgres.Test.Post
  alias AshPostgres.Test.Temporal.Tier
  alias Ecto.Adapters.SQL.Sandbox

  defmodule DynamicOnlyRepo do
    @moduledoc false
    use AshPostgres.Repo, otp_app: :ash_postgres

    defdelegate min_pg_version, to: AshPostgres.TestRepo
    defdelegate installed_extensions, to: AshPostgres.TestRepo
  end

  @context %{data_layer: %{repo: DynamicOnlyRepo}}

  setup do
    config =
      AshPostgres.TestRepo.config()
      |> Keyword.take([:hostname, :port, :username, :password, :database, :types])

    pid = start_supervised!({DynamicOnlyRepo, [name: nil, pool: Sandbox, pool_size: 1] ++ config})
    DynamicOnlyRepo.put_dynamic_repo(pid)
    :ok = Sandbox.checkout(pid)
  end

  test "an upsert renders its VALUES and ON CONFLICT through the dynamic repo" do
    assert %{score: 1} =
             Post
             |> Ash.Changeset.for_create(:create, %{title: "a"}, upsert?: true, context: @context)
             |> Ash.Changeset.atomic_set(:score, expr(fragment("(SELECT 1)")))
             |> Ash.create!()
  end

  test "create_tenant! creates the schema through the dynamic repo" do
    AshPostgres.MultiTenancy.create_tenant!("dynamic_repo_a", DynamicOnlyRepo)
    assert schema_exists?("dynamic_repo_a")
  end

  test "rename_tenant renames the schema through the dynamic repo" do
    DynamicOnlyRepo.query!(~s(CREATE SCHEMA "dynamic_repo_a"))
    AshPostgres.MultiTenancy.rename_tenant(DynamicOnlyRepo, "dynamic_repo_a", "dynamic_repo_b")
    assert schema_exists?("dynamic_repo_b")
  end

  defp schema_exists?(name) do
    DynamicOnlyRepo.query!(
      "SELECT 1 FROM information_schema.schemata WHERE schema_name = $1",
      [name]
    ).num_rows == 1
  end

  @tag :postgres_17
  test "update_many renders its MERGE through the dynamic repo" do
    post = Ash.create!(Post, %{title: "a"}, context: @context)

    assert %Ash.BulkResult{status: :success, records: [%{title: "b"}]} =
             Ash.update_many([{post, %{title: "b"}}], Post, :update,
               context: @context,
               return_records?: true,
               return_errors?: true
             )
  end

  @tag :postgres_18
  test "a temporal update over a portion renders its split write through the dynamic repo" do
    DynamicOnlyRepo.query!(
      "INSERT INTO tier (id, name, valid_at) VALUES (1, 'a', tstzrange('2026-01-01', '2026-04-01', '[)'))"
    )

    Tier
    |> Ash.Query.as_of(~U[2026-02-01 00:00:00.000000Z])
    |> Ash.read_one!(context: @context)
    |> Ash.Changeset.for_update(:rename, %{name: "b"}, context: @context)
    |> Ash.Changeset.as_of(%Ash.Range{
      lower: ~U[2026-02-01 00:00:00.000000Z],
      upper: ~U[2026-03-01 00:00:00.000000Z],
      bounds: :"[)"
    })
    |> Ash.update!()

    assert [["a"], ["b"], ["a"]] =
             DynamicOnlyRepo.query!("SELECT name FROM tier ORDER BY lower(valid_at)").rows
  end
end
