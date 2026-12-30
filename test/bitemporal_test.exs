# SPDX-FileCopyrightText: 2026 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.BitemporalTest do
  use AshPostgres.RepoCase, async: false
  @moduletag :postgres_18
  alias AshPostgres.TemporalTestRepo, as: Repo

  defmodule Domain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(AshPostgres.BitemporalTest.Rate)
    end
  end

  defmodule Rate do
    use Ash.Resource, domain: Domain, data_layer: AshPostgres.DataLayer

    postgres do
      table "bitemporal_rates"
      repo Repo
    end

    temporal do
      strategy(:context)
      attribute(:valid_at)
      knowledge_attribute(:known_at)
    end

    attributes do
      attribute(:id, :integer, primary_key?: true, allow_nil?: false, public?: true)
      attribute(:rate, :integer, public?: true)
    end

    relationships do
      has_many :related, __MODULE__ do
        source_attribute(:id)
        destination_attribute(:id)
        temporal_keys({:valid_at, :valid_at})
      end
    end

    identities do
      identity(:unique_rate, [:rate])
    end

    actions do
      defaults([:read, :destroy, create: [:id, :rate], update: [:rate]])
    end
  end

  @jan ~U[2026-01-01 00:00:00.000000Z]
  @feb ~U[2026-02-01 00:00:00.000000Z]
  @mar ~U[2026-03-01 00:00:00.000000Z]
  @k1 ~U[2026-01-02 00:00:00.000000Z]
  @k2 ~U[2026-01-15 00:00:00.000000Z]
  @k3 ~U[2026-01-20 00:00:00.000000Z]

  setup do
    Repo.query!("""
    CREATE TABLE bitemporal_rates (
      id integer NOT NULL, rate integer, valid_at tstzrange NOT NULL, known_at tstzrange NOT NULL,
      EXCLUDE USING gist (id WITH =, valid_at WITH &&, known_at WITH &&))
    """)

    :ok
  end

  defp read(v, k),
    do: Ash.read!(Rate, as_of: [valid: v, known: k]) |> Enum.map(& &1.rate) |> Enum.sort()

  @tag :tmp_dir
  test "generator constrains both periods on keys and identities", %{tmp_dir: dir} do
    AshPostgres.MigrationGenerator.generate(Domain,
      snapshot_path: Path.join(dir, "snapshots"),
      migration_path: Path.join(dir, "migrations"),
      quiet: true,
      format: false,
      auto_name: true
    )

    [migration] =
      Path.wildcard("#{dir}/migrations/**/*_migrate_resources*.exs")
      |> Enum.reject(&String.contains?(&1, "extensions"))

    sql = File.read!(migration)
    assert sql =~ "EXCLUDE USING gist (id WITH =, valid_at WITH &&, known_at WITH &&)"
    assert sql =~ "EXCLUDE USING gist (rate WITH =, valid_at WITH &&, known_at WITH &&)"
    refute sql =~ "WITHOUT OVERLAPS"
  end

  test "loading a relationship retains both coordinates" do
    record = Ash.create!(Rate, %{id: 1, rate: 5}, as_of: [valid: @jan, known: @k1])
    Ash.update!(record, %{rate: 7}, as_of: [valid: @feb, known: @k2])
    previous = Ash.read_one!(Rate, as_of: [valid: @feb, known: @k1])
    assert [%{rate: 5}] = Ash.load!(previous, :related).related
    latest = Ash.read_one!(Rate, as_of: [valid: @feb, known: @k2])
    assert [%{rate: 7}] = Ash.load!(latest, :related).related
  end

  test "a withdrawal prevents replay into a gap at an earlier knowledge time" do
    record = Ash.create!(Rate, %{id: 1, rate: 5}, as_of: [valid: @jan, known: @k1])
    Ash.destroy!(record, as_of: [valid: @jan, known: @k3])
    assert {:error, error} = Ash.create(Rate, %{id: 1, rate: 6}, as_of: [valid: @feb, known: @k2])
    assert Exception.message(error) =~ "Knowledge time cannot precede"
    assert read(@feb, @k3) == []
    assert read(@feb, @k1) == [5]
  end

  test "a normal write gets its knowledge time from PostgreSQL" do
    record = Ash.create!(Rate, %{id: 2, rate: 3}, as_of: @jan)
    assert %Ash.Range{lower: %DateTime{}, upper: nil} = record.known_at
    assert [%{rate: 3}] = Ash.read!(Rate, as_of: @feb)
    assert read(@feb, @k1) == []
    assert Ash.count!(Rate, as_of: [valid: @feb, known: @k1]) == 0
  end

  test "a correction can span two valid slices" do
    record =
      Ash.create!(Rate, %{id: 1, rate: 5},
        as_of: [valid: %Ash.Range{lower: @jan, upper: @feb}, known: @k1]
      )

    Ash.create!(Rate, %{id: 1, rate: 7}, as_of: [valid: @feb, known: @k1])

    Ash.update!(record, %{rate: 6},
      as_of: [valid: %Ash.Range{lower: @jan, upper: @mar}, known: @k2]
    )

    assert read(@jan, @k2) == [6]
    assert read(@feb, @k2) == [6]
    assert read(@mar, @k2) == [7]
  end

  test "correction and withdrawal retain earlier beliefs and untouched pieces" do
    record = Ash.create!(Rate, %{id: 1, rate: 5}, as_of: [valid: @jan, known: @k1])
    assert read(@feb, @k1) == [5]
    assert read(@feb, @jan) == []
    window = %Ash.Range{lower: @feb, upper: @mar}
    revised = Ash.update!(record, %{rate: 6}, as_of: [valid: window, known: @k2])
    assert read(@feb, @k1) == [5]
    assert read(@feb, @k2) == [6]
    assert read(@jan, @k2) == [5]
    assert read(@mar, @k2) == [5]
    assert read(%Ash.Range{lower: @jan, upper: @mar}, @k2) == [5, 6]
    assert read(@feb, %Ash.Range{lower: @k1, upper: @k3}) == [5, 6]
    Ash.destroy!(revised, as_of: [valid: window, known: @k3])
    assert read(@feb, @k3) == []
    assert read(@feb, @k2) == [6]
    assert read(@mar, @k3) == [5]
  end
end
