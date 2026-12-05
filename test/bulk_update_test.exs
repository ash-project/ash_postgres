# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.BulkUpdateTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.{CSV, Post, Record}

  require Ash.Expr
  require Ash.Query

  test "bulk updates can run with nothing in the table" do
    Ash.bulk_update!(Post, :update, %{title: "new_title"})
  end

  test "bulk updates update everything pertaining to the query" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Ash.bulk_update!(Post, :update, %{},
      atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")}
    )

    posts = Ash.read!(Post)
    assert Enum.all?(posts, &String.ends_with?(&1.title, "_stuff"))
  end

  @tag :regression
  test "bulk updates can update maps with the join strategy" do
    Post
    |> Ash.Query.limit(1)
    |> Ash.Query.filter(exists(comments, title == parent(title)))
    |> Ash.bulk_update!(:update_metadata, %{metadata: %{1 => 2}})
  end

  test "bulk updates can set datetimes" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "fred"})
    |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "george"})
    |> Ash.create!()

    now = DateTime.utc_now()

    Ash.bulk_update!(Post, :update, %{datetime: now}, strategy: :atomic)

    posts = Ash.read!(Post)

    assert Enum.all?(posts, fn post ->
             DateTime.compare(post.datetime, now) == :eq
           end)

    assert Enum.all?(posts, fn post ->
             DateTime.diff(now, post.updated_at, :minute) < 1
           end)
  end

  test "a map can be given as input" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.bulk_update!(
      :update,
      %{list_of_stuff: [%{a: 1}]},
      return_records?: true,
      strategy: [:atomic]
    )
    |> Map.get(:records)
    |> Enum.map(& &1.list_of_stuff)
  end

  test "a map can be given as input on a regular update" do
    %{records: [post | _]} =
      Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create,
        return_records?: true
      )

    post
    |> Ash.Changeset.for_update(:update, %{list_of_stuff: [%{a: [:a, :b]}, %{a: [:c, :d]}]})
    |> Ash.update!()
  end

  test "bulk updates only apply to things that the query produces" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.Query.filter(title == "fred")
    |> Ash.bulk_update!(:update, %{}, atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")})

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george"]
  end

  test "bulk updates honor update action filters" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.bulk_update!(:update_only_freds, %{},
      return_errors?: true,
      atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")}
    )

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george"]
  end

  test "bulk updates honor update action filters when streaming" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.bulk_update!(:update_only_freds, %{},
      strategy: :stream,
      return_errors?: true,
      atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")}
    )

    posts =
      Post
      |> Ash.read!()

    fred =
      posts
      |> Enum.find(&(&1.title == "fred_stuff"))

    assert fred.created_at != fred.updated_at

    titles =
      posts
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george"]
  end

  test "errors in streaming bulk updates that would result in rollbacks are handled" do
    Ash.bulk_create!(
      [
        %{uniq_custom_one: "fred", uniq_custom_two: "weasley1"},
        %{uniq_custom_one: "fred", uniq_custom_two: "weasley2"}
      ],
      Post,
      :create,
      return_records?: true
    )

    assert %Ash.BulkResult{errors: [%Ash.Error.Invalid{}]} =
             Post
             |> Ash.bulk_update(:update, %{uniq_custom_two: "weasley"},
               strategy: :stream,
               return_errors?: true
             )
  end

  test "bulk updates can be limited" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.Query.limit(1)
    |> Ash.Query.sort(:title)
    |> Ash.bulk_update!(:dont_validate, %{},
      atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")},
      strategy: :atomic
    )

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george"]
  end

  test "a limited bulk update writes only the limited rows when its subquery is re-scanned" do
    AshPostgres.TestRepo.query!("ANALYZE posts")

    Ash.bulk_create!(Enum.map(~w(a b c d e), &%{title: &1}), Post, :create)

    assert %{records: [%{title: "a_stuff"}]} =
             Post
             |> Ash.Query.limit(1)
             |> Ash.Query.sort(:title)
             |> Ash.bulk_update!(:dont_validate, %{},
               atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")},
               strategy: :atomic,
               return_records?: true
             )

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["a_stuff", "b", "c", "d", "e"]
  end

  test "the query can join to related tables when necessary" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.Query.filter(author.first_name == "fred" or title == "fred")
    |> Ash.bulk_update!(:update, %{}, atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")})

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george"]
  end

  test "bulk updates can be done even on stream inputs" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    Post
    |> Ash.read!()
    |> Ash.bulk_update!(:update, %{},
      atomic_update: %{title: Ash.Expr.expr(title <> "_stuff")},
      return_records?: true,
      strategy: [:stream]
    )

    titles =
      Post
      |> Ash.read!()
      |> Enum.map(& &1.title)
      |> Enum.sort()

    assert titles == ["fred_stuff", "george_stuff"]
  end

  test "bulk updates that require initial data must use streaming" do
    Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

    assert_raise Ash.Error.Invalid, ~r/had no matching bulk strategy that could be used/, fn ->
      Post
      |> Ash.Query.for_read(:paginated, %{}, authorize?: true)
      |> Ash.bulk_update!(:requires_initial_data, %{},
        authorize?: true,
        allow_stream_with: :full_read,
        authorize_query?: false,
        return_errors?: true,
        return_records?: true
      )
    end
  end

  test "bulk updates return error for null value if allow_nil? false with strategy :stream" do
    Ash.bulk_create!([%{full_name: "foo"}], Record, :create)

    assert %Ash.BulkResult{
             error_count: 1,
             errors: [
               %Ash.Error.Invalid{errors: [%Ash.Error.Changes.Required{field: :full_name}]}
             ]
           } =
             Ash.bulk_update(Record, :update, %{full_name: ""},
               strategy: :stream,
               return_records?: true,
               return_errors?: true,
               authorize?: false
             )
  end

  test "bulk updates return error for null value if allow_nil? false with strategy :atomic" do
    Ash.bulk_create!([%{full_name: "foo"}], Record, :create)

    assert %Ash.BulkResult{
             error_count: 1,
             errors: [
               %Ash.Error.Invalid{errors: [%Ash.Error.Changes.Required{field: :full_name}]}
             ]
           } =
             Ash.bulk_update(Record, :update, %{full_name: ""},
               strategy: :atomic,
               return_records?: true,
               return_errors?: true,
               authorize?: false
             )
  end

  @tag :regression
  test "jsonb[] attribute with embedded Resource definition can be created and updated" do
    %{status: :success} =
      Ash.bulk_create!(
        [%{column_mapping_embedded: [%{column: 1, attribute: "foo"}]}],
        CSV,
        :create,
        return_records?: true,
        return_errors?: true
      )

    Ash.bulk_update!(CSV, :update, %{
      column_mapping_embedded: [%{column: 1, attribute: "foo"}],
      column_mapping_new_type: [%{column: 1, attribute: "foo"}]
    })
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.User do
  @moduledoc false
  use Ash.Resource,
    domain: AshPostgres.Issue2275CurrentBaselineTest.Domain,
    data_layer: AshPostgres.DataLayer

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    default_accept(:*)
    defaults([:create, :read, :update, :destroy])
  end

  postgres do
    table("issue_2275_users")
    repo(AshPostgres.TestRepo)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation do
  @moduledoc false
  use Ash.Resource,
    domain: AshPostgres.Issue2275CurrentBaselineTest.Domain,
    data_layer: AshPostgres.DataLayer

  attributes do
    uuid_primary_key(:id)
    attribute(:organization_id, :uuid, allow_nil?: false, public?: true)
    attribute(:user_id, :uuid, allow_nil?: false, public?: true)
    attribute(:role, :string, allow_nil?: false, public?: true)
    attribute(:archived_at, :utc_datetime_usec, public?: true)
  end

  actions do
    default_accept(:*)
    defaults([:create, :read, :update, :destroy])
  end

  relationships do
    belongs_to(:user, AshPostgres.Issue2275CurrentBaselineTest.User,
      define_attribute?: false,
      source_attribute: :user_id
    )
  end

  resource do
    base_filter(expr(is_nil(archived_at)))
  end

  postgres do
    table("issue_2275_user_organisations")
    repo(AshPostgres.TestRepo)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.Organization do
  @moduledoc false
  use Ash.Resource,
    domain: AshPostgres.Issue2275CurrentBaselineTest.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, public?: true)
  end

  actions do
    default_accept(:*)
    defaults([:create, :read, :update, :destroy])

    update :update_related do
      accept([:name])
    end
  end

  policies do
    policy action(:update) do
      authorize_if(expr(exists(user_organisations, user_id == ^actor(:id) and role == "admin")))
    end

    policy action(:update_related) do
      forbid_unless(relates_to_actor_via([:user_organisation, :user]))
      authorize_if(always())
    end
  end

  relationships do
    has_many(:user_organisations, AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation,
      source_attribute: :id,
      destination_attribute: :organization_id
    )

    has_one(:user_organisation, AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation,
      source_attribute: :id,
      destination_attribute: :organization_id
    )
  end

  postgres do
    table("issue_2275_organizations")
    repo(AshPostgres.TestRepo)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.Domain do
  @moduledoc false
  use Ash.Domain

  resources do
    resource(AshPostgres.Issue2275CurrentBaselineTest.User)
    resource(AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation)
    resource(AshPostgres.Issue2275CurrentBaselineTest.Organization)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest do
  # Baseline: passing means the reported policy/update error did not occur.
  @moduledoc false
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Issue2275CurrentBaselineTest.{Organization, User, UserOrganisation}

  setup do
    AshPostgres.TestRepo.query!("DROP TABLE IF EXISTS issue_2275_user_organisations")
    AshPostgres.TestRepo.query!("DROP TABLE IF EXISTS issue_2275_users")
    AshPostgres.TestRepo.query!("DROP TABLE IF EXISTS issue_2275_organizations")

    AshPostgres.TestRepo.query!("""
    CREATE TABLE issue_2275_users (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name text
    )
    """)

    AshPostgres.TestRepo.query!("""
    CREATE TABLE issue_2275_organizations (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      name text
    )
    """)

    AshPostgres.TestRepo.query!("""
    CREATE TABLE issue_2275_user_organisations (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      organization_id uuid NOT NULL,
      user_id uuid NOT NULL,
      role text NOT NULL,
      archived_at timestamp
    )
    """)

    :ok
  end

  test "reporter-shaped exists policy authorizes an atomic update" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    user = Ash.create!(User, %{name: "admin"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: user.id, role: "admin"},
      authorize?: false
    )

    assert {:ok, %{name: "after"}} =
             Ash.update(organization, %{name: "after"}, actor: user, authorize?: true)
  end

  test "exists policy rejects a non-admin and an archived admin" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    member = Ash.create!(User, %{name: "member"}, authorize?: false)
    archived_admin = Ash.create!(User, %{name: "archived admin"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: member.id, role: "member"},
      authorize?: false
    )

    Ash.create!(
      UserOrganisation,
      %{
        organization_id: organization.id,
        user_id: archived_admin.id,
        role: "admin",
        archived_at: DateTime.utc_now()
      },
      authorize?: false
    )

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(organization, %{name: "member update"}, actor: member, authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(organization, %{name: "archived update"},
               actor: archived_admin,
               authorize?: true
             )
  end

  test "relates_to_actor_via policy authorizes an active relationship" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    user = Ash.create!(User, %{name: "related user"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: user.id, role: "member"},
      authorize?: false
    )

    assert {:ok, %{name: "after"}} =
             Ash.update(organization, %{name: "after"},
               action: :update_related,
               actor: user,
               authorize?: true
             )
  end

  test "relates_to_actor_via policy rejects an outsider and an archived relationship" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    outsider = Ash.create!(User, %{name: "outsider"}, authorize?: false)
    archived_user = Ash.create!(User, %{name: "archived user"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{
        organization_id: organization.id,
        user_id: archived_user.id,
        role: "member",
        archived_at: DateTime.utc_now()
      },
      authorize?: false
    )

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(organization, %{name: "outsider update"},
               action: :update_related,
               actor: outsider,
               authorize?: true
             )

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.update(organization, %{name: "archived update"},
               action: :update_related,
               actor: archived_user,
               authorize?: true
             )
  end

  test "exists policy authorizes an atomic bulk update" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    user = Ash.create!(User, %{name: "admin"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: user.id, role: "admin"},
      authorize?: false
    )

    assert %Ash.BulkResult{status: :success, records: [%Organization{name: "after"}]} =
             Ash.bulk_update([organization], :update, %{name: "after"},
               actor: user,
               authorize?: true,
               strategy: :atomic,
               return_records?: true,
               return_errors?: true
             )

    assert [["after"]] =
             AshPostgres.TestRepo.query!(
               "SELECT name FROM issue_2275_organizations WHERE id = $1",
               [Ecto.UUID.dump!(organization.id)]
             ).rows
  end

  test "exists policy filters an unauthorized atomic bulk update" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    member = Ash.create!(User, %{name: "member"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: member.id, role: "member"},
      authorize?: false
    )

    assert %Ash.BulkResult{status: :success, records: []} =
             Ash.bulk_update([organization], :update, %{name: "should not update"},
               actor: member,
               authorize?: true,
               strategy: :atomic,
               return_records?: true,
               return_errors?: true
             )

    assert [["before"]] =
             AshPostgres.TestRepo.query!(
               "SELECT name FROM issue_2275_organizations WHERE id = $1",
               [Ecto.UUID.dump!(organization.id)]
             ).rows
  end

  test "relates_to_actor_via policy authorizes an atomic bulk update" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    user = Ash.create!(User, %{name: "related user"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: user.id, role: "member"},
      authorize?: false
    )

    assert %Ash.BulkResult{status: :success, records: [%Organization{name: "after"}]} =
             Ash.bulk_update([organization], :update_related, %{name: "after"},
               actor: user,
               authorize?: true,
               strategy: :atomic,
               return_records?: true,
               return_errors?: true
             )

    assert [["after"]] =
             AshPostgres.TestRepo.query!(
               "SELECT name FROM issue_2275_organizations WHERE id = $1",
               [Ecto.UUID.dump!(organization.id)]
             ).rows
  end

  test "relates_to_actor_via policy filters an unauthorized atomic bulk update" do
    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    outsider = Ash.create!(User, %{name: "outsider"}, authorize?: false)

    assert %Ash.BulkResult{status: :success, records: []} =
             Ash.bulk_update([organization], :update_related, %{name: "should not update"},
               actor: outsider,
               authorize?: true,
               strategy: :atomic,
               return_records?: true,
               return_errors?: true
             )

    assert [["before"]] =
             AshPostgres.TestRepo.query!(
               "SELECT name FROM issue_2275_organizations WHERE id = $1",
               [Ecto.UUID.dump!(organization.id)]
             ).rows
  end
end
