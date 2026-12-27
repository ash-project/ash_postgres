# SPDX-FileCopyrightText: 2024 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.Upsert do
  @moduledoc false
  # Builds and executes `INSERT ... ON CONFLICT DO UPDATE ... RETURNING` statements, which is how
  # upserts are implemented.
  #
  # `INSERT ... ON CONFLICT` is the only PostgreSQL statement that arbitrates concurrent writers:
  # if two transactions insert the same key at the same time, the loser waits for the winner and
  # then takes the `DO UPDATE` branch instead of failing. `MERGE` (see `AshPostgres.Merge`) does
  # not do this, and raises a unique violation instead, which is why upserts do not use it even
  # on PostgreSQL 17+.
  #
  # The statement rendered here is exactly what `repo.insert_all/3` with `:on_conflict` renders:
  # the rows are dumped through the resource's Ecto schema, missing columns become `DEFAULT`, and
  # the `DO UPDATE SET ... WHERE ...` clause is rendered from an Ecto query. The reason to assemble
  # it by hand is the `RETURNING` list. Ecto can only return schema fields, and we want one extra
  # expression, `(xmax = 0)`, to report per row whether it was inserted or updated (surfaced as
  # `:upsert_action` metadata, matching what `MERGE ... RETURNING merge_action()` provides).
  #
  # Why `xmax = 0` tells inserts from updates: a row version written by an `INSERT` has no
  # deleter or locker, so its `xmax` is 0. When `ON CONFLICT` takes the `DO UPDATE` branch,
  # PostgreSQL first locks the conflicting row and then updates it, and the new row version
  # carries that lock forward, so its `xmax` is the current transaction id (never 0). This has
  # been the behavior since `ON CONFLICT` was introduced in 9.5 and is the standard way to tell
  # the two apart.
  #
  # The per-clause SQL is produced by Ecto (`Ecto.Adapters.SQL.to_sql/4` with a `:counter`
  # offset so `$n` placeholders line up when concatenated), and the generic splicing helpers are
  # shared with `AshPostgres.Merge`.

  import AshPostgres.Merge,
    only: [
      quote_name: 1,
      quote_table: 2,
      db_column: 2,
      column_type: 2,
      split_sql_keyword!: 2,
      read_trailing_alias: 1,
      load_returned_rows: 5
    ]

  @doc """
  Executes an `INSERT ... ON CONFLICT DO UPDATE` statement.

  Options:

    * `:resource` (required) - the Ash resource, used for column/type resolution and loading
    * `:table` (required) - the target table name
    * `:prefix` - the schema/prefix for the target table
    * `:entries` (required) - a list of attribute maps to insert. Values may be `Ecto.Query`
      structs (atomic insert values), which are rendered as subqueries.
    * `:on_conflict` (required) - an `Ecto.Query` carrying `update: [set: ...]` and optionally a
      `where` (the upsert condition), rendered into `DO UPDATE SET ... [WHERE ...]`
    * `:conflict_target` (required) - a list of attribute names, or `{:unsafe_fragment, sql}`
    * `:returning` - `true`, a list of fields, or `false`/`nil`
    * `:query_opts` - options forwarded to `repo.query!/3` (e.g. `:timeout`, `:log`)

  Returns `{count, records | nil}`, the same shape as `repo.insert_all/3`.
  """
  def insert_all(repo, opts) do
    resource = Keyword.fetch!(opts, :resource)
    entries = Keyword.fetch!(opts, :entries)

    case entries do
      [] ->
        if opts[:returning], do: {0, []}, else: {0, nil}

      entries ->
        do_insert_all(repo, resource, entries, opts)
    end
  end

  @doc """
  Finds the existing row that each input conflicts with, as `[{index, record}]`.

  A conditional upsert (`DO UPDATE ... WHERE`) does not return the rows it skips, and `RETURNING`
  cannot reference `EXCLUDED`, so when rows are skipped the statement alone does not say which
  input produced which row. This matches the inputs to rows on the conflict key in PostgreSQL,
  rather than comparing values in Elixir, whose notion of equality differs (`citext`, `numeric`
  scale, collation-dependent functions in calculation identities, and so on).

  `ON CONFLICT DO UPDATE` locks the conflicting row before evaluating its `WHERE`, so skipped rows
  are locked too. Run in the same transaction as the upsert, this sees exactly the rows it saw.

  Options:

    * `:resource`, `:table`, `:prefix`, `:query_opts` - as in `insert_all/2`
    * `:inputs` (required) - a list of `{index, attributes}`. As in `insert_all/2`, values may be
      `Ecto.Query` structs.
    * `:input_fields` (required) - the attributes that `:key_sql` and `:where` depend on
    * `:key_sql` (required) - the SQL for each conflict key, in terms of unqualified columns
    * `:nils_distinct?` - whether `NULL` keys never conflict. Defaults to `true`.
    * `:where` - SQL predicates that restrict the unique index
    * `:select` (required) - the fields to load
  """
  def find_conflicts(repo, opts) do
    resource = Keyword.fetch!(opts, :resource)
    table = Keyword.fetch!(opts, :table)
    prefix = opts[:prefix] || repo.default_options(:insert_all)[:prefix]
    quoted_table = quote_table(prefix, table)
    # Attributes can share a column
    sources = opts |> Keyword.fetch!(:select) |> Enum.map(&db_column(resource, &1)) |> Enum.uniq()
    keys = opts |> Keyword.fetch!(:key_sql) |> Enum.with_index()

    {inputs_sql, params} =
      build_inputs(
        repo,
        resource,
        quoted_table,
        Keyword.fetch!(opts, :inputs),
        Keyword.fetch!(opts, :input_fields)
      )

    key_columns = Enum.map(keys, fn {sql, index} -> [", (", sql, ") AS ", key_name(index)] end)

    # An input that is outside of a partial index cannot conflict. If that depends on a column
    # populated by the database it is unknown, so only rule out inputs known not to match.
    {where, inputs_where} =
      case Enum.reject(opts[:where] || [], &is_nil/1) do
        [] ->
          {[], []}

        wheres ->
          where = Enum.map_intersperse(wheres, " AND ", &["(", &1, ")"])
          {[" WHERE ", where], [" WHERE (", where, ") IS NOT FALSE"]}
      end

    on =
      Enum.map_intersperse(keys, " AND ", fn {_sql, index} ->
        key = key_name(index)
        equal = ["r.", key, " = i.", key]

        # Not `IS NOT DISTINCT FROM`, which cannot use an index
        if Keyword.get(opts, :nils_distinct?, true) do
          equal
        else
          ["(", equal, " OR (r.", key, " IS NULL AND i.", key, " IS NULL))"]
        end
      end)

    sql =
      IO.iodata_to_binary([
        "SELECT i.__ash_index",
        Enum.map(sources, &[", r.", quote_name(&1)]),
        " FROM (SELECT __ash_index",
        key_columns,
        " FROM (",
        inputs_sql,
        ") AS inputs",
        inputs_where,
        ") AS i JOIN (SELECT ",
        Enum.map_intersperse(sources, ", ", &quote_name/1),
        key_columns,
        " FROM ",
        quoted_table,
        where,
        ") AS r ON ",
        on
      ])

    query_opts = Keyword.merge([source: table], opts[:query_opts] || [])
    %{rows: rows} = repo.query!(sql, params, query_opts)

    records =
      load_returned_rows(
        repo,
        resource,
        Enum.map(rows, &tl/1),
        %{sources: sources, action: nil},
        %{source: table, prefix: prefix}
      )

    rows |> Enum.map(&hd/1) |> Enum.zip(records)
  end

  defp key_name(index), do: "__ash_key_#{index}"

  # `UNION ALL` with an empty select from the table itself gives every parameter the type and
  # collation of the column it is compared with, so there are no casts to get wrong. Queries have
  # types of their own, which could change the type of the whole column, so those are cast to the
  # type of the attribute.
  defp build_inputs(repo, resource, quoted_table, inputs, fields) do
    dumper = resource.__schema__(:dump)
    adapter = repo.__adapter__()

    {rows_sql, {params, _counter}} =
      Enum.map_reduce(inputs, {[], 0}, fn {index, attributes}, acc ->
        {cells, acc} =
          Enum.map_reduce(fields, acc, fn field, acc ->
            case attributes do
              %{^field => value} ->
                {_source, type, _writable} = Map.fetch!(dumper, field)
                value = cast_query(value, column_type(resource, field))
                {sql, acc} = build_cell(repo, adapter, resource, field, type, value, acc)
                {[", ", sql], acc}

              %{} ->
                {", NULL", acc}
            end
          end)

        {[" UNION ALL SELECT ", Integer.to_string(index), cells], acc}
      end)

    header = Enum.map(fields, &[", ", quote_name(db_column(resource, &1))])

    {[
       "SELECT NULL::integer AS __ash_index",
       header,
       " FROM ",
       quoted_table,
       " WHERE false",
       rows_sql
     ], params |> Enum.reverse() |> Enum.concat()}
  end

  defp cast_query(%Ecto.Query{} = query, type) do
    update_in(query.select.expr, &{:type, [], [&1, type]})
  end

  defp cast_query(value, _type), do: value

  # Renders a value as SQL, accumulating its parameters as `build_values/3` describes.
  defp build_cell(repo, _adapter, _resource, _field, _type, %Ecto.Query{} = query, acc) do
    {params, counter} = acc
    {sql, query_params} = repo.to_sql(:all, query, counter: counter)
    {["(", sql, ")"], {[query_params | params], counter + length(query_params)}}
  end

  defp build_cell(_repo, adapter, resource, field, type, value, {params, counter}) do
    {"$#{counter + 1}", {[[dump!(adapter, resource, field, type, value)] | params], counter + 1}}
  end

  defp do_insert_all(repo, resource, entries, opts) do
    table = Keyword.fetch!(opts, :table)
    prefix = opts[:prefix] || repo.default_options(:insert_all)[:prefix]

    # 1. (cols) VALUES ($1, $2, DEFAULT), ... -- values dumped through the resource's Ecto schema.
    {header, values_sql, values_params, counter} = build_values(repo, resource, entries)

    # 2. ON CONFLICT (<target>) DO UPDATE SET <set> [WHERE <cond>] -- rendered by Ecto from the
    #    on_conflict query, just as `repo.insert_all/3` does.
    {on_conflict_sql, on_conflict_params, target_alias} =
      build_on_conflict(
        repo,
        resource,
        Keyword.fetch!(opts, :on_conflict),
        Keyword.fetch!(opts, :conflict_target),
        prefix,
        counter
      )

    {returning_sql, returning_fields} =
      build_returning(opts[:returning], repo, resource, target_alias)

    sql =
      IO.iodata_to_binary([
        "INSERT INTO ",
        quote_table(prefix, table),
        " AS ",
        target_alias,
        " (",
        Enum.map_join(header, ", ", &quote_name/1),
        ") VALUES ",
        values_sql,
        on_conflict_sql,
        returning_sql
      ])

    params = values_params ++ on_conflict_params

    query_opts =
      Keyword.merge(
        [source: table, cache_statement: "ash_postgres_upsert_#{table}"],
        opts[:query_opts] || []
      )

    result =
      try do
        repo.query!(sql, params, query_opts)
      rescue
        e in Postgrex.Error ->
          if returning_fields[:action] && xmax_missing?(e) do
            reraise xmax_missing_message(repo, resource, table), __STACKTRACE__
          else
            reraise e, __STACKTRACE__
          end
      end

    count = if is_list(result.rows), do: length(result.rows), else: result.num_rows

    {count,
     load_returned_rows(repo, resource, result.rows, returning_fields, %{
       source: table,
       prefix: prefix
     })}
  end

  # Renders `(...), (...)` with one `$n` per provided value (dumped via the schema's Ecto types),
  # `DEFAULT` for columns an entry does not set, and `(SELECT ...)` for `Ecto.Query` values.
  # Mirrors `Ecto.Repo.Schema.insert_all/5`, so database defaults apply exactly as they would
  # through `repo.insert_all/3`.
  defp build_values(repo, resource, entries) do
    dumper = resource.__schema__(:dump)
    adapter = repo.__adapter__()

    fields = entries |> Enum.flat_map(&Map.keys/1) |> Enum.uniq()

    columns =
      Enum.map(fields, fn field ->
        case dumper do
          %{^field => {source, type, writable}} when writable != :never ->
            {field, source, type}

          %{} ->
            raise ArgumentError,
                  "unknown field `#{inspect(field)}` in #{inspect(resource)} given to upsert. " <>
                    "Unwritable fields, such as virtual and read only fields, are not supported."
        end
      end)

    # `counter` is the number of parameters rendered so far, so the next placeholder is
    # `$counter+1` (the same convention `Ecto.Adapters.SQL.to_sql/4` uses for `:counter`).
    # `params` accumulates reversed groups of parameters; a group is a list so that array values
    # stay intact when the groups are concatenated.
    {rows_sql, {params, counter}} =
      Enum.map_reduce(entries, {[], 0}, fn entry, {params, counter} ->
        {cells, {params, counter}} =
          Enum.map_reduce(columns, {params, counter}, fn {field, _source, type}, acc ->
            case Map.fetch(entry, field) do
              :error -> {"DEFAULT", acc}
              {:ok, value} -> build_cell(repo, adapter, resource, field, type, value, acc)
            end
          end)

        {["(", Enum.intersperse(cells, ","), ")"], {params, counter}}
      end)

    header = Enum.map(columns, fn {_field, source, _type} -> source end)
    params = params |> Enum.reverse() |> Enum.concat()

    {header, Enum.intersperse(rows_sql, ","), params, counter}
  end

  defp dump!(adapter, resource, field, type, value) do
    case Ecto.Type.adapter_dump(adapter, type, value) do
      {:ok, value} ->
        value

      :error ->
        raise Ecto.ChangeError,
              "value `#{inspect(value)}` for `#{inspect(resource)}.#{field}` " <>
                "in `upsert` does not match type #{Ecto.Type.format(type)}"
    end
  end

  # `UPDATE "table" AS <alias> SET <set> [WHERE <cond>]` -> ` ON CONFLICT <target> DO UPDATE SET
  # <set> [WHERE <cond>]`. The prefix is applied to the query as `repo.insert_all/3` does, so any
  # subqueries in the SET/WHERE expressions resolve against the same schema as the target table.
  defp build_on_conflict(repo, resource, %Ecto.Query{} = query, conflict_target, prefix, counter) do
    query = if prefix, do: %{query | prefix: prefix}, else: query

    {sql, params} = repo.to_sql(:update_all, query, counter: counter)
    {before_set, set_and_where} = split_sql_keyword!(sql, "SET")

    on_conflict_sql = [
      " ON CONFLICT ",
      render_conflict_target(resource, conflict_target),
      " DO UPDATE SET ",
      String.trim(set_and_where)
    ]

    {on_conflict_sql, params, read_trailing_alias(before_set)}
  end

  defp render_conflict_target(_resource, {:unsafe_fragment, fragment}), do: fragment

  defp render_conflict_target(resource, fields) when is_list(fields) do
    ["(", Enum.map_join(fields, ", ", &quote_name(db_column(resource, &1))), ")"]
  end

  defp build_returning(nil, _repo, _resource, _target_alias), do: {"", nil}
  defp build_returning(false, _repo, _resource, _target_alias), do: {"", nil}

  defp build_returning(fields, repo, resource, target_alias) do
    fields =
      case fields do
        true -> resource.__schema__(:fields)
        fields when is_list(fields) -> fields
      end

    sources = Enum.map(fields, &db_column(resource, &1))

    col_sql = Enum.map_join(sources, ", ", &"#{target_alias}.#{quote_name(&1)}")

    # Views have no system columns, and compatible databases may not provide `xmax`.
    # In either case, return the requested fields without `:upsert_action` metadata.
    if AshPostgres.DataLayer.Info.view?(resource) || !repo.include_upsert_action?() do
      {" RETURNING " <> col_sql, %{sources: sources, action: nil}}
    else
      {" RETURNING " <> col_sql <> ", (#{target_alias}.xmax = 0)",
       %{sources: sources, action: :from_inserted_flag}}
    end
  end

  defp xmax_missing?(%Postgrex.Error{postgres: %{code: :undefined_column, message: message}}) do
    String.contains?(message, "xmax")
  end

  defp xmax_missing?(_), do: false

  defp xmax_missing_message(repo, resource, table) do
    """
    Cannot determine `:upsert_action` metadata for #{inspect(resource)}: `#{table}` has no `xmax` system column.

    If the resource is backed by a view, declare it with `view? true` in its `postgres` section:

        postgres do
          table #{inspect(table)}
          view? true
        end

    If the database does not provide `xmax`, disable action metadata in #{inspect(repo)}:

        def include_upsert_action?, do: false

    In either case, upserts still return ordinary record fields, but carry no `:upsert_action` metadata.
    """
  end
end
