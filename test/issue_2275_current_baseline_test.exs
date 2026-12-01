# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Issue2275CurrentBaselineTest.User do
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
    table("users")
    repo(AshPostgres.TestRepo)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation do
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

      forbid_unless(relates_to_actor_via([:user_organisation, :user]))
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
    table("orgs")
    repo(AshPostgres.TestRepo)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest.Domain do
  use Ash.Domain

  resources do
    resource(AshPostgres.Issue2275CurrentBaselineTest.User)
    resource(AshPostgres.Issue2275CurrentBaselineTest.UserOrganisation)
    resource(AshPostgres.Issue2275CurrentBaselineTest.Organization)
  end
end

defmodule AshPostgres.Issue2275CurrentBaselineTest do
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Issue2275CurrentBaselineTest.{Organization, User, UserOrganisation}

  test "reporter-shaped policy authorizes an atomic update" do
    AshPostgres.TestRepo.query!("""
    CREATE TABLE issue_2275_user_organisations (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      organization_id uuid NOT NULL,
      user_id uuid NOT NULL,
      role text NOT NULL,
      archived_at timestamp
    )
    """)

    organization = Ash.create!(Organization, %{name: "before"}, authorize?: false)
    user = Ash.create!(User, %{name: "admin"}, authorize?: false)

    Ash.create!(
      UserOrganisation,
      %{organization_id: organization.id, user_id: user.id, role: "admin"},
      authorize?: false
    )

    assert {:ok, %{name: "after"}} = Ash.update(organization, %{name: "after"}, actor: user)

    AshPostgres.TestRepo.query!("DROP TABLE IF EXISTS issue_2275_user_organisations")
  end
end
