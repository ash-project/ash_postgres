# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.TenantScopedUpsertTest do
  @moduledoc """
  Regression test for https://github.com/ash-project/ash_postgres/issues/755.

  When a resource uses `:attribute` multitenancy and declares an identity with
  `all_tenants?: false`, the upsert `ON CONFLICT` clause must include the
  multitenancy attribute in the conflict target. The unique index in postgres
  is created on `(tenant_attribute, ...identity_keys)`, so omitting the
  tenant attribute produces an `ON CONFLICT` clause that does not match any
  unique constraint.

  Previously the tenant attribute was only included when the changeset had a
  tenant set (or the identity used `nils_distinct?: false`), which broke
  upserts on resources marked `global?: true` where the tenant attribute is
  supplied as a regular accepted attribute rather than via `set_tenant/2`.
  """

  use AshPostgres.RepoCase, async: false

  require Ash.Expr

  defmodule Domain do
    use Ash.Domain

    resources do
      allow_unregistered?(true)
    end
  end

  defmodule Record do
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("tenant_scoped_upsert_records")
      repo(AshPostgres.TestRepo)
    end

    attributes do
      uuid_primary_key(:id, writable?: true)
      attribute(:org_id, :uuid, public?: true, allow_nil?: false)
      attribute(:name, :string, public?: true, allow_nil?: false)
      attribute(:status, :string, public?: true)
    end

    identities do
      identity(:unique_name_per_org, [:name])
    end

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
      global?(true)
    end

    actions do
      default_accept(:*)
      defaults([:read, :destroy, create: :*, update: :*])

      create :import do
        accept([:org_id, :name, :status])
        change(set_attribute(:status, "activated"), where: [attribute_equals(:status, nil)])
        upsert?(true)
        upsert_identity(:unique_name_per_org)
        upsert_fields([:status])
      end
    end
  end

  defmodule AllTenantsRecord do
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("all_tenants_upsert_records")
      repo(AshPostgres.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:org_id, :uuid, public?: true, allow_nil?: false)
      attribute(:name, :string, public?: true, allow_nil?: false)
      attribute(:status, :string, public?: true)
    end

    identities do
      identity(:unique_name, [:name], all_tenants?: true)
    end

    multitenancy do
      strategy(:attribute)
      attribute(:org_id)
    end

    actions do
      defaults([:read])

      create :import do
        accept([:name, :status])
        upsert?(true)
        upsert_identity(:unique_name)
        upsert_fields([:status])
      end
    end
  end

  test "conditional bulk upsert does not return another tenant's skipped row" do
    AshPostgres.TestRepo.query!(
      "CREATE TABLE all_tenants_upsert_records (id uuid PRIMARY KEY, org_id uuid NOT NULL, name text NOT NULL UNIQUE, status text)"
    )

    [org1, org2] = [Ash.UUID.generate(), Ash.UUID.generate()]

    Ash.bulk_create!([%{name: "theirs", status: "done"}], AllTenantsRecord, :import, tenant: org1)
    Ash.bulk_create!([%{name: "ours", status: "done"}], AllTenantsRecord, :import, tenant: org2)

    %{records: records} =
      Ash.bulk_create!(
        [
          %{name: "theirs", status: "done"},
          %{name: "ours", status: "done"},
          %{name: "new", status: "done"}
        ],
        AllTenantsRecord,
        :import,
        tenant: org2,
        upsert_condition: Ash.Expr.expr(status != upsert_conflict(:status)),
        return_records?: true,
        return_skipped_upsert?: true,
        sorted?: true
      )

    assert Enum.map(records, &{&1.name, &1.org_id}) == [{"ours", org2}, {"new", org2}]
  end

  test "upsert respects all_tenants?: false on the identity without a tenant set" do
    org1 = Ash.UUID.generate()
    org2 = Ash.UUID.generate()

    %{id: id1, status: "activated"} =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org1, name: "alice"})
      |> Ash.create!()

    # Same name, different org — the unique index is on (org_id, name) so this
    # must NOT conflict and must insert a brand new row.
    %{id: id2, status: "activated"} =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org2, name: "alice"})
      |> Ash.create!()

    refute id1 == id2

    # Same name AND same org — this one MUST conflict and update the existing row.
    %{id: ^id1, status: "activated"} =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org1, name: "alice"})
      |> Ash.create!()
  end

  test "bulk upsert with global?: true attribute multitenancy returns records for every org" do
    org1 = Ash.UUID.generate()
    org2 = Ash.UUID.generate()

    %Ash.BulkResult{records: records, errors: []} =
      Ash.bulk_create!(
        [
          %{org_id: org1, name: "shared", status: "first"},
          %{org_id: org2, name: "shared", status: "second"}
        ],
        Record,
        :import,
        return_records?: true,
        return_errors?: true,
        sorted?: true
      )

    assert Enum.map(records, &{&1.org_id, &1.status}) == [
             {org1, "first"},
             {org2, "second"}
           ]
  end

  test "conditional bulk upsert with global?: true attribute multitenancy keeps org_id in correlation keys" do
    org1 = Ash.UUID.generate()
    org2 = Ash.UUID.generate()

    existing1 =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org1, name: "shared", status: "done"})
      |> Ash.create!()

    existing2 =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org2, name: "shared", status: "pending"})
      |> Ash.create!()

    %Ash.BulkResult{records: records, errors: []} =
      Ash.bulk_create!(
        [
          %{org_id: org1, name: "shared", status: "done"},
          %{org_id: org2, name: "shared", status: "done"}
        ],
        Record,
        :import,
        upsert_condition: Ash.Expr.expr(status != upsert_conflict(:status)),
        return_records?: true,
        return_errors?: true,
        sorted?: true
      )

    assert [%{id: id, org_id: ^org2, status: "done"}] = records
    assert id == existing2.id
    refute id == existing1.id
  end

  test "conditional bulk upsert with global?: true attribute multitenancy reloads each org's own skipped row" do
    org1 = Ash.UUID.generate()
    org2 = Ash.UUID.generate()

    existing1 =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org1, name: "shared", status: "done"})
      |> Ash.create!()

    existing2 =
      Record
      |> Ash.Changeset.for_create(:import, %{org_id: org2, name: "shared", status: "pending"})
      |> Ash.create!()

    %Ash.BulkResult{records: records, errors: []} =
      Ash.bulk_create!(
        [
          %{org_id: org1, name: "shared", status: "done"},
          %{org_id: org2, name: "shared", status: "done"}
        ],
        Record,
        :import,
        upsert_condition: Ash.Expr.expr(status != upsert_conflict(:status)),
        return_records?: true,
        return_skipped_upsert?: true,
        return_errors?: true,
        sorted?: true
      )

    assert [skipped1, updated2] = records
    assert skipped1.id == existing1.id
    assert skipped1.org_id == org1
    assert Ash.Resource.get_metadata(skipped1, :upsert_skipped) == true
    assert updated2.id == existing2.id
    assert updated2.org_id == org2
    assert updated2.status == "done"
    refute Ash.Resource.get_metadata(updated2, :upsert_skipped)
  end
end
