# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.AggregateTenantTest do
  @moduledoc """
  An aggregate can be given a tenant with its `tenant` option. That tenant is the tenant of
  everything the aggregate reads: its relationship path, its field, and what its filter and sort
  refer to.
  """
  use AshPostgres.RepoCase, async: false

  require Ash.Query
  import Ash.Expr

  alias AshPostgres.MultitenancyTest.NonMultitenantPostLink
  alias AshPostgres.MultitenancyTest.Org, as: TenantOrg
  alias AshPostgres.MultitenancyTest.Post
  alias AshPostgres.MultitenancyTest.User

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered?(true)
    end
  end

  defmodule Group do
    @moduledoc false
    use Ash.Resource,
      domain: AshPostgres.Test.AggregateTenantTest.Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("aggregate_tenant_groups")
      repo(AshPostgres.TestRepo)
    end

    actions do
      defaults([:read, create: [:name]])
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    relationships do
      has_many(:orgs, AshPostgres.Test.AggregateTenantTest.Org, public?: true)
    end
  end

  defmodule Org do
    @moduledoc false
    use Ash.Resource,
      domain: AshPostgres.Test.AggregateTenantTest.Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("aggregate_tenant_orgs")
      repo(AshPostgres.TestRepo)
    end

    actions do
      defaults([:read, create: [:name, :group_id]])
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:name, :string, public?: true)
    end

    relationships do
      belongs_to(:group, AshPostgres.Test.AggregateTenantTest.Group,
        public?: true,
        attribute_public?: true
      )

      has_many(:notes, AshPostgres.Test.AggregateTenantTest.Note, public?: true)
    end

    aggregates do
      count(:notes_count, :notes, public?: true)
    end

    calculations do
      calculate(:notes_calc, :integer, expr(notes_count + 0), public?: true)
      calculate(:inline_notes_calc, :integer, expr(count(notes)), public?: true)
    end
  end

  defmodule Note do
    @moduledoc false
    use Ash.Resource,
      domain: AshPostgres.Test.AggregateTenantTest.Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("aggregate_tenant_notes")
      repo(AshPostgres.TestRepo)
    end

    multitenancy do
      strategy(:attribute)
      attribute(:tenant_id)
    end

    actions do
      defaults([:read, create: [:org_id, :tenant_id]])
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:tenant_id, :string, public?: true, allow_nil?: false)
    end

    relationships do
      belongs_to(:org, AshPostgres.Test.AggregateTenantTest.Org,
        public?: true,
        allow_nil?: false,
        attribute_public?: true
      )
    end
  end

  defp aggregates(query, opts \\ []) do
    assert [%{aggregates: aggregates}] = Ash.read!(query, opts)
    aggregates
  end

  describe "with attribute multitenancy" do
    setup do
      for sql <- [
            "CREATE TABLE aggregate_tenant_groups (id uuid PRIMARY KEY, name text)",
            "CREATE TABLE aggregate_tenant_orgs (id uuid PRIMARY KEY, name text, group_id uuid)",
            "CREATE TABLE aggregate_tenant_notes (id uuid PRIMARY KEY, org_id uuid NOT NULL, tenant_id text NOT NULL)"
          ] do
        Ecto.Adapters.SQL.query!(AshPostgres.TestRepo, sql, [])
      end

      group = Ash.create!(Group, %{name: "group"})

      # The notes of tenant "a" and tenant "b" belong to the same orgs:
      #
      #         tenant "a"  tenant "b"  every tenant
      # org1    1           2           3
      # org2    2           0           2
      for {name, tenants} <- [{"org1", ["a", "b", "b"]}, {"org2", ["a", "a"]}] do
        org = Ash.create!(Org, %{name: name, group_id: group.id})

        for tenant <- tenants do
          Ash.create!(Note, %{org_id: org.id, tenant_id: tenant}, tenant: tenant)
        end
      end

      :ok
    end

    test "the aggregate's field aggregate is read in the aggregate's tenant" do
      assert %{n: 3} =
               Group
               |> Ash.Query.aggregate(:n, :sum, :orgs, field: :notes_count, tenant: "a")
               |> aggregates()

      assert %{n: 2} =
               Group
               |> Ash.Query.aggregate(:n, :sum, :orgs, field: :notes_count, tenant: "b")
               |> aggregates()
    end

    test "a calculation that is the aggregate's field is read in the aggregate's tenant" do
      for field <- [:notes_calc, :inline_notes_calc] do
        assert %{n: 3} =
                 Group
                 |> Ash.Query.aggregate(:n, :sum, :orgs, field: field, tenant: "a")
                 |> aggregates()
      end
    end

    test "what the aggregate's filter refers to is read in the aggregate's tenant" do
      for filter <- [expr(notes_count == 1), expr(notes_calc == 1)] do
        assert %{n: 1} =
                 Group
                 |> Ash.Query.aggregate(:n, :count, :orgs, query: [filter: filter], tenant: "a")
                 |> aggregates()

        assert %{n: 0} =
                 Group
                 |> Ash.Query.aggregate(:n, :count, :orgs, query: [filter: filter], tenant: "b")
                 |> aggregates()
      end
    end

    test "what the aggregate's sort refers to is read in the aggregate's tenant" do
      for sort <- [:notes_count, :notes_calc] do
        assert %{n: "org2"} =
                 Group
                 |> Ash.Query.aggregate(:n, :first, :orgs,
                   field: :name,
                   query: [sort: [{sort, :desc}]],
                   tenant: "a"
                 )
                 |> aggregates()

        assert %{n: "org1"} =
                 Group
                 |> Ash.Query.aggregate(:n, :first, :orgs,
                   field: :name,
                   query: [sort: [{sort, :desc}]],
                   tenant: "b"
                 )
                 |> aggregates()
      end
    end

    test "two aggregates over the same relationship each keep their tenant" do
      assert %{a: 3, b: 2} =
               Group
               |> Ash.Query.aggregate(:a, :sum, :orgs, field: :notes_count, tenant: "a")
               |> Ash.Query.aggregate(:b, :sum, :orgs, field: :notes_count, tenant: "b")
               |> aggregates()
    end

    test "the aggregate's tenant is used when the read has another tenant" do
      for field <- [:notes_count, :notes_calc, :inline_notes_calc] do
        assert %{n: 3} =
                 Group
                 |> Ash.Query.aggregate(:n, :sum, :orgs, field: field, tenant: "a")
                 |> aggregates(tenant: "b")
      end

      for filter <- [expr(notes_count == 1), expr(notes_calc == 1)] do
        assert %{n: 1} =
                 Group
                 |> Ash.Query.aggregate(:n, :count, :orgs, query: [filter: filter], tenant: "a")
                 |> aggregates(tenant: "b")
      end

      for sort <- [:notes_count, :notes_calc] do
        assert %{n: "org2"} =
                 Group
                 |> Ash.Query.aggregate(:n, :first, :orgs,
                   field: :name,
                   query: [sort: [{sort, :desc}]],
                   tenant: "a"
                 )
                 |> aggregates(tenant: "b")
      end
    end
  end

  describe "with context multitenancy" do
    setup do
      [org1, org2] =
        for name <- ["org1", "org2"] do
          TenantOrg
          |> Ash.Changeset.for_create(:create, %{name: name}, authorize?: false)
          |> Ash.create!()
        end

      tenant1 = "org_#{org1.id}"
      tenant2 = "org_#{org2.id}"

      user =
        User
        |> Ash.Changeset.for_create(:create, %{name: "user", org_id: org1.id}, tenant: tenant1)
        |> Ash.create!()

      # One post in the schema of org1 and two in the schema of org2, all of the same user.
      [post | _] =
        for {name, tenant} <- [{"one", tenant1}, {"two", tenant2}, {"three", tenant2}] do
          Post
          |> Ash.Changeset.for_create(:create, %{name: name, user_id: user.id, org_id: org1.id},
            tenant: tenant
          )
          |> Ash.create!()
        end

      global_post =
        AshPostgres.Test.Post
        |> Ash.Changeset.for_create(:create, %{title: "global"})
        |> Ash.create!()

      NonMultitenantPostLink
      |> Ash.Changeset.for_create(:create, %{source_id: post.id, dest_id: global_post.id})
      |> Ash.create!()

      [
        users: Ash.Query.filter(User, id == ^user.id),
        orgs: Ash.Query.filter(TenantOrg, id == ^org1.id),
        tenant1: tenant1,
        tenant2: tenant2
      ]
    end

    test "the aggregate is read in its tenant", %{
      users: users,
      tenant1: tenant1,
      tenant2: tenant2
    } do
      assert %{n: 1} =
               users |> Ash.Query.aggregate(:n, :count, :posts, tenant: tenant1) |> aggregates()

      assert %{n: 2} =
               users |> Ash.Query.aggregate(:n, :count, :posts, tenant: tenant2) |> aggregates()
    end

    test "the aggregate's tenant is used when the read has another tenant", %{
      users: users,
      tenant1: tenant1,
      tenant2: tenant2
    } do
      assert %{n: 2} =
               users
               |> Ash.Query.aggregate(:n, :count, :posts, tenant: tenant2)
               |> aggregates(tenant: tenant1)
    end

    test "two aggregates over the same relationship each keep their tenant", %{
      users: users,
      tenant1: tenant1,
      tenant2: tenant2
    } do
      assert %{a: 1, b: 2} =
               users
               |> Ash.Query.aggregate(:a, :count, :posts, tenant: tenant1)
               |> Ash.Query.aggregate(:b, :count, :posts, tenant: tenant2)
               |> aggregates()
    end

    test "the aggregate's field aggregate is read in the aggregate's tenant", %{
      orgs: orgs,
      tenant1: tenant1
    } do
      assert %{n: 1} =
               orgs
               |> Ash.Query.aggregate(:n, :sum, :users, field: :count_visited, tenant: tenant1)
               |> aggregates()
    end

    test "what the aggregate's filter refers to is read in the aggregate's tenant", %{
      orgs: orgs,
      tenant1: tenant1
    } do
      assert %{n: 1} =
               orgs
               |> Ash.Query.aggregate(:n, :count, :users,
                 query: [filter: expr(count_visited == 1)],
                 tenant: tenant1
               )
               |> aggregates()
    end

    test "the aggregate's relationship path is read in the aggregate's tenant", %{
      orgs: orgs,
      tenant1: tenant1
    } do
      assert %{n: 1} =
               orgs
               |> Ash.Query.aggregate(:n, :count, [:users, :posts], tenant: tenant1)
               |> aggregates()
    end

    test "a first aggregate over a belongs_to is read in the aggregate's tenant", %{
      tenant1: tenant1,
      tenant2: tenant2
    } do
      assert %{n: "one"} =
               NonMultitenantPostLink
               |> Ash.Query.aggregate(:n, :first, :source, field: :name, tenant: tenant1)
               |> aggregates()

      assert %{n: nil} =
               NonMultitenantPostLink
               |> Ash.Query.aggregate(:n, :first, :source, field: :name, tenant: tenant2)
               |> aggregates()

      assert %{n: nil} =
               NonMultitenantPostLink
               |> Ash.Query.aggregate(:n, :first, :source, field: :name, tenant: tenant2)
               |> aggregates(tenant: tenant1)
    end
  end
end
