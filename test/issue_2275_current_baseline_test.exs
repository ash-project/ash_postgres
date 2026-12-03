# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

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
      authorize_if(
        expr(
          exists(
            user_organisations,
            user_id == ^actor(:id) and role == "admin"
          )
        )
      )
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
    # Drop first so a failed test cannot leave the temporary table behind for
    # the next run.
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
             Ash.update(organization, %{name: "member update"},
               actor: member,
               authorize?: true
             )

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
