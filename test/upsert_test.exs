# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Test.UpsertTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.Post

  require Ash.Expr

  defmodule Domain do
    @moduledoc false
    use Ash.Domain

    resources do
      allow_unregistered?(true)
    end
  end

  # Deliberately kept out of the configured domains (and so out of
  # `test_priv/test_repo/migrations`): its unique index needs `NULLS NOT DISTINCT`,
  # which PostgreSQL 14 can't parse. The test creates the table itself.
  defmodule NullableIdentityRecord do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("nullable_identity_records")
      repo(AshPostgres.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:uniq_one, :string, public?: true)
      attribute(:uniq_two, :string, public?: true)
      attribute(:price, :integer, public?: true)
    end

    identities do
      # `nils_distinct?: false` matches the `NULLS NOT DISTINCT` index, so two
      # nil `uniq_two` values conflict: the upsert's conflict target is resolved
      # by Postgres against that index.
      identity(:uniq_one_and_two, [:uniq_one, :uniq_two]) do
        nils_distinct?(false)
      end
    end

    actions do
      default_accept(:*)
      defaults([:read, create: :*])
    end
  end

  # Backed by a view (created by the test) over a table. Views have no `xmax` system column,
  # so `view? true` drops the `:upsert_action` metadata.
  defmodule ViewRecord do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("upsert_view_records_view")
      repo(AshPostgres.TestRepo)
      view?(true)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:key, :string, public?: true, allow_nil?: false)
      attribute(:price, :integer, public?: true)
    end

    identities do
      identity(:unique_key, [:key])
    end

    actions do
      default_accept(:*)
      defaults([:read, create: :*])
    end
  end

  # The same view without `view? true`, to check the error it produces.
  defmodule UntrackedViewRecord do
    @moduledoc false
    use Ash.Resource,
      domain: Domain,
      data_layer: AshPostgres.DataLayer

    postgres do
      table("upsert_view_records_view")
      repo(AshPostgres.TestRepo)
      migrate?(false)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:key, :string, public?: true, allow_nil?: false)
      attribute(:price, :integer, public?: true)
    end

    identities do
      identity(:unique_key, [:key])
    end

    actions do
      default_accept(:*)
      defaults([:read, create: :*])
    end
  end

  describe "upserting into a view" do
    setup do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE upsert_view_records (
        id uuid PRIMARY KEY,
        key text NOT NULL UNIQUE,
        price integer
      )
      """)

      AshPostgres.TestRepo.query!(
        "CREATE VIEW upsert_view_records_view AS SELECT id, key, price FROM upsert_view_records"
      )

      :ok
    end

    test "works with `view? true`, without `:upsert_action` metadata" do
      inserted =
        ViewRecord
        |> Ash.Changeset.for_create(:create, %{key: "a", price: 1})
        |> Ash.create!(upsert?: true, upsert_identity: :unique_key)

      assert inserted.price == 1
      refute Ash.Resource.get_metadata(inserted, :upsert_action)

      updated =
        ViewRecord
        |> Ash.Changeset.for_create(:create, %{key: "a", price: 2})
        |> Ash.create!(upsert?: true, upsert_identity: :unique_key)

      assert updated.id == inserted.id
      assert updated.price == 2
      refute Ash.Resource.get_metadata(updated, :upsert_action)

      assert [%{price: 2}] = Ash.read!(ViewRecord)

      assert %Ash.BulkResult{records: [%{price: 3}]} =
               Ash.bulk_create!([%{key: "a", price: 3}], ViewRecord, :create,
                 upsert?: true,
                 upsert_identity: :unique_key,
                 upsert_fields: [:price],
                 return_records?: true
               )
    end

    test "explains the missing `xmax` column when `view?` is not set" do
      error =
        assert_raise Ash.Error.Unknown, ~r/view\? true/, fn ->
          UntrackedViewRecord
          |> Ash.Changeset.for_create(:create, %{key: "a", price: 1})
          |> Ash.create!(upsert?: true, upsert_identity: :unique_key)
        end

      assert Exception.message(error) =~ "include_upsert_action?"
      assert Exception.message(error) =~ "AshPostgres.TestRepo"
    end
  end

  test "empty upserts" do
    id = Ash.UUID.generate()

    new_post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!()

    assert new_post.id == id
    assert new_post.created_at == new_post.updated_at

    updated_post =
      Post
      |> Ash.Changeset.for_create(
        :create,
        %{
          id: id,
          title: "title2"
        },
        upsert?: true,
        upsert_fields: [],
        return_skipped_upsert?: true
      )
      |> Ash.create!()

    assert updated_post.id == id
    assert updated_post.updated_at == new_post.updated_at
  end

  # `NULLS NOT DISTINCT` (which is what makes two nil keys conflict at all)
  # requires PostgreSQL 15+.
  @tag :postgres_15
  test "returns a skipped upsert whose identity contains nil" do
    AshPostgres.TestRepo.query!("""
    CREATE TABLE nullable_identity_records (
      id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
      uniq_one text,
      uniq_two text,
      price bigint
    )
    """)

    AshPostgres.TestRepo.query!("""
    CREATE UNIQUE INDEX nullable_identity_records_uniq_one_and_two_index
    ON nullable_identity_records (uniq_one, uniq_two) NULLS NOT DISTINCT
    """)

    original =
      NullableIdentityRecord
      |> Ash.Changeset.for_create(:create, %{
        uniq_one: "one",
        uniq_two: nil,
        price: 10
      })
      |> Ash.create!()

    skipped =
      NullableIdentityRecord
      |> Ash.Changeset.for_create(
        :create,
        %{uniq_one: "one", uniq_two: nil, price: 20},
        upsert?: true,
        upsert_identity: :uniq_one_and_two,
        upsert_fields: [:price],
        upsert_condition: Ash.Expr.expr(false),
        return_skipped_upsert?: true
      )
      |> Ash.create!()

    assert skipped.id == original.id
    assert skipped.price == 10
    assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
  end

  test "upserting results in the same created_at timestamp, but a new updated_at timestamp" do
    id = Ash.UUID.generate()

    new_post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!(upsert?: true)

    assert new_post.id == id
    assert new_post.created_at == new_post.updated_at

    updated_post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!(upsert?: true)

    assert updated_post.id == id
    assert updated_post.created_at == new_post.created_at
    assert updated_post.created_at != updated_post.updated_at
  end

  test "upserting a field with a default sets to the new value" do
    id = Ash.UUID.generate()

    new_post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!(upsert?: true)

    assert new_post.id == id
    assert new_post.created_at == new_post.updated_at

    updated_post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2",
        decimal: Decimal.new(5)
      })
      |> Ash.create!(upsert?: true)

    assert updated_post.id == id
    assert Decimal.equal?(updated_post.decimal, Decimal.new(5))
  end

  test "upsert with touch_update_defaults? false does not update updated_at" do
    id = Ash.UUID.generate()
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    Post
    |> Ash.Changeset.for_create(:create, %{
      id: id,
      title: "title",
      updated_at: past
    })
    |> Ash.create!()

    assert [%{updated_at: backdated}] = Ash.read!(Post)
    assert DateTime.compare(backdated, past) == :eq

    upserted =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!(upsert?: true, touch_update_defaults?: false)

    assert DateTime.compare(upserted.updated_at, past) == :eq
  end

  test "upsert with empty upsert_fields does not update updated_at" do
    id = Ash.UUID.generate()
    past = DateTime.add(DateTime.utc_now(), -60, :second)

    Post
    |> Ash.Changeset.for_create(:create, %{
      id: id,
      title: "title",
      updated_at: past
    })
    |> Ash.create!()

    assert [%{updated_at: backdated}] = Ash.read!(Post)
    assert DateTime.compare(backdated, past) == :eq

    upserted =
      Post
      |> Ash.Changeset.for_create(:create, %{
        id: id,
        title: "title2"
      })
      |> Ash.create!(upsert?: true, upsert_fields: [])

    assert DateTime.compare(upserted.updated_at, past) == :eq
  end

  describe "upserts that only change atomics on conflict" do
    setup do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "title", price: 1})
        |> Ash.Changeset.force_change_attribute(:updated_at, ~U[2000-01-01 00:00:00.000000Z])
        |> Ash.create!()

      %{post: post}
    end

    defp atomic_only_upsert(post, opts) do
      Post
      |> Ash.Changeset.for_create(:create, %{id: post.id, title: "ignored"},
        upsert?: true,
        upsert_fields: []
      )
      |> Ash.Changeset.atomic_update(:price, Ash.Expr.expr(price + 1))
      |> Ash.create!(opts)
    end

    test "refresh update defaults", %{post: post} do
      upserted = atomic_only_upsert(post, [])

      assert upserted.id == post.id
      assert upserted.title == "title"
      assert upserted.price == 2
      assert DateTime.after?(upserted.updated_at, post.updated_at)
    end

    test "leave update defaults alone with touch_update_defaults? false", %{post: post} do
      upserted = atomic_only_upsert(post, touch_update_defaults?: false)

      assert upserted.id == post.id
      assert upserted.price == 2
      assert upserted.updated_at == post.updated_at
    end
  end

  describe "upsert_action metadata" do
    # Derived from `RETURNING (xmax = 0)` on the `INSERT ... ON CONFLICT` statement.
    test "a created record is tagged :insert and an updated record is tagged :update" do
      id = Ash.UUID.generate()

      created =
        Post
        |> Ash.Changeset.for_create(:create, %{id: id, title: "title"})
        |> Ash.create!(upsert?: true)

      assert Ash.Resource.get_metadata(created, :upsert_action) == :insert

      updated =
        Post
        |> Ash.Changeset.for_create(:create, %{id: id, title: "title2"})
        |> Ash.create!(upsert?: true)

      assert Ash.Resource.get_metadata(updated, :upsert_action) == :update
    end

    test "bulk upserts tag each record according to its action" do
      existing_id = Ash.UUID.generate()
      new_id = Ash.UUID.generate()

      Post
      |> Ash.Changeset.for_create(:create, %{id: existing_id, title: "existing"})
      |> Ash.create!()

      %Ash.BulkResult{records: records} =
        Ash.bulk_create!(
          [
            %{id: existing_id, title: "updated"},
            %{id: new_id, title: "brand new"}
          ],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title],
          return_records?: true
        )

      actions =
        Map.new(records, fn record ->
          {record.id, Ash.Resource.get_metadata(record, :upsert_action)}
        end)

      assert actions[existing_id] == :update
      assert actions[new_id] == :insert
    end
  end

  describe "upsert_action metadata disabled by the repo" do
    setup do
      Application.put_env(:ash_postgres, :test_include_upsert_action?, false)
      on_exit(fn -> Application.delete_env(:ash_postgres, :test_include_upsert_action?) end)

      parent = self()
      handler = "upsert-sql-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ash_postgres, :test_repo, :query],
        fn _, _, %{query: query}, _ ->
          if String.starts_with?(query, "INSERT") && String.contains?(query, "ON CONFLICT") do
            send(parent, {:upsert_sql, query})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)
    end

    test "single upserts return inserted and updated records without reading xmax" do
      id = Ash.UUID.generate()

      for title <- ["inserted", "updated"] do
        record =
          Post
          |> Ash.Changeset.for_create(:create, %{id: id, title: title})
          |> Ash.create!(upsert?: true)

        assert record.id == id
        assert record.title == title
        refute Map.has_key?(record.__metadata__, :upsert_action)

        assert_received {:upsert_sql, sql}
        assert sql =~ "ON CONFLICT"
        assert sql =~ "DO UPDATE SET"
        assert sql =~ "RETURNING"
        refute sql =~ "xmax"
      end

      assert Ash.get!(Post, id).title == "updated"
    end

    test "bulk upserts return both inserted and updated records without action metadata" do
      existing = Post |> Ash.Changeset.for_create(:create, %{title: "existing"}) |> Ash.create!()
      new_id = Ash.UUID.generate()

      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create!(
                 [%{id: existing.id, title: "updated"}, %{id: new_id, title: "inserted"}],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_fields: [:title],
                 return_records?: true
               )

      assert Map.new(records, &{&1.id, &1.title}) ==
               %{existing.id => "updated", new_id => "inserted"}

      for record <- records, do: refute(Map.has_key?(record.__metadata__, :upsert_action))

      assert_received {:upsert_sql, sql}
      refute sql =~ "xmax"
    end

    test "selected fields are still returned" do
      record =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "selected", price: 10})
        |> Ash.Changeset.select([:id, :title])
        |> Ash.create!(upsert?: true)

      assert record.id
      assert record.title == "selected"
      assert %Ash.NotLoaded{} = record.price
      refute Map.has_key?(record.__metadata__, :upsert_action)
    end

    test "skipped upserts retain their skipped metadata" do
      original =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "original", price: 10})
        |> Ash.create!()

      skipped =
        Post
        |> Ash.Changeset.for_create(:create, %{id: original.id, title: "skipped", price: 10},
          upsert_condition: Ash.Expr.expr(price != upsert_conflict(:price))
        )
        |> Ash.create!(
          upsert?: true,
          upsert_fields: [:title],
          return_skipped_upsert?: true
        )

      assert skipped.id == original.id
      assert skipped.title == "original"
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      refute Map.has_key?(skipped.__metadata__, :upsert_action)
    end

    test "bulk upserts can omit returned records" do
      id = Ash.UUID.generate()

      for title <- ["inserted", "updated"] do
        assert %Ash.BulkResult{status: :success, records: nil} =
                 Ash.bulk_create!([%{id: id, title: title}], Post, :create,
                   upsert?: true,
                   upsert_fields: [:title],
                   return_records?: false
                 )

        assert_received {:upsert_sql, sql}
        refute sql =~ "RETURNING"
        refute sql =~ "xmax"
      end

      assert Ash.get!(Post, id).title == "updated"
    end
  end

  # Upserts render their own `INSERT ... ON CONFLICT` statement (see `AshPostgres.Upsert`), so
  # these pin down the details `repo.insert_all/3` would otherwise have handled.
  describe "INSERT ... ON CONFLICT rendering" do
    test "rows omitting an attribute get the column default, and array values stay intact" do
      %Ash.BulkResult{records: records} =
        Ash.bulk_create!(
          [
            %{title: "with", price: 10, list_of_stuff: [%{"a" => 1}, %{"b" => 2}]},
            %{title: "without"}
          ],
          Post,
          :create,
          upsert?: true,
          upsert_fields: [:title],
          return_records?: true
        )

      by_title = Map.new(records, &{&1.title, &1})

      assert by_title["with"].price == 10
      assert by_title["with"].list_of_stuff == [%{"a" => 1}, %{"b" => 2}]
      assert is_nil(by_title["without"].price)
      assert is_nil(by_title["without"].list_of_stuff)
    end

    test "atomic insert values are rendered as subqueries alongside plain values" do
      id = Ash.UUID.generate()

      created =
        Post
        |> Ash.Changeset.for_create(:create_with_atomic_set, %{id: id, title: "title"})
        |> Ash.create!(upsert?: true)

      assert created.score == 100
      assert Ash.Resource.get_metadata(created, :upsert_action) == :insert

      updated =
        Post
        |> Ash.Changeset.for_create(:create_with_atomic_set, %{id: id, title: "title2"})
        |> Ash.create!(upsert?: true, upsert_fields: [:title])

      assert updated.id == id
      assert updated.title == "title2"
      assert updated.score == 100
      assert Ash.Resource.get_metadata(updated, :upsert_action) == :update
    end

    test "an upsert with a condition renders it as the DO UPDATE WHERE clause" do
      id = Ash.UUID.generate()

      Post
      |> Ash.Changeset.for_create(:create, %{id: id, title: "title", price: 10})
      |> Ash.create!()

      # Condition false: the row is left alone and nothing is returned for it.
      %Ash.BulkResult{records: []} =
        Ash.bulk_create!([%{id: id, title: "skipped", price: 10}], Post, :create,
          upsert?: true,
          upsert_fields: [:title],
          upsert_condition: Ash.Expr.expr(price != upsert_conflict(:price)),
          return_records?: true
        )

      # Condition true: the row is updated and tagged as such.
      %Ash.BulkResult{records: [updated]} =
        Ash.bulk_create!([%{id: id, title: "updated", price: 20}], Post, :create,
          upsert?: true,
          upsert_fields: [:title, :price],
          upsert_condition: Ash.Expr.expr(price != upsert_conflict(:price)),
          return_records?: true
        )

      assert updated.title == "updated"
      assert updated.price == 20
      assert Ash.Resource.get_metadata(updated, :upsert_action) == :update
    end
  end

  test "DataLayer.upsert/4 falls back to the resource primary key when keys is nil" do
    id = Ash.UUID.generate()

    changeset =
      Post
      |> Ash.Changeset.for_create(:create, %{id: id, title: "initial"})
      |> Map.put(:action_select, [:id, :title])

    assert {:ok, inserted} = AshPostgres.DataLayer.upsert(Post, changeset, nil, nil)
    assert inserted.id == id
    assert inserted.title == "initial"

    update_changeset =
      Post
      |> Ash.Changeset.for_create(:create, %{id: id, title: "updated"})
      |> Map.put(:action_select, [:id, :title])

    assert {:ok, updated} = AshPostgres.DataLayer.upsert(Post, update_changeset, nil, nil)
    assert updated.id == id
    assert updated.title == "updated"
  end

  describe "single-row skipped upsert reload key handling" do
    defmodule SingleUpsertDomain do
      use Ash.Domain

      resources do
        allow_unregistered?(true)
      end
    end

    defmodule BoolKeyRecord do
      use Ash.Resource,
        domain: SingleUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("single_upsert_bool_key_records")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:code, :string, allow_nil?: false, public?: true)
        attribute(:active, :boolean, allow_nil?: false, default: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_code_active, [:code, :active])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:code, :active, :label])
          upsert?(true)
          upsert_identity(:unique_code_active)
          upsert_fields([:label])
        end
      end
    end

    defmodule PureCalcSingleRecord do
      use Ash.Resource,
        domain: SingleUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("single_upsert_pure_calc_records")
        repo(AshPostgres.TestRepo)
        calculations_to_sql(lower_email: "lower(email)")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      calculations do
        calculate(:lower_email, :string, expr(string_downcase(email)))
      end

      identities do
        identity(:unique_lower_email, [:lower_email])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_lower_email)
          upsert_fields([:label])
        end
      end
    end

    defmodule DefaultCellSingleRecord do
      use Ash.Resource,
        domain: SingleUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("single_upsert_default_cell_records")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:cell_id, :string, allow_nil?: false, generated?: true, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_email_cell, [:email, :cell_id])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_email_cell)
          upsert_fields([:label])
        end
      end
    end

    test "reloads a skipped upsert when a boolean identity key is false" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE single_upsert_bool_key_records (
        id uuid PRIMARY KEY,
        code text NOT NULL,
        active boolean NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX single_upsert_bool_key_records_unique_code_active_index
        ON single_upsert_bool_key_records (code, active)
      """)

      original =
        BoolKeyRecord
        |> Ash.Changeset.for_create(:upsert, %{code: "k1", label: "keep"})
        |> Ash.create!()

      assert original.active == false

      skipped =
        BoolKeyRecord
        |> Ash.Changeset.for_create(:upsert, %{code: "k1", label: "keep"},
          upsert_condition: Ash.Expr.expr(false),
          return_skipped_upsert?: true
        )
        |> Ash.create!()

      assert skipped.id == original.id
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped) == true
    end

    test "reloads a skipped upsert on a pure Ash calculation identity" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE single_upsert_pure_calc_records (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX single_upsert_pure_calc_records_unique_lower_email_index
        ON single_upsert_pure_calc_records (lower(email))
      """)

      original =
        PureCalcSingleRecord
        |> Ash.Changeset.for_create(:upsert, %{email: "Alice@Example.com", label: "keep"})
        |> Ash.create!()

      skipped =
        PureCalcSingleRecord
        |> Ash.Changeset.for_create(:upsert, %{email: "alice@example.com", label: "skip"},
          upsert_condition: Ash.Expr.expr(false),
          return_skipped_upsert?: true
        )
        |> Ash.create!()

      assert skipped.id == original.id
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped) == true
    end

    test "preserves StaleRecord when return_skipped_upsert? is false and errors explicitly when true on omitted DB-defaulted keys" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE single_upsert_default_cell_records (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX single_upsert_default_cell_records_unique_email_cell_index
        ON single_upsert_default_cell_records (email, cell_id)
      """)

      DefaultCellSingleRecord
      |> Ash.Changeset.for_create(:upsert, %{email: "a@example.com", label: "keep"})
      |> Ash.create!()

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
               DefaultCellSingleRecord
               |> Ash.Changeset.for_create(:upsert, %{email: "a@example.com", label: "skip"},
                 upsert_condition: Ash.Expr.expr(false)
               )
               |> Ash.create()

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.InvalidChanges{} = err]}} =
               DefaultCellSingleRecord
               |> Ash.Changeset.for_create(:upsert, %{email: "a@example.com", label: "skip"},
                 upsert_condition: Ash.Expr.expr(false),
                 return_skipped_upsert?: true
               )
               |> Ash.create()

      assert Exception.message(err) =~
               "conflict key :cell_id is omitted and populated by the database"
    end
  end
end
