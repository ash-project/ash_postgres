# SPDX-FileCopyrightText: 2024 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.TemporalUpsertUnitTest do
  use ExUnit.Case, async: true

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(AshPostgres.TemporalUpsertUnitTest.KeyedRecord)
      resource(AshPostgres.TemporalUpsertUnitTest.ManagedTemporalOrg)
    end
  end

  defmodule KeyedRecord do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: AshPostgres.DataLayer

    postgres do
      table("temporal_unit_keyed")
      repo(AshPostgres.TemporalTestRepo)
    end

    temporal do
      strategy(:context)
      attribute(:valid_at)
    end

    attributes do
      attribute(:id, :integer, primary_key?: true, allow_nil?: false, public?: true)
      attribute(:email, :ci_string, public?: true)
      attribute(:amount, :decimal, public?: true)
      attribute(:recorded_on, :utc_datetime_usec, public?: true)
    end

    actions do
      defaults([:read, create: [:id, :email, :amount, :recorded_on]])
    end
  end

  defmodule ManagedTemporalOrg do
    @moduledoc false
    use Ash.Resource, domain: Domain, data_layer: AshPostgres.DataLayer

    postgres do
      table("temporal_unit_managed_orgs")
      repo(AshPostgres.TemporalTestRepo)

      manage_tenant do
        template(["temporal_org_", :slug])
        create?(true)
        update?(true)
      end
    end

    temporal do
      strategy(:context)
      attribute(:valid_at)
    end

    attributes do
      attribute(:id, :integer, primary_key?: true, allow_nil?: false, public?: true)
      attribute(:slug, :string, public?: true)
      attribute(:name, :string, public?: true)
    end

    actions do
      defaults([:read, create: [:id, :slug, :name]])
    end
  end

  defp bulk_changeset(resource, attrs, ref) do
    resource
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.Changeset.put_context(:bulk_create, %{ref: ref})
  end

  describe "tag_bulk_refs/4" do
    test "matches CiString, Decimal scale, and DateTime precision keys via Ash.Type.equal?" do
      ref_a = make_ref()
      ref_b = make_ref()

      cs_a =
        bulk_changeset(
          KeyedRecord,
          %{
            id: 1,
            email: Ash.CiString.new("alice@example.com"),
            amount: Decimal.new("10.0"),
            recorded_on: ~U[2026-01-01 00:00:00Z]
          },
          ref_a
        )

      cs_b =
        bulk_changeset(
          KeyedRecord,
          %{
            id: 2,
            email: Ash.CiString.new("bob@example.com"),
            amount: Decimal.new("20.5"),
            recorded_on: ~U[2026-02-01 12:30:00Z]
          },
          ref_b
        )

      returned_b = %KeyedRecord{
        id: 2,
        email: Ash.CiString.new("BOB@EXAMPLE.COM"),
        amount: Decimal.new("20.500"),
        recorded_on: ~U[2026-02-01 12:30:00.000000Z]
      }

      returned_a = %KeyedRecord{
        id: 1,
        email: Ash.CiString.new("Alice@Example.com"),
        amount: Decimal.new("10.00"),
        recorded_on: ~U[2026-01-01 00:00:00.000000Z]
      }

      tagged =
        AshPostgres.Temporal.tag_bulk_refs(
          [returned_b, returned_a],
          KeyedRecord,
          [cs_a, cs_b],
          [:email, :amount, :recorded_on]
        )

      assert Enum.map(tagged, &Ash.Resource.get_metadata(&1, :bulk_action_ref)) == [ref_b, ref_a]
    end
  end

  describe "filter_retried_changesets/4" do
    test "retains skipped changesets whose CiString, Decimal, or DateTime keys match via Ash.Type.equal?" do
      cs_a =
        bulk_changeset(
          KeyedRecord,
          %{
            id: 1,
            email: Ash.CiString.new("alice@example.com"),
            amount: Decimal.new("10.0"),
            recorded_on: ~U[2026-01-01 00:00:00Z]
          },
          make_ref()
        )

      cs_b =
        bulk_changeset(
          KeyedRecord,
          %{
            id: 2,
            email: Ash.CiString.new("bob@example.com"),
            amount: Decimal.new("20.5"),
            recorded_on: ~U[2026-02-01 12:30:00Z]
          },
          make_ref()
        )

      skipped = [
        %KeyedRecord{
          id: 1,
          email: Ash.CiString.new("ALICE@EXAMPLE.COM"),
          amount: Decimal.new("10.00"),
          recorded_on: ~U[2026-01-01 00:00:00.000000Z]
        }
      ]

      assert [retried] =
               AshPostgres.Temporal.filter_retried_changesets(
                 KeyedRecord,
                 [cs_a, cs_b],
                 skipped,
                 [:email, :amount, :recorded_on]
               )

      assert retried.attributes.id == 1
    end
  end

  describe "manage_tenant_update? guard on temporal bulk_create" do
    test "rejects temporal bulk upsert that modifies a manage_tenant template attribute" do
      cs =
        Ash.Changeset.for_create(ManagedTemporalOrg, :create, %{id: 1, slug: "acme", name: "Acme"})

      assert {:error, %Ash.Error.Changes.InvalidChanges{message: message}} =
               AshPostgres.DataLayer.bulk_create(ManagedTemporalOrg, [cs], %{
                 upsert?: true,
                 upsert_keys: [:id],
                 upsert_fields: [:slug, :name],
                 return_records?: true
               })

      assert message =~ "tenant template"
    end
  end
end
