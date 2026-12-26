# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.MultitenancyTest do
  use AshPostgres.RepoCase, async: false

  require Ash.Expr
  require Ash.Query

  alias AshPostgres.MultitenancyTest.{
    CompositeKeyPost,
    NamedOrg,
    NonMultitenantPostMultitenantLink,
    Org,
    Post,
    TenantPostLink,
    User
  }

  alias AshPostgres.Test.Post, as: GlobalPost

  setup do
    org1 =
      Org
      |> Ash.Changeset.for_create(:create, %{name: "test1"}, authorize?: false)
      |> Ash.create!()

    org2 =
      Org
      |> Ash.Changeset.for_create(:create, %{name: "test2"}, authorize?: false)
      |> Ash.create!()

    [org1: org1, org2: org2]
  end

  defp tenant(org) do
    "org_#{org.id}"
  end

  test "listing tenants", %{org1: org1, org2: org2} do
    tenant_ids =
      [org1, org2]
      |> Enum.map(&tenant/1)
      |> Enum.sort()

    assert Enum.sort(AshPostgres.TestRepo.all_tenants()) == tenant_ids
  end

  test "rename_tenant raises rather than silently succeeding when the target schema exists" do
    repo = AshPostgres.TestRepo
    Ecto.Adapters.SQL.query!(repo, ~s(CREATE SCHEMA IF NOT EXISTS "ash_rename_src"))
    Ecto.Adapters.SQL.query!(repo, ~s(CREATE SCHEMA IF NOT EXISTS "ash_rename_dest"))

    # Renaming onto an existing schema is rejected by PostgreSQL; the caller must
    # see the failure so the surrounding transaction rolls back (not a false :ok).
    assert_raise Postgrex.Error, fn ->
      AshPostgres.MultiTenancy.rename_tenant(repo, "ash_rename_src", "ash_rename_dest")
    end
  end

  test "lateral joining attribute multitenancy to context multitenancy works", %{org1: org1} do
    Org
    |> Ash.Query.for_read(:read, %{}, tenant: org1)
    |> Ash.Query.load(posts: Ash.Query.limit(Post, 2))
    |> Ash.read!()
  end

  test "attribute multitenancy works", %{org1: %{id: org_id} = org1} do
    assert [%{id: ^org_id}] =
             Org
             |> Ash.Query.set_tenant(org1)
             |> Ash.read!()
  end

  test "loading a first aggregate over a belongs_to together with a calculation that uses it",
       %{org1: org1} do
    user =
      User
      |> Ash.Changeset.for_create(:create, %{name: "a", org_id: org1.id}, tenant: tenant(org1))
      |> Ash.create!()

    assert %{org_name: "test1", has_org_name?: true} =
             User
             |> Ash.Query.filter(id == ^user.id)
             |> Ash.Query.set_tenant(tenant(org1))
             |> Ash.Query.load([:org_name, :has_org_name?])
             |> Ash.read_one!()
  end

  test "joining to non multitenant through relationship works", %{org1: org1} do
    Post
    |> Ash.Query.filter(linked_non_multitenant_posts.title == "fred")
    |> Ash.Query.set_tenant("org_" <> org1.id)
    |> Ash.read!()
  end

  test "joining from non multitenant through relationship works", %{org1: org1} do
    GlobalPost
    |> Ash.Query.filter(linked_multitenant_posts.name == "fred")
    |> Ash.Query.set_tenant("org_" <> org1.id)
    |> Ash.read!()
  end

  test "attribute multitenancy works with authorization", %{org1: org1} do
    user =
      User
      |> Ash.Changeset.new()
      |> Ash.Changeset.manage_relationship(:org, org1, type: :append_and_remove)
      |> Ash.create!()

    assert [] =
             Org
             |> Ash.Query.set_tenant("org_" <> org1.id)
             |> Ash.Query.for_read(:has_policies, %{}, actor: user, authorize?: true)
             |> Ash.read!()
  end

  test "context multitenancy works with policies", %{org1: org1} do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foo"}, tenant: org1)
      |> Ash.create!()

    post
    |> Ash.Changeset.for_update(:update_with_policy, %{}, authorize?: true, tenant: org1)
    |> Ash.update!()
  end

  test "context multitenancy sets the tenant on exists() subqueries when destroying", %{
    org1: org1
  } do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foo"}, tenant: org1)
      |> Ash.create!()

    post
    |> Ash.Changeset.for_destroy(:destroy_with_exists, %{}, tenant: org1)
    |> Ash.destroy!()

    assert Post |> Ash.Query.set_tenant(org1) |> Ash.read!() == []
  end

  test "context multitenancy sets the tenant on exists() subqueries when updating", %{
    org1: org1
  } do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foo"}, tenant: org1)
      |> Ash.create!()

    assert %{name: "bar"} =
             post
             |> Ash.Changeset.for_update(:update_with_exists, %{name: "bar"}, tenant: org1)
             |> Ash.update!()
  end

  test "attribute multitenancy is set on creation" do
    uuid = Ash.UUID.generate()

    org =
      Org
      |> Ash.Changeset.for_create(:create, %{name: "test3"})
      |> Ash.Changeset.set_tenant("org_#{uuid}")
      |> Ash.create!()

    assert org.id == uuid
  end

  test "schema multitenancy works", %{org1: org1, org2: org2} do
    Post
    |> Ash.Changeset.for_create(:create, %{name: "foo"})
    |> Ash.Changeset.set_tenant(org1)
    |> Ash.create!()

    assert [_] = Post |> Ash.Query.set_tenant(org1) |> Ash.read!()
    assert [] = Post |> Ash.Query.set_tenant(org2) |> Ash.read!()
  end

  test "schema rename on update works", %{org1: org1} do
    new_uuid = Ash.UUID.generate()

    org1
    |> Ash.Changeset.for_update(:update, %{id: new_uuid})
    |> Ash.update!()

    new_tenant = "org_#{new_uuid}"

    assert {:ok, %{rows: [[^new_tenant]]}} =
             Ecto.Adapters.SQL.query(
               AshPostgres.TestRepo,
               """
               SELECT schema_name FROM information_schema.schemata WHERE schema_name = '#{new_tenant}';
               """
             )
  end

  test "composite key multitenancy works", %{org1: org1} do
    CompositeKeyPost
    |> Ash.Changeset.for_create(:create, %{title: "foo"})
    |> Ash.Changeset.manage_relationship(:org, org1, type: :append_and_remove)
    |> Ash.Changeset.set_tenant(org1)
    |> Ash.create!()

    assert [_] = CompositeKeyPost |> Ash.Query.set_tenant(org1) |> Ash.read!()
  end

  test "loading attribute multitenant resources from context multitenant resources works" do
    org =
      Org
      |> Ash.Changeset.new()
      |> Ash.create!()

    user =
      User
      |> Ash.Changeset.new()
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    assert Ash.load!(user, :org).org.id == org.id
  end

  test "loading context multitenant resources from attribute multitenant resources works" do
    org =
      Org
      |> Ash.Changeset.new()
      |> Ash.create!()

    user =
      User
      |> Ash.Changeset.for_create(:create, %{name: "a"}, tenant: "org_#{org.id}")
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    user2 =
      User
      |> Ash.Changeset.for_create(:create, %{name: "a"}, tenant: "org_#{org.id}")
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foobar"},
        authorize?: false,
        tenant: "org_#{org.id}"
      )
      |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
      |> Ash.create!()

    post_id = post.id

    assert [%{posts: [%{id: ^post_id}]}, _] =
             Ash.load!([user, user2], [posts: Ash.Query.limit(Post, 2)],
               tenant: "org_#{org.id}",
               authorize?: false
             )
  end

  test "loading context multitenant resources across a many-to-many with a limit works" do
    org =
      Org
      |> Ash.Changeset.new()
      |> Ash.create!()

    user =
      User
      |> Ash.Changeset.for_create(:create, %{name: "a"}, tenant: "org_#{org.id}")
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foobar"},
        authorize?: false,
        tenant: "org_#{org.id}"
      )
      |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
      |> Ash.create!()

    post2 =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foobar"},
        authorize?: false,
        tenant: "org_#{org.id}"
      )
      |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
      |> Ash.Changeset.manage_relationship(:linked_posts, post, type: :append_and_remove)
      |> Ash.create!()

    post_id = post.id

    assert [%{linked_posts: [%{id: ^post_id}]}, _] =
             Ash.load!([post2, post], [linked_posts: Ash.Query.limit(Post, 2)],
               tenant: "org_#{org.id}",
               authorize?: false
             )
  end

  test "loading non multitenant resource across a many_to_many works", %{org1: org1} do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{name: "foo"})
      |> Ash.Changeset.set_tenant(org1)
      |> Ash.create!()

    global_post =
      GlobalPost
      |> Ash.Changeset.for_create(:create, %{title: "fred"})
      |> Ash.create!()

    NonMultitenantPostMultitenantLink
    |> Ash.Changeset.for_create(:create, %{source_id: post.id, dest_id: global_post.id},
      tenant: org1
    )
    |> Ash.create!()

    post
    |> Ash.load!([:linked_non_multitenant_posts_through_multitenant_link], tenant: org1)
  end

  test "filtering across a many_to_many to a non multitenant resource through a multitenant join resource",
       %{org1: org1} do
    [linked, unlinked] =
      for name <- ["linked", "unlinked"] do
        Post
        |> Ash.Changeset.for_create(:create, %{name: name})
        |> Ash.Changeset.set_tenant(org1)
        |> Ash.create!()
      end

    global_post =
      GlobalPost
      |> Ash.Changeset.for_create(:create, %{title: "fred"})
      |> Ash.create!()

    NonMultitenantPostMultitenantLink
    |> Ash.Changeset.for_create(:create, %{source_id: linked.id, dest_id: global_post.id},
      tenant: org1
    )
    |> Ash.create!()

    linked_id = linked.id

    assert [%{id: ^linked_id}] =
             Post
             |> Ash.Query.filter(
               linked_non_multitenant_posts_through_multitenant_link.title == "fred"
             )
             |> Ash.read!(tenant: org1)

    refute unlinked.id == linked_id
  end

  test "loading across an attribute multitenant join resource only follows the tenant's links",
       %{org1: org1, org2: org2} do
    [source, linked, other] =
      for title <- ["source", "linked", "other"] do
        GlobalPost
        |> Ash.Changeset.for_create(:create, %{title: title})
        |> Ash.create!()
      end

    for {org, dest} <- [{org1, linked}, {org2, other}] do
      TenantPostLink
      |> Ash.Changeset.for_create(:create, %{source_id: source.id, dest_id: dest.id}, tenant: org)
      |> Ash.create!()
    end

    source =
      Ash.load!(source, [:tenant_linked_posts, :tenant_linked_posts_through], tenant: org1)

    assert Enum.map(source.tenant_linked_posts, & &1.title) == ["linked"]
    assert Enum.map(source.tenant_linked_posts_through, & &1.title) == ["linked"]
  end

  test "a skipped upsert returns the record in the caller's tenant", %{org1: org1, org2: org2} do
    [source, dest] =
      for title <- ["source", "dest"] do
        GlobalPost
        |> Ash.Changeset.for_create(:create, %{title: title})
        |> Ash.create!()
      end

    input = %{source_id: source.id, dest_id: dest.id}

    for org <- [org1, org2] do
      TenantPostLink
      |> Ash.Changeset.for_create(:create, input, tenant: org)
      |> Ash.create!()
    end

    upsert_opts = [
      upsert?: true,
      upsert_identity: :unique_link,
      upsert_fields: [:dest_id],
      upsert_condition: Ash.Expr.expr(false),
      return_skipped_upsert?: true,
      tenant: org1
    ]

    assert %Ash.BulkResult{records: [record]} =
             Ash.bulk_create(
               [input],
               TenantPostLink,
               :create,
               upsert_opts ++ [return_records?: true, return_errors?: true]
             )

    assert record.org_id == org1.id

    assert Ash.create!(TenantPostLink, input, upsert_opts).org_id == org1.id
  end

  test "an upsert on the primary key doesn't update or return a record in another tenant", %{
    org1: org1,
    org2: org2
  } do
    user = Ash.create!(User, %{name: "theirs"}, tenant: tenant(org2))

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Ash.create(User, %{id: user.id, name: "hello"}, upsert?: true, tenant: tenant(org1))

    for opts <- [
          [upsert_fields: [:name]],
          [upsert_fields: :replace_all],
          [upsert_fields: [:name], return_skipped_upsert?: true]
        ] do
      upsert_opts = [upsert?: true, tenant: tenant(org1)] ++ opts

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               Ash.create(User, %{id: user.id, name: "hello"}, upsert_opts)

      assert %Ash.BulkResult{records: []} =
               Ash.bulk_create(
                 [%{id: user.id, name: "hello"}],
                 User,
                 :create,
                 upsert_opts ++ [return_records?: true, return_errors?: true]
               )
    end

    assert %{name: "theirs", org_id: org_id} = Ash.get!(User, user.id, tenant: tenant(org2))
    assert org_id == org2.id

    assert %{name: "hello"} =
             Ash.create!(User, %{id: user.id, name: "hello"},
               upsert?: true,
               upsert_fields: [:name],
               tenant: tenant(org2)
             )
  end

  test "manage_relationship from context multitenant resource to attribute multitenant resource doesn't raise an error" do
    org = Org |> Ash.Changeset.new() |> Ash.create!()
    user = User |> Ash.Changeset.new() |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{}, tenant: org)
    |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
    |> Ash.create!()
  end

  test "loading attribute multitenant resources with limits from context multitenant resources works" do
    org =
      Org
      |> Ash.Changeset.new()
      |> Ash.create!()

    user =
      User
      |> Ash.Changeset.new()
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    assert Ash.load!(user, :org).org.id == org.id
  end

  test "loading context multitenant resources with limits from attribute multitenant resources works" do
    org =
      Org
      |> Ash.Changeset.new()
      |> Ash.create!()

    user1 =
      User
      |> Ash.Changeset.for_create(:create, %{name: "a"})
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    user2 =
      User
      |> Ash.Changeset.for_create(:create, %{name: "b"})
      |> Ash.Changeset.manage_relationship(:org, org, type: :append_and_remove)
      |> Ash.create!()

    user1_id = user1.id
    user2_id = user2.id

    assert [%{id: ^user1_id}, %{id: ^user2_id}] =
             Ash.load!(org, users: Ash.Query.sort(Ash.Query.limit(User, 10), :name)).users
  end

  test "unique constraints are properly scoped", %{org1: org1} do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{})
      |> Ash.Changeset.set_tenant(org1)
      |> Ash.create!()

    assert_raise Ash.Error.Invalid,
                 ~r/Invalid value provided for id: has already been taken/,
                 fn ->
                   Post
                   |> Ash.Changeset.for_create(:create, %{id: post.id})
                   |> Ash.Changeset.set_tenant(org1)
                   |> Ash.create!()
                 end
  end

  test "rejects characters other than alphanumericals, - and _ on tenant creation" do
    assert_raise(
      Ash.Error.Unknown,
      ~r/Tenant name must match ~r\/\\A\[a-zA-Z0-9_-]\+\\z\/, got:/,
      fn ->
        NamedOrg
        |> Ash.Changeset.for_create(:create, %{name: "🚫"})
        |> Ash.create!()
      end
    )
  end

  test "trims whitespace from tenant names on tenant creation" do
    org =
      NamedOrg
      |> Ash.Changeset.for_create(:create, %{name: "trimmed\n"})
      |> Ash.create!()

    assert %{rows: [["org_trimmed"]]} =
             AshPostgres.TestRepo.query!(
               "SELECT schema_name FROM information_schema.schemata WHERE schema_name = 'org_trimmed'"
             )

    org
    |> Ash.Changeset.for_update(:update, %{name: "toto1"})
    |> Ash.update!()
  end

  test "rejects characters other than alphanumericals, - and _ when renaming tenant" do
    org =
      NamedOrg
      |> Ash.Changeset.for_create(:create, %{name: "toto"})
      |> Ash.create!()

    assert_raise(
      Ash.Error.Unknown,
      ~r/Tenant name must match ~r\/\\A\[a-zA-Z0-9_-]\+\\z\/, got:/,
      fn ->
        org
        |> Ash.Changeset.for_update(:update, %{name: "🚫"})
        |> Ash.update!()
      end
    )
  end

  describe "context multitenancy prefix inheritance" do
    test "loading aggregates on context multitenant resources with relationships works", %{
      org1: org1
    } do
      user =
        User
        |> Ash.Changeset.for_create(:create, %{name: "a"}, tenant: tenant(org1))
        |> Ash.Changeset.manage_relationship(:org, org1, type: :append_and_remove)
        |> Ash.create!()

      _post =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "foobar"},
          authorize?: false,
          tenant: tenant(org1)
        )
        |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
        |> Ash.create!()

      # Load an aggregate that goes through a relationship path crossing multitenancy boundaries
      # This should properly inherit the prefix from the parent query
      assert [%{count_visited: 1}] =
               User
               |> Ash.Query.filter(id == ^user.id)
               |> Ash.Query.load(:count_visited)
               |> Ash.Query.set_tenant(tenant(org1))
               |> Ash.read!()
    end

    test "a distinct aggregate on a context-multitenant resource stays within the tenant schema",
         %{org1: org1} do
      tenant = tenant(org1)

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "keep"}, authorize?: false, tenant: tenant)
        |> Ash.create!()

      Post
      |> Ash.Changeset.for_create(:create, %{name: "keep"}, authorize?: false, tenant: tenant)
      |> Ash.Changeset.manage_relationship(:linked_posts, post, type: :append_and_remove)
      |> Ash.create!()

      # Filtering across a to-many relationship makes the aggregate query
      # `distinct`, which takes the branch that used to drop the tenant prefix.
      aggregate_query =
        Post
        |> Ash.Query.filter(linked_posts.name == "keep")
        |> Ash.Query.set_tenant(tenant)

      assert %{cnt: 1} =
               Post
               |> Ash.Query.set_tenant(tenant)
               |> Ash.aggregate!({:cnt, :count, query: aggregate_query},
                 tenant: tenant,
                 authorize?: false
               )
    end

    test "loading context multitenant relationship from attribute multitenant resource inherits prefix",
         %{org1: org1} do
      user =
        User
        |> Ash.Changeset.for_create(:create, %{name: "test_user"}, tenant: tenant(org1))
        |> Ash.Changeset.manage_relationship(:org, org1, type: :append_and_remove)
        |> Ash.create!()

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "test_post"},
          authorize?: false,
          tenant: tenant(org1)
        )
        |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
        |> Ash.create!()

      # Load posts from user - this crosses from attribute multitenancy to context multitenancy
      # The prefix should be properly set on the join query
      loaded_user = Ash.load!(user, :posts, tenant: tenant(org1))
      assert length(loaded_user.posts) == 1
      assert hd(loaded_user.posts).id == post.id
    end

    test "querying context multitenant resource and loading many_to_many properly inherits prefix",
         %{org1: org1} do
      post1 =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "post1"},
          authorize?: false,
          tenant: tenant(org1)
        )
        |> Ash.create!()

      post2 =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "post2"},
          authorize?: false,
          tenant: tenant(org1)
        )
        |> Ash.Changeset.manage_relationship(:linked_posts, [post1], type: :append_and_remove)
        |> Ash.create!()

      # Query with tenant set, load many_to_many relationship
      # The join through PostLink should inherit the prefix
      result =
        Post
        |> Ash.Query.filter(id == ^post2.id)
        |> Ash.Query.load(:linked_posts)
        |> Ash.Query.set_tenant(tenant(org1))
        |> Ash.read!()

      assert [%{linked_posts: [%{id: post1_id}]}] = result
      assert post1_id == post1.id
    end
  end

  describe "manage_tenant on upserts" do
    defmodule CreateOnlyTenantOrg do
      @moduledoc false
      use Ash.Resource,
        domain: AshPostgres.Test.MultitenancyTest.CreateOnlyTenantDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table "multitenant_orgs"
        repo(AshPostgres.TestRepo)

        manage_tenant do
          template(["org_", :id])
          create?(true)
          update?(false)
        end
      end

      attributes do
        uuid_primary_key(:id, writable?: true)
        attribute(:name, :string, public?: true)
      end

      actions do
        default_accept(:*)
        defaults([:create, :read, :update, :destroy])
      end
    end

    defmodule ManagedNameOrg do
      @moduledoc false
      use Ash.Resource,
        domain: AshPostgres.Test.MultitenancyTest.CreateOnlyTenantDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table "multitenant_orgs"
        repo(AshPostgres.TestRepo)

        manage_tenant do
          template(["org_", :name])
          create?(true)
          update?(true)
        end
      end

      attributes do
        uuid_primary_key(:id, writable?: true)
        attribute(:name, :string, public?: true)
      end

      actions do
        default_accept(:*)
        defaults([:create, :read, :update, :destroy])
      end
    end

    defmodule CreateOnlyTenantDomain do
      @moduledoc false
      use Ash.Domain

      resources do
        resource(CreateOnlyTenantOrg)
        resource(ManagedNameOrg)
      end
    end

    defp schema_exists?(schema_name) do
      %{rows: [[exists]]} =
        AshPostgres.TestRepo.query!(
          "SELECT EXISTS (SELECT 1 FROM information_schema.schemata WHERE schema_name = $1)",
          [schema_name]
        )

      exists
    end

    test "bulk upsert creates tenants only for newly inserted rows", %{org1: org1} do
      assert %Ash.BulkResult{status: :success, records: [updated, inserted]} =
               Ash.bulk_create(
                 [
                   %{id: org1.id, name: "updated_via_upsert"},
                   %{name: "inserted_via_upsert"}
                 ],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert updated.id == org1.id
      assert updated.name == "updated_via_upsert"
      assert Ash.Resource.get_metadata(updated, :upsert_action) == :update

      assert inserted.name == "inserted_via_upsert"
      assert Ash.Resource.get_metadata(inserted, :upsert_action) == :insert
      assert schema_exists?(tenant(inserted))

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{name: "in_new_tenant"},
          authorize?: false,
          tenant: tenant(inserted)
        )
        |> Ash.create!()

      assert post.name == "in_new_tenant"
    end

    test "conditional bulk upsert creates tenants only for newly inserted rows when other rows are skipped",
         %{org1: org1} do
      assert %Ash.BulkResult{status: :success, records: [skipped, inserted]} =
               Ash.bulk_create(
                 [
                   %{id: org1.id, name: "should_not_update"},
                   %{name: "inserted_in_conditional_upsert"}
                 ],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 upsert_condition: Ash.Expr.expr(name == "no_such_name"),
                 return_skipped_upsert?: true,
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert skipped.id == org1.id
      assert skipped.name == "test1"
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped) == true

      assert inserted.name == "inserted_in_conditional_upsert"
      assert Ash.Resource.get_metadata(inserted, :upsert_action) == :insert
      assert schema_exists?(tenant(inserted))
    end

    test "bulk upsert creates tenants when return_records?: false or action_select omits template fields",
         %{org1: org1} do
      new_id_1 = Ash.UUID.generate()

      assert %Ash.BulkResult{status: :success, records: nil} =
               Ash.bulk_create(
                 [
                   %{id: org1.id, name: "updated_without_return"},
                   %{id: new_id_1, name: "inserted_without_return"}
                 ],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 return_records?: false,
                 return_errors?: true,
                 authorize?: false
               )

      assert schema_exists?("org_#{new_id_1}")

      assert %{name: "updated_without_return"} =
               Ash.get!(Org, org1.id, tenant: org1, authorize?: false)

      new_id_2 = Ash.UUID.generate()

      assert %Ash.BulkResult{status: :success, records: [_, _]} =
               Ash.bulk_create(
                 [
                   %{id: org1.id, name: "updated_with_select"},
                   %{id: new_id_2, name: "inserted_with_select"}
                 ],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 select: [:name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert schema_exists?("org_#{new_id_2}")
    end

    test "single-row upsert creates tenant on insert and skips tenant creation on update" do
      created =
        Ash.create!(
          CreateOnlyTenantOrg,
          %{name: "single_created"},
          upsert?: true,
          upsert_fields: [:name]
        )

      assert Ash.Resource.get_metadata(created, :upsert_action) == :insert
      assert schema_exists?("org_#{created.id}")

      updated =
        Ash.create!(
          CreateOnlyTenantOrg,
          %{id: created.id, name: "single_updated"},
          upsert?: true,
          upsert_fields: [:name]
        )

      assert updated.id == created.id
      assert updated.name == "single_updated"
      assert Ash.Resource.get_metadata(updated, :upsert_action) == :update
    end

    test "bulk upsert creates tenant for newly inserted row when include_upsert_action? is false" do
      Application.put_env(:ash_postgres, :test_include_upsert_action?, false)
      on_exit(fn -> Application.delete_env(:ash_postgres, :test_include_upsert_action?) end)

      assert %Ash.BulkResult{status: :success, records: [inserted]} =
               Ash.bulk_create(
                 [%{name: "inserted_without_xmax"}],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      refute Map.has_key?(inserted.__metadata__, :upsert_action)
      assert schema_exists?(tenant(inserted))
    end

    test "create_tenant! is idempotent when tenant migrations already exist", %{org1: org1} do
      assert :ok == AshPostgres.MultiTenancy.create_tenant!(tenant(org1), AshPostgres.TestRepo)
      assert schema_exists?(tenant(org1))
    end

    test "bulk upsert updates existing manage_tenant row without failing when include_upsert_action? is false",
         %{org1: org1} do
      Application.put_env(:ash_postgres, :test_include_upsert_action?, false)
      on_exit(fn -> Application.delete_env(:ash_postgres, :test_include_upsert_action?) end)

      assert %Ash.BulkResult{status: :success, records: [updated, inserted]} =
               Ash.bulk_create(
                 [
                   %{id: org1.id, name: "updated_without_xmax"},
                   %{name: "inserted_without_xmax_mixed"}
                 ],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert updated.id == org1.id
      assert updated.name == "updated_without_xmax"
      assert schema_exists?(tenant(inserted))
    end

    test "bulk and single-row upserts reject modifying manage_tenant template attributes when update? is true",
         %{
           org1: org1
         } do
      created =
        Ash.create!(ManagedNameOrg, %{name: "slug_a"}, authorize?: false)

      assert schema_exists?("org_slug_a")

      # Updating a template field (:name) on conflict by :id would orphan org_slug_a.
      assert %Ash.BulkResult{status: :error, errors: errors} =
               Ash.bulk_create(
                 [%{id: created.id, name: "slug_b"}],
                 ManagedNameOrg,
                 :create,
                 upsert?: true,
                 upsert_fields: [:name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert Enum.any?(errors, fn err ->
               Exception.message(err) =~ "tenant template"
             end)

      # Single-row upsert enforces the same template guard.
      assert {:error, error} =
               Ash.create(
                 ManagedNameOrg,
                 %{id: created.id, name: "slug_c"},
                 upsert?: true,
                 authorize?: false
               )

      assert Exception.message(error) =~ "tenant template"

      # Explicitly listing a template field in upsert_fields is rejected even when it is a conflict key
      # (non-exact types like citext or nondeterministic collations can still mutate stored values).
      assert %Ash.BulkResult{status: :error, errors: key_errors} =
               Ash.bulk_create(
                 [%{id: org1.id, name: "explicit_id_rejected"}],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: [:id, :name],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert Enum.any?(key_errors, fn err ->
               Exception.message(err) =~ "tenant template"
             end)

      # `:replace_all` leaves out the conflict keys, so it doesn't touch the `:id` template field.
      assert %Ash.BulkResult{status: :success, records: [%{name: "replace_all_ok"}]} =
               Ash.bulk_create(
                 [%{id: org1.id, name: "replace_all_ok"}],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: :replace_all,
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      # Updating non-template fields via :replace_all_except or default single-row upsert succeeds.
      assert %Ash.BulkResult{status: :success, records: [updated]} =
               Ash.bulk_create(
                 [%{id: org1.id, name: "replace_except_ok"}],
                 Org,
                 :create,
                 upsert?: true,
                 upsert_fields: {:replace_all_except, [:id]},
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert updated.id == org1.id
      assert updated.name == "replace_except_ok"

      assert single_updated =
               Ash.create!(
                 Org,
                 %{id: org1.id, name: "single_row_ok"},
                 upsert?: true,
                 authorize?: false
               )

      assert single_updated.id == org1.id
      assert single_updated.name == "single_row_ok"

      # No-op upsert (upsert_fields: []) leaves template attributes untouched and succeeds.
      assert %Ash.BulkResult{status: :success, records: [noop]} =
               Ash.bulk_create(
                 [%{id: created.id, name: "slug_ignored"}],
                 ManagedNameOrg,
                 :create,
                 upsert?: true,
                 upsert_fields: [],
                 return_records?: true,
                 return_errors?: true,
                 authorize?: false
               )

      assert noop.id == created.id
      assert noop.name == "slug_a"
    end

    test "non-upsert bulk_create creates tenants even when return_records?: false" do
      new_id = Ash.UUID.generate()

      assert %Ash.BulkResult{status: :success, records: nil} =
               Ash.bulk_create(
                 [%{id: new_id, name: "plain_bulk_no_return"}],
                 Org,
                 :create,
                 return_records?: false,
                 return_errors?: true,
                 authorize?: false
               )

      assert schema_exists?("org_#{new_id}")
    end
  end
end
