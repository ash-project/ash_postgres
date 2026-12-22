# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.MigrationGenerator.OperationDeps do
  @moduledoc """
  Computes the dependency graph used to order migration operations.

  Each operation may *provide* facts (things that become true once it runs)
  and *require* facts (things that must already be true before it can run).
  `AshPostgres.MigrationGenerator.toposort_operations/1`
  turns these into a dependency graph and topologically sorts it.

  There is deliberately no symmetric "late tier" counterpart to
  `early_tier?/1` (a global "runs after everything else" barrier). Adding one
  creates a real cycle: anything that requires a same-table fact regardless
  of provider (e.g. `AddCustomStatement` requiring its own table's structure
  to be ready) would need that "late" op to run first, while the "late" op's
  barrier would need it to run last — contradictory. Give each operation
  type the ordering it needs via `requires/1` instead.

  Operations flagged `no_phase: true` float freely (they skip the create/alter
  phases; see `group_into_phases/3`) unless `requires/1` gives them an edge. One
  whose `up` SQL names an object another operation creates in the same batch must
  require that object's fact, or it runs first. Only `AlterDeferrability` and
  `AddPrimaryKey` do; the rest act on pre-existing objects, render nothing in
  `up`, or are ordered by their facts' consumers.

  Requiring a fact waits on *every* operation that provides it, not just one
  — see `toposort_operations/1`'s `provides_index`. That's what makes
  `:table_structure_ready` works as a catch-all: many operation types provide
  it, so an op that requires it (e.g.
  `AddCustomStatement`'s own-table or `after_tables` requirement)
  transparently waits for all of that table's work, without needing to
  enumerate every attribute/index/constraint by hand.

  Requiring a fact that nothing in the current batch provides is vacuously
  satisfied — it adds no dependency edge at all, rather than blocking or
  raising. This is intentional: e.g. `reference_requirements/4` requires a
  referenced table/column to be `:column_ready`, but if that table already
  exists from an earlier migration (so nothing in *this* batch provides the
  fact), the requirement is trivially met and doesn't hold anything up.

  A generated migration's `down` isn't independently derived — it's built by
  walking the same operation order in reverse and rendering each operation's
  `down/1` (see `MigrationGenerator.build_up_and_down/1`). So an ordering
  that's harmless for `up` can still be wrong: if `RenameAttribute` isn't
  required to run after a `RemoveCustomIndex` on the same table, `down` ends
  up recreating that index (`RemoveCustomIndex.down`) *before* undoing the
  rename, referencing a column name that doesn't exist yet at that point.
  Postgres itself doesn't need indexes/constraints removed before a rename or
  a column drop — it tracks index predicates, expression indexes, and
  same-table constraints internally by column position and updates or drops
  them automatically (verified directly: a partial unique index's `WHERE`
  clause and a custom index's expression are both rewritten after `RENAME
  COLUMN`; a `CHECK` constraint on a dropped column is dropped with it, no
  `CASCADE` needed). But several facts below exist anyway, purely so the
  *reversed* `down` sequence stays valid. Only genuinely cross-table
  dependencies (a foreign key on another table) block a Postgres statement
  directly, which is what `:column_fk_dropped` is for.

  ## Facts

  Each fact is a 2-tuple `{name, key}`. `key` is `{schema, table}` for a
  table-scoped fact, or `{schema, table, x}` for a fact scoped to some `x`
  within that table — see `key/2`, `key/3`. That third element is a column
  for every fact below except `:custom_index_removed` (an index name) and
  `:unique_index_created` (a sorted column list); facts are named
  `table_*`/`column_*`/`index_*` to match what their key actually scopes
  over, not just its shape.

  Table-scoped (`key = {schema, table}`):

  These first four track "how done is this table", but not as one single
  chain — `:table_ready` is provided by a disjoint set of operations
  (`CreateTable`/`RenameTable`/`MoveTableSchema`) from `:table_columns_settled`
  (`AddAttribute`/`RenameAttribute`/`AlterAttribute`/`RemoveAttribute`), so
  requiring both together is *not* redundant — neither subsumes the other.
  Both converge at `:table_structure_ready`, which every structural operation
  provides:

  - `:table_ready` — the table exists (`CreateTable`/`RenameTable`/
    `MoveTableSchema`).
  - `:table_columns_added`: every non-referencing `AddAttribute` for this table
    has run. Required by same-table column alterations, primary key additions,
    index creations, and cross-table foreign keys so a fresh table's
    `CreateTable` and all of its column additions (including composite primary
    key columns) stay together in one `create table` phase instead of being
    split by an interleaved alter, index, or foreign key. Because `AddAttribute`
    without `references:` only requires `:table_ready`, this fact cannot
    introduce a cycle with self-referencing or mutual foreign keys.
  - `:table_columns_settled` — every attribute add/alter/rename/remove for
    this table has already run — a conservative margin for consumers whose
    raw SQL (a filtered unique index's `where`, a custom index's expression,
    a check constraint's `check:`) might reference a column that's about to
    be added, altered, renamed, or removed, and can't be parsed to know
    which columns it actually touches.
  - `:table_structure_ready` — this table's structural (DDL) work is done:
    provided by every structural operation on this table (including
    `:table_ready`'s and `:table_columns_settled`'s providers).
  - `:table_fk_dropped` — every foreign key on another table that referenced
    *any* column of this table has been dropped (`direction: :up`). The
    table-scoped counterpart to `:column_fk_dropped`, for `DropTable`, which
    knows only its own name — not which of its columns other tables' foreign
    keys point at. Postgres refuses to `DROP TABLE` while another table's
    foreign key still references it, so the drop must come after those
    `DropForeignKey` operations even though `DropTable` is early-tier (the
    `required_by_early_tier` exemption in `toposort_operations/1` is what lets
    that specific dependency win over the blanket barrier).

  Column-scoped (`key = {schema, table, column}`):

  - `:column_ready` — a specific column (by its current name) exists.
  - `:column_unique_index_removed` — a unique index covering this column has
    been removed. `RenameAttribute` requires this for the same
    `down`-validity reason as `:column_custom_index_removed`.
  - `:column_custom_index_removed` — every `RemoveCustomIndex` whose
    structured `fields` list includes this column has run. `RenameAttribute`
    and `RemoveAttribute` require this for their own column so `down` stays valid.
    It tracks `fields`, not raw `where`/expression text that might reference
    the column without listing it — a known gap, to be closed later by
    letting `custom_indexes` declare the columns a raw `where`/expression
    touches, rather than by conservatively widening this back to table
    scope.
  - `:column_check_constraint_removed` — every check constraint covering
    this column has been removed. `RemoveAttribute`/`RenameAttribute`
    require this for their own column so `down` stays valid: their `down`
    recreates/renames the column back, which must happen *before*
    `RemoveCheckConstraint`'s `down` recreates a constraint that needs it —
    i.e. `RemoveCheckConstraint` must run first in `up`.
  - `:column_fk_dropped` — every foreign key on another table that
    referenced this specific column has been dropped (`direction: :up`).
    Postgres refuses to drop a unique constraint/primary key that's still
    referenced by another table's foreign key (verified directly, and not
    limited to primary keys), so `RemovePrimaryKey`/`RemoveUniqueIndex`
    require this for each of their own columns.
  - `:reference_index_removed` — the reference index on this FK column has
    been dropped (`RemoveReferenceIndex`). `AddReferenceIndex` requires this
    for its own source column: both derive the same auto-generated index
    name from their columns, so rewriting an existing reference index
    (a Remove/Add pair, e.g. when its `index_where` predicate changes) must
    drop the old index before creating the new one.

  Index-scoped (`key = {schema, table, index}`, same shape as a column-scoped
  key but the third element is an index name, not a column):

  - `:custom_index_removed` — a specific custom index has been dropped, so
    a same-named index can be recreated (Postgres index names are unique per
    schema). Keyed by the explicit `name:`, or for an unnamed index by the
    name derived from its table and fields (see `custom_index_name/2`).

  Column-set-scoped (`key = {schema, table, sorted_columns}`, the third
  element a sorted list of column atoms):

  - `:unique_index_created` — a unique index covering *exactly* this column
    set exists (`AddUniqueIndex` for identities, unique `AddCustomIndex`).
    Indexes with a `where` don't provide it, as Postgres can't use a partial
    unique index as a foreign key target.
    The set is the columns the rendered index actually covers — including
    the tenant attribute that attribute-strategy multitenancy prefixes at
    render time. A foreign key requires this fact for exactly its referenced
    column set (`destination_attribute` plus `match_with` destinations),
    matching Postgres's rule that an FK target must be backed by a unique
    index on exactly the referenced columns — per-column unique indexes
    don't satisfy it, and correspondingly don't provide this fact.
  """

  alias AshPostgres.MigrationGenerator.Operation

  @doc "Operation types that must run before every other operation in the batch."
  def early_tier?(op) do
    match?(%Operation.DropTable{}, op) ||
      match?(%Operation.RemoveCustomStatement{}, op) ||
      match?(%Operation.AlterDeferrability{direction: :down}, op) ||
      match?(%Operation.RemovePrimaryKey{}, op) ||
      match?(%Operation.AddPrimaryKeyDown{}, op)
  end

  @doc "Facts made true once `op` has run."
  def provides(op) do
    case op do
      %Operation.CreateTable{table: table, schema: schema} ->
        [{:table_ready, key(table, schema)}] ++ structure_ready_facts(table, schema)

      %Operation.RenameTable{table: table, schema: schema} ->
        [{:table_ready, key(table, schema)}] ++ structure_ready_facts(table, schema)

      %Operation.MoveTableSchema{table: table, new_schema: schema} ->
        [{:table_ready, key(table, schema)}] ++ structure_ready_facts(table, schema)

      %Operation.AddAttribute{table: table, schema: schema, attribute: attribute} ->
        added_fact =
          if is_nil(Map.get(attribute, :references)) do
            [{:table_columns_added, key(table, schema)}]
          else
            []
          end

        [
          {:column_ready, key(table, schema, attribute.source)},
          {:table_columns_settled, key(table, schema)}
        ] ++ added_fact ++ structure_ready_facts(table, schema)

      %Operation.RenameAttribute{
        table: table,
        schema: schema,
        new_attribute: new_attribute
      } ->
        [
          {:column_ready, key(table, schema, new_attribute.source)},
          {:table_columns_settled, key(table, schema)}
        ] ++ structure_ready_facts(table, schema)

      %Operation.AlterAttribute{table: table, schema: schema} ->
        [
          {:table_columns_settled, key(table, schema)}
        ] ++ structure_ready_facts(table, schema)

      %Operation.SerialSequenceTransition{
        table: table,
        schema: schema,
        column: column,
        transition: :add
      } ->
        [{:serial_sequence_ready, key(table, schema, column)}]

      %Operation.SerialSequenceTransition{transition: :remove} ->
        []

      %Operation.RemoveAttribute{table: table, schema: schema} ->
        [
          {:table_columns_settled, key(table, schema)}
        ] ++ structure_ready_facts(table, schema)

      %Operation.AddUniqueIndex{table: table, schema: schema, identity: identity} = op ->
        columns =
          unique_index_column_set(
            List.wrap(identity.keys),
            Map.get(identity, :all_tenants?, false),
            Map.get(op, :multitenancy)
          )

        if partial_identity?(identity) do
          structure_ready_facts(table, schema)
        else
          structure_ready_facts(table, schema) ++
            [{:unique_index_created, key(table, schema, columns)}]
        end

      %Operation.RemoveUniqueIndex{table: table, schema: schema, identity: identity} ->
        keys = List.wrap(identity.keys)

        structure_ready_facts(table, schema) ++
          Enum.map(keys, &{:column_unique_index_removed, key(table, schema, &1)})

      %Operation.AddCustomIndex{table: table, schema: schema, index: index} = op ->
        unique_facts =
          if index.unique && is_nil(Map.get(index, :where)) do
            columns =
              unique_index_column_set(
                Enum.map(index.fields, &AshPostgres.CustomIndex.column_name/1),
                Map.get(index, :all_tenants?, false),
                Map.get(op, :multitenancy)
              )

            [{:unique_index_created, key(table, schema, columns)}]
          else
            []
          end

        structure_ready_facts(table, schema) ++ unique_facts

      %Operation.RemoveCustomIndex{table: table, schema: schema, index: index} ->
        base =
          structure_ready_facts(table, schema) ++
            Enum.map(index.fields, fn field ->
              {:column_custom_index_removed,
               key(table, schema, normalize_column(AshPostgres.CustomIndex.column_name(field)))}
            end)

        [{:custom_index_removed, key(table, schema, custom_index_name(table, index))} | base]

      %Operation.AddReferenceIndex{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.RemoveReferenceIndex{table: table, schema: schema, source: source} ->
        structure_ready_facts(table, schema) ++
          [{:reference_index_removed, key(table, schema, source)}]

      %Operation.AddCheckConstraint{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.RemoveCheckConstraint{
        table: table,
        schema: schema,
        constraint: constraint,
        multitenancy: multitenancy
      } ->
        cols = check_constraint_columns(constraint, multitenancy)

        structure_ready_facts(table, schema) ++
          Enum.map(cols, &{:column_check_constraint_removed, key(table, schema, &1)})

      %Operation.DropForeignKey{
        table: table,
        schema: schema,
        direction: :up,
        attribute: %{
          references: %{table: dest_table, destination_attribute: dest_column} = reference
        }
      } ->
        dest_schema = Map.get(reference, :schema)

        [
          {:column_fk_dropped, key(dest_table, dest_schema, dest_column)},
          {:table_fk_dropped, key(dest_table, dest_schema)}
        ] ++ structure_ready_facts(table, schema)

      %Operation.DropForeignKey{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.AlterDeferrability{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.AddPrimaryKey{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.AddPrimaryKeyDown{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.RemovePrimaryKey{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      %Operation.RemovePrimaryKeyDown{table: table, schema: schema} ->
        structure_ready_facts(table, schema)

      _ ->
        []
    end
  end

  # sobelow_skip ["DOS.StringToAtom"]
  defp temporal_key_columns(%{temporal: %{strategy: :context, attribute: attribute}})
       when is_binary(attribute),
       do: [String.to_atom(attribute)]

  defp temporal_key_columns(_op), do: []

  defp structure_ready_facts(table, schema) do
    [{:table_structure_ready, key(table, schema)}]
  end

  @doc "Facts that must already be provided (by some other operation) before `op` can run."
  def requires(op) do
    case op do
      %Operation.AddAttribute{table: table, schema: schema, attribute: attribute} = op ->
        [{:table_ready, key(table, schema)}] ++
          reference_requirements(attribute, table, schema, op.multitenancy)

      # `ALTER CONSTRAINT ... DEFERRABLE` runs against a foreign key an `AddAttribute`
      # in this batch creates (it provides `table_columns_settled`); without this it
      # floats ahead and fails "constraint does not exist". `:down` drops it early_tier.
      %Operation.AlterDeferrability{table: table, schema: schema, direction: :up} ->
        [{:table_columns_settled, key(table, schema)}]

      # `ADD PRIMARY KEY (keys)` runs against columns an `AddAttribute` in this batch can
      # add (a new attribute folded into a composite key), so require each; without this
      # it floats ahead of the add. Vacuous for pre-existing keys, and no cycle. On a
      # temporal resource the key also covers the period column.
      %Operation.AddPrimaryKey{table: table, schema: schema, keys: keys} = op ->
        [
          {:table_columns_added, key(table, schema)}
          | keys
            |> Enum.concat(temporal_key_columns(op))
            |> Enum.map(&{:column_ready, key(table, schema, &1)})
        ]

      %Operation.AlterAttribute{
        table: table,
        schema: schema,
        new_attribute: new_attribute,
        old_attribute: old_attribute
      } = op ->
        # `old_attribute.source` is normally the current column name, but when
        # a rename and a property change (type/null/default) land in the same
        # diff, `old_attribute` here is the *pre-rename* attribute (see
        # `attribute_operations/4`) while a separate `RenameAttribute` op
        # handles the physical rename to `new_attribute.source`. Requiring
        # both names' `column_ready` fact covers both cases: the common case
        # (no rename, both sources equal, so this is a no-op duplicate) and
        # the rename+alter case (only `new_attribute.source` has a provider —
        # the `RenameAttribute` op — so the alter correctly waits for it).
        serial_sequence_requirements =
          case Operation.AlterAttribute.serial_transition(op) do
            :add -> [{:serial_sequence_ready, key(table, schema, new_attribute.source)}]
            :remove -> []
            nil -> []
          end

        [
          {:table_ready, key(table, schema)},
          {:table_columns_added, key(table, schema)},
          {:column_ready, key(table, schema, old_attribute.source)},
          {:column_ready, key(table, schema, new_attribute.source)}
        ] ++
          serial_sequence_requirements ++
          reference_requirements(new_attribute, table, schema, op.multitenancy)

      %Operation.SerialSequenceTransition{
        table: table,
        schema: schema,
        column: column,
        transition: :add
      } ->
        [
          {:table_ready, key(table, schema)},
          {:table_columns_added, key(table, schema)},
          {:column_ready, key(table, schema, column)}
        ]

      %Operation.SerialSequenceTransition{table: table, schema: schema, transition: :remove} ->
        [
          {:table_ready, key(table, schema)},
          {:table_columns_settled, key(table, schema)}
        ]

      %Operation.RenameAttribute{table: table, schema: schema, old_attribute: old_attribute} ->
        [
          {:table_ready, key(table, schema)},
          {:column_ready, key(table, schema, old_attribute.source)},
          {:column_unique_index_removed, key(table, schema, old_attribute.source)},
          {:column_check_constraint_removed, key(table, schema, old_attribute.source)},
          # This table's `down` sequence is this same operation list reversed
          # (see moduledoc), so a RemoveCustomIndex covering this column must
          # run first in `up` — otherwise its `down` (recreating the index)
          # would run before this rename's `down` undoes the rename,
          # referencing a column name that doesn't exist yet. Only tracks
          # the index's structured `fields` list, not raw `where`/expression
          # text that might reference this column without listing it —
          # accepted gap for now (see moduledoc note on custom_index_removed).
          {:column_custom_index_removed, key(table, schema, old_attribute.source)}
        ]

      %Operation.RemoveAttribute{table: table, schema: schema, attribute: attribute} ->
        [
          {:table_ready, key(table, schema)},
          {:column_check_constraint_removed, key(table, schema, attribute.source)},
          {:column_custom_index_removed, key(table, schema, attribute.source)}
        ]

      %Operation.AddUniqueIndex{table: table, schema: schema, identity: identity} = op ->
        # Every column the rendered index covers must exist first: the
        # identity's keys, the tenant attribute that attribute multitenancy
        # prefixes (issue #904: the index landed between a new table's
        # `create table` and the `alter table` adding its tenant column), and
        # a temporal resource's period column. Vacuous for pre-existing
        # columns. No cycle with a self-referencing FK targeting this index:
        # that FK's own column isn't one of the index's columns.
        column_requirements =
          List.wrap(identity.keys)
          |> unique_index_column_set(
            Map.get(identity, :all_tenants?, false),
            Map.get(op, :multitenancy)
          )
          |> Enum.concat(temporal_key_columns(op))
          |> Enum.map(&{:column_ready, key(table, schema, &1)})

        base =
          [
            {:table_ready, key(table, schema)},
            {:table_columns_added, key(table, schema)}
          ] ++ column_requirements

        # `where`/`base_filter` on a unique index (e.g. a soft-delete scoped
        # identity filtering on `archived_at IS NULL`) can reference columns
        # that aren't otherwise declared as this index's keys, and there's no
        # structured way to know which ones without parsing raw SQL. Requiring
        # every column op on the table (same margin `AddCustomIndex` already
        # takes) is the safe choice — but only when such a filter actually
        # exists: unconditionally requiring this would also pull in a
        # self-referencing attribute whose own FK targets *this* index (e.g.
        # a self-referential `belongs_to`), creating a genuine two-way
        # dependency cycle between that attribute and this index.
        if partial_identity?(identity) do
          [{:table_columns_settled, key(table, schema)} | base]
        else
          base
        end

      %Operation.RemoveUniqueIndex{table: table, schema: schema, identity: identity} ->
        keys = List.wrap(identity.keys)

        # Postgres refuses to drop a unique constraint/index that's still
        # referenced by another table's foreign key (the same restriction
        # `RemovePrimaryKey` has, just not limited to the primary key —
        # verified directly: dropping a non-PK UNIQUE constraint still
        # referenced by an FK raises "other objects depend on it").
        [{:table_ready, key(table, schema)}] ++
          Enum.map(keys, &{:column_fk_dropped, key(table, schema, &1)})

      %Operation.AddCustomIndex{table: table, schema: schema, index: index} ->
        # When the index has no raw `where` and every field is a plain column
        # name, we know exactly which columns it touches — require just those
        # columns' existence instead of the whole table being settled. Raw SQL
        # (a `where`, an expression field like "lower(email)") keeps the
        # conservative table-wide margin. The precision matters beyond
        # performance: a *unique* custom index provides
        # `unique_index_created` (see `provides/1`) so that FKs
        # targeting it run after it — with a table-wide requirement here, a
        # same-table FK alter would wait on this index while this index waits
        # on `table_columns_settled` provided by that same alter: a cycle.
        column_requirements =
          case simple_column_fields(index) do
            {:ok, columns} ->
              Enum.map(columns, &{:column_ready, key(table, schema, &1)})

            :error ->
              [{:table_columns_settled, key(table, schema)}]
          end

        base =
          [
            {:table_ready, key(table, schema)},
            {:table_columns_added, key(table, schema)}
          ] ++ column_requirements

        # a `RemoveCustomIndex` sharing this index's name must run first —
        # Postgres can't create an index under a name that's still in use
        # (e.g. an unnamed index recreated with a different `where`).
        [{:custom_index_removed, key(table, schema, custom_index_name(table, index))} | base]

      %Operation.AddReferenceIndex{table: table, schema: schema, source: source} ->
        # a `RemoveReferenceIndex` on the same source column must run first —
        # both derive the same auto-generated index name from their columns,
        # so Postgres can't create the new index while the old one exists.
        [
          {:table_ready, key(table, schema)},
          {:table_columns_settled, key(table, schema)},
          {:reference_index_removed, key(table, schema, source)}
        ]

      %Operation.AddCheckConstraint{
        table: table,
        schema: schema,
        constraint: constraint,
        multitenancy: multitenancy
      } ->
        cols = check_constraint_columns(constraint, multitenancy)

        [{:table_ready, key(table, schema)}, {:table_columns_settled, key(table, schema)}] ++
          Enum.map(cols, &{:column_ready, key(table, schema, &1)})

      %Operation.RemoveCheckConstraint{table: table, schema: schema} ->
        [{:table_ready, key(table, schema)}]

      %Operation.DropForeignKey{table: table, schema: schema, direction: :down} ->
        # Renders nothing in `up` — it exists so `down` drops the FK
        # constraint created by its paired Add/AlterAttribute. Waiting for
        # `table_columns_settled` keeps it after that paired op (so the
        # reversed `down` drops the constraint before undoing the op that
        # created it) and out of the middle of a table's column operations,
        # where it would otherwise split a `create table` phase in two
        # (issue #805: the split left a primary-key column in a later
        # `alter`, an invalid second primary key).
        [{:table_ready, key(table, schema)}, {:table_columns_settled, key(table, schema)}]

      %Operation.DropForeignKey{table: table, schema: schema} ->
        [{:table_ready, key(table, schema)}]

      %Operation.DropTable{table: table, schema: schema} ->
        # Postgres refuses to drop a table another table's foreign key still
        # references. `DropTable` doesn't know *which* of its columns are
        # referenced, so it waits on the table-scoped fact.
        [{:table_fk_dropped, key(table, schema)}]

      %Operation.RemovePrimaryKey{table: table, schema: schema, keys: keys} ->
        Enum.map(List.wrap(keys), &{:column_fk_dropped, key(table, schema, &1)})

      %Operation.AddCustomStatement{table: own_table, schema: schema, statement: statement} ->
        after_tables = statement |> Map.get(:after_tables) |> List.wrap()

        [{:table_structure_ready, key(own_table, schema)}] ++
          Enum.map(after_tables, &{:table_structure_ready, key(&1, schema)})

      %Operation.AddTemporalForeignKey{} = op ->
        # References the destination's temporal primary key, so both tables must be complete.
        [
          {:table_structure_ready, key(op.table, op.schema)},
          {:table_structure_ready, key(op.destination_table, op.destination_schema)}
        ]

      _ ->
        []
    end
  end

  defp reference_requirements(
         %{references: %{table: table, destination_attribute: column} = reference} = attribute,
         own_table,
         own_schema,
         multitenancy
       ) do
    schema = Map.get(reference, :schema)
    match_with = Map.new(Map.get(reference, :match_with) || %{})

    # The renderer may implicitly add the tenant columns to the foreign key.
    match_with =
      case Operation.Helper.tenant_match_pair(reference, source_tenant_attribute(multitenancy)) do
        nil -> match_with
        {source, destination} -> Map.put(match_with, source, destination)
      end

    # A composite foreign key (`with:` via match_with) references the
    # destination column plus the match_with destination columns. Postgres
    # requires one unique index covering exactly that column set, so the FK
    # must run after each referenced column exists and after the covering
    # unique index (when either is created in this same batch).
    destination_columns =
      [column | Map.values(match_with)]
      |> Enum.map(&normalize_column/1)

    column_set = destination_columns |> Enum.uniq() |> Enum.sort()

    # The match_with *source* columns live on the FK's own table and are part
    # of the constraint too, so the FK can't be created before they exist
    # (issue #805: the FK landed inline in `create table` while its source
    # column was only added in a later `alter table`). The attribute's own
    # source column is excluded — it's the column this very operation adds.
    source_columns =
      match_with
      |> Map.keys()
      |> Enum.map(&normalize_column/1)
      |> Enum.reject(&(&1 == normalize_column(attribute.source)))

    dest_key = key(table, schema)
    own_key = key(own_table, own_schema)

    # A cross-table FK must wait until the referenced table finishes all of its
    # non-referencing AddAttribute operations so the FK cannot land between them
    # and split the referenced table's `create table`. For a self-referencing FK
    # (`dest_key == own_key`), an unmerged `AlterAttribute` already requires
    # `{:table_columns_added, own_key}` directly, while an inline `AddAttribute`
    # inside `create table` cannot split its own table and already requires every
    # referenced/source column individually via `:column_ready` and
    # `:unique_index_created`.
    dest_columns_added =
      if dest_key == own_key do
        []
      else
        [{:table_columns_added, dest_key}]
      end

    dest_columns_added ++
      Enum.map(destination_columns, &{:column_ready, key(table, schema, &1)}) ++
      [{:unique_index_created, key(table, schema, column_set)}] ++
      Enum.map(source_columns, &{:column_ready, key(own_table, own_schema, &1)})
  end

  defp reference_requirements(_, _, _, _), do: []

  defp source_tenant_attribute(%{strategy: :attribute, attribute: attribute}), do: attribute
  defp source_tenant_attribute(_), do: nil

  defp partial_identity?(identity) do
    Map.get(identity, :where) || Map.get(identity, :base_filter)
  end

  # The columns the rendered unique index actually covers: attribute-strategy
  # multitenancy prefixes the tenant attribute at render time (see
  # `Operation.Helper.index_keys/3`), so the fact key must be built from the
  # same column set for it to line up with what a composite FK references.
  defp unique_index_column_set(keys, all_tenants?, multitenancy) do
    keys
    |> Operation.Helper.index_keys(all_tenants?, multitenancy || %{strategy: nil})
    |> Enum.map(&normalize_column/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_column(column) when is_atom(column), do: column
  # sobelow_skip ["DOS.StringToAtom"]
  defp normalize_column(column) when is_binary(column), do: String.to_atom(column)

  # {:ok, columns} when the index provably touches exactly `columns` (no raw
  # `where`, every field and included column a plain column name); :error when
  # any raw SQL means we can't know.
  defp simple_column_fields(index) do
    fields = Map.get(index, :fields)

    if Map.get(index, :where) || is_nil(fields) do
      :error
    else
      columns =
        Enum.map(fields, &AshPostgres.CustomIndex.column_name/1) ++
          List.wrap(Map.get(index, :include))

      if Enum.all?(columns, fn column ->
           column |> to_string() |> String.match?(~r/^[a-zA-Z0-9_]+$/)
         end) do
        {:ok, Enum.map(columns, &normalize_column/1)}
      else
        :error
      end
    end
  end

  defp check_constraint_columns(constraint, multitenancy) do
    cols = List.wrap(Map.get(constraint, :attribute))

    if multitenancy && Map.get(multitenancy, :attribute) do
      Enum.uniq([multitenancy.attribute | cols])
    else
      cols
    end
  end

  # `op.schema` (a resource's own postgres schema option) defaults to `nil` for
  # the default schema, but `attribute.references.schema` (the *destination*
  # schema recorded on a foreign key) is instead loaded from the snapshot as
  # the literal string `"public"` (see `load_attribute/2` in
  # migration_generator.ex, which only `Map.put_new/3`s a default and leaves
  # an explicit `"public"` alone). Without normalizing these to the same
  # value, a same-table fact key built from `op.schema` (`nil`) would never
  # match a cross-table reference fact key built from `reference.schema`
  # (`"public"`) even though they mean the same schema, silently dropping the
  # ordering dependency.
  defp key(table, schema), do: {normalize_schema(schema), table}
  defp key(table, schema, col), do: {normalize_schema(schema), table, col}

  defp normalize_schema(nil), do: "public"
  defp normalize_schema(schema), do: schema

  # An index without an explicit `name:` is named from its table and fields
  # (the same name `AshPostgres.CustomIndex.name/2` gives it elsewhere), so
  # two unnamed indexes on the same fields really do collide. Stringified so
  # an explicit name and the equal derived one (an atom) share a fact key.
  defp custom_index_name(table, index) do
    to_string(index.name || AshPostgres.CustomIndex.name(table, index))
  end
end
