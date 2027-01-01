# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.MigrationGenerator.Operation do
  @moduledoc false

  defmodule Helper do
    @moduledoc false
    def join(list),
      do:
        list
        |> List.flatten()
        |> Enum.reject(&is_nil/1)
        |> Enum.join(", ")
        |> String.replace(", )", ")")

    def maybe_add_default("nil"), do: nil
    def maybe_add_default(value), do: "default: #{value}"

    def maybe_add_primary_key(true), do: "primary_key: true"
    def maybe_add_primary_key(_), do: nil

    def maybe_add_null(false), do: "null: false"
    def maybe_add_null(_), do: nil

    def maybe_add_prefix(nil), do: nil
    def maybe_add_prefix(prefix), do: "prefix: #{prefix}"

    def in_quotes(nil), do: nil
    def in_quotes(value), do: "\"#{value}\""

    def as_atom(value) when is_atom(value), do: Macro.inspect_atom(:remote_call, value)
    # sobelow_skip ["DOS.StringToAtom"]
    def as_atom(value), do: Macro.inspect_atom(:remote_call, String.to_atom(value))

    def option(key, value) when key in [:nulls_distinct, "nulls_distinct"] do
      if !value do
        "#{as_atom(key)}: #{inspect(value)}"
      end
    end

    def option(key, value) do
      if value do
        "#{as_atom(key)}: #{inspect(value)}"
      end
    end

    def on_delete(%{on_delete: {:nilify, columns}}) when is_list(columns) do
      "on_delete: {:nilify, #{inspect(columns)}}"
    end

    def on_delete(%{on_delete: on_delete}) when on_delete in [:delete, :nilify] do
      "on_delete: :#{on_delete}_all"
    end

    def on_delete(%{on_delete: on_delete}) when is_atom(on_delete) and not is_nil(on_delete) do
      "on_delete: :#{on_delete}"
    end

    def on_delete(_), do: nil

    def on_update(%{on_update: on_update}) when on_update in [:update, :nilify] do
      "on_update: :#{on_update}_all"
    end

    def on_update(%{on_update: on_update}) when is_atom(on_update) and not is_nil(on_update) do
      "on_update: :#{on_update}"
    end

    def on_update(_), do: nil

    def reference_type(
          %{type: :integer},
          %{destination_attribute_generated: true, destination_attribute_default: "nil"}
        ) do
      :bigint
    end

    def reference_type(%{type: :identity}, _), do: :identity

    def reference_type(%{type: :integer, default: "nil", generated?: true}, _), do: :bigserial

    def reference_type(%{type: type}, _), do: type

    def with_match(reference, source_attribute \\ nil) do
      case tenant_match_pair(reference, source_attribute) do
        nil ->
          explicit_with_match(reference)

        {source, destination} ->
          with_targets =
            (reference.match_with || %{})
            |> Enum.reject(fn {key, _} -> key == source end)
            |> Enum.concat([{source, destination}])
            |> with_targets()

          # Defaults to `match: :full`; the verifier only allows other match types
          # on primary key references.
          join([with_targets, match_type(reference.match_type || :full)])
      end
    end

    @doc "The tenant column pair implicitly added to a foreign key, if any."
    def tenant_match_pair(
          %{
            destination_attribute: reference_attribute,
            multitenancy: %{strategy: :attribute, attribute: destination_attribute}
          } = reference,
          source_attribute
        )
        when not is_nil(source_attribute) and reference_attribute != destination_attribute do
      # Non-primary-key destinations always include the tenant column.
      # Primary-key destinations only do so when match_tenant?: true (opt-in).
      if !Map.get(reference, :primary_key?, false) or Map.get(reference, :match_tenant?) do
        {source_attribute, destination_attribute}
      end
    end

    def tenant_match_pair(_, _), do: nil

    defp explicit_with_match(reference) do
      with_targets = with_targets(reference.match_with)
      match_type = match_type(reference.match_type)

      if with_targets != nil or match_type != nil do
        join([with_targets, match_type])
      else
        nil
      end
    end

    def with_targets(targets) when is_map(targets) or is_list(targets) do
      targets_string =
        targets
        |> Enum.map_join(", ", fn {source, destination} ->
          "#{as_atom(source)}: :#{as_atom(destination)}"
        end)

      "with: [#{targets_string}]"
    end

    def with_targets(_), do: nil

    def match_type(type) when type in [:simple, :partial, :full] do
      "match: :#{type}"
    end

    def match_type(_), do: nil

    def index_keys(keys, all_tenants?, multitenancy) do
      if multitenancy.strategy == :attribute and not all_tenants? do
        Enum.uniq([multitenancy.attribute | keys])
      else
        keys
      end
    end

    def maybe_add_precision(nil), do: nil
    def maybe_add_precision(precision), do: "precision: #{precision}"

    def maybe_add_scale(nil), do: nil
    def maybe_add_scale(scale), do: "scale: #{scale}"
  end

  defmodule CreateTable do
    @moduledoc false
    defstruct [:table, :schema, :multitenancy, :old_multitenancy, :repo, :create_table_options]
  end

  defmodule DropTable do
    @moduledoc false
    defstruct [:table, :schema, :multitenancy, :repo]
  end

  defmodule RenameTable do
    @moduledoc false
    defstruct [:old_table, :table, :schema, :multitenancy, :repo, no_phase: true]

    import Helper, only: [as_atom: 1]

    def up(%{
          old_table: old_table,
          table: new_table,
          schema: schema,
          multitenancy: multitenancy
        }) do
      {old_table_expr, new_table_expr} =
        table_expressions(old_table, new_table, schema, multitenancy)

      "rename #{old_table_expr}, to: #{new_table_expr}"
    end

    def down(%{
          old_table: old_table,
          table: new_table,
          schema: schema,
          multitenancy: multitenancy
        }) do
      {old_table_expr, new_table_expr} =
        table_expressions(old_table, new_table, schema, multitenancy)

      # Reverse the direction for the down migration
      "rename #{new_table_expr}, to: #{old_table_expr}"
    end

    defp table_expressions(old_table, new_table, schema, multitenancy) do
      case multitenancy.strategy do
        :context ->
          {
            "table(:#{as_atom(old_table)}, prefix: prefix())",
            "table(:#{as_atom(new_table)}, prefix: prefix())"
          }

        _ ->
          prefix_opt =
            if schema do
              ~s[, prefix: "#{schema}"]
            else
              ""
            end

          {
            "table(:#{as_atom(old_table)}#{prefix_opt})",
            "table(:#{as_atom(new_table)}#{prefix_opt})"
          }
      end
    end
  end

  defmodule MoveTableSchema do
    @moduledoc false
    defstruct [:table, :schema, :old_schema, :new_schema, :repo, :multitenancy, no_phase: true]

    def up(%{table: table, old_schema: old_schema, new_schema: new_schema, repo: repo}) do
      # Moving into a configured schema may require creating it first.
      create_schema =
        if new_schema && repo.create_schemas_in_migrations?() do
          "execute(\"CREATE SCHEMA IF NOT EXISTS #{new_schema}\")\n\n"
        else
          ""
        end

      create_schema <> move_schema_statement(table, old_schema, new_schema)
    end

    def down(%{table: table, old_schema: old_schema, new_schema: new_schema}) do
      move_schema_statement(table, new_schema, old_schema)
    end

    defp move_schema_statement(table, from_schema, to_schema) do
      # A nil Ash schema means Postgres' default public schema.
      target_schema = to_schema || "public"

      sql =
        "ALTER TABLE #{qualified_table_name(table, from_schema)} SET SCHEMA #{quoted_identifier(target_schema)}"

      "execute(#{inspect(sql)})"
    end

    defp qualified_table_name(table, nil), do: quoted_identifier(table)

    defp qualified_table_name(table, schema) do
      "#{quoted_identifier(schema)}.#{quoted_identifier(table)}"
    end

    defp quoted_identifier(identifier) do
      escaped =
        identifier
        |> to_string()
        |> String.replace(~s("), ~s(""))

      ~s("#{escaped}")
    end
  end

  defmodule AddAttribute do
    @moduledoc false
    defstruct [:attribute, :table, :schema, :multitenancy, :old_multitenancy]

    import Helper

    def up(%{
          multitenancy: %{strategy: :attribute, attribute: source_attribute},
          attribute:
            %{
              references:
                %{
                  table: table,
                  destination_attribute: reference_attribute,
                  schema: destination_schema,
                  multitenancy: %{strategy: :attribute}
                } = reference
            } = attribute
        }) do
      with_match = with_match(reference, source_attribute)

      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      [
        "add #{inspect(attribute.source)}",
        "references(:#{as_atom(table)}",
        [
          "column: #{inspect(reference_attribute)}",
          with_match,
          "name: #{inspect(reference.name)}",
          "type: #{inspect(reference_type(attribute, reference))}",
          option("prefix", destination_schema),
          on_delete(reference),
          on_update(reference)
        ],
        ")",
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          multitenancy: %{strategy: :context},
          attribute:
            %{
              references:
                %{
                  table: table,
                  destination_attribute: destination_attribute,
                  schema: destination_schema,
                  multitenancy: %{strategy: :attribute}
                } = reference
            } = attribute
        }) do
      with_match = with_match(reference)

      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      [
        "add #{inspect(attribute.source)}",
        "references(:#{as_atom(table)}",
        [
          "column: #{inspect(destination_attribute)}",
          with_match,
          option("prefix", destination_schema),
          "name: #{inspect(reference.name)}",
          "type: #{inspect(reference_type(attribute, reference))}",
          on_delete(reference),
          on_update(reference)
        ],
        ")",
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          multitenancy: %{strategy: :attribute},
          attribute:
            %{
              references: %{
                multitenancy: %{strategy: :context}
              }
            } = attribute
        }) do
      size =
        if attribute.size do
          "size: #{attribute.size}"
        end

      [
        "add #{inspect(attribute.source)}",
        inspect(attribute.type),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          multitenancy: %{strategy: nil},
          attribute:
            %{
              references: %{
                multitenancy: %{strategy: :context}
              }
            } = attribute
        }) do
      size =
        if attribute.size do
          "size: #{attribute.size}"
        end

      [
        "add #{inspect(attribute.source)}",
        inspect(attribute.type),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          multitenancy: %{strategy: :context},
          attribute:
            %{
              references:
                %{
                  multitenancy: %{strategy: :context},
                  table: table,
                  destination_attribute: destination_attribute
                } = reference
            } = attribute
        }) do
      with_match = with_match(reference)

      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      [
        "add #{inspect(attribute.source)}",
        "references(:#{as_atom(table)}",
        [
          "column: #{inspect(destination_attribute)}",
          with_match,
          "name: #{inspect(reference.name)}",
          "type: #{inspect(reference_type(attribute, reference))}",
          "prefix: prefix()",
          size,
          maybe_add_precision(attribute[:precision]),
          maybe_add_scale(attribute[:scale]),
          on_delete(reference),
          on_update(reference)
        ],
        ")",
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          multitenancy: %{strategy: :context},
          schema: schema,
          attribute:
            %{
              references:
                %{
                  table: table,
                  schema: destination_schema,
                  destination_attribute: destination_attribute
                } = reference
            } = attribute
        }) do
      with_match = with_match(reference)

      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      destination_schema =
        if schema != destination_schema do
          destination_schema
        end

      [
        "add #{inspect(attribute.source)}",
        "references(:#{as_atom(table)}",
        [
          "column: #{inspect(destination_attribute)}",
          with_match,
          "name: #{inspect(reference.name)}",
          "type: #{inspect(reference_type(attribute, reference))}",
          option("prefix", destination_schema),
          on_delete(reference),
          on_update(reference)
        ],
        ")",
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{
          attribute:
            %{
              references:
                %{
                  table: table,
                  schema: destination_schema,
                  destination_attribute: destination_attribute
                } = reference
            } = attribute
        }) do
      with_match = with_match(reference)

      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      [
        "add #{inspect(attribute.source)}",
        "references(:#{as_atom(table)}",
        [
          "column: #{inspect(destination_attribute)}",
          with_match,
          "name: #{inspect(reference.name)}",
          "type: #{inspect(reference_type(attribute, reference))}",
          option("prefix", destination_schema),
          on_delete(reference),
          on_update(reference)
        ],
        ")",
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_default(attribute.default),
        maybe_add_primary_key(attribute.primary_key?),
        maybe_add_null(attribute.allow_nil?)
      ]
      |> join()
    end

    def up(%{attribute: %{type: :identity} = attribute}) do
      [
        "add #{inspect(attribute.source)}",
        ":identity",
        maybe_add_null(attribute.allow_nil?),
        maybe_add_primary_key(attribute.primary_key?)
      ]
      |> join()
    end

    def up(%{attribute: %{type: :bigint, default: "nil", generated?: true} = attribute}) do
      [
        "add #{inspect(attribute.source)}",
        ":bigserial",
        maybe_add_null(attribute.allow_nil?),
        maybe_add_primary_key(attribute.primary_key?)
      ]
      |> join()
    end

    def up(%{attribute: %{type: :integer, default: "nil", generated?: true} = attribute}) do
      [
        "add #{inspect(attribute.source)}",
        ":serial",
        maybe_add_null(attribute.allow_nil?),
        maybe_add_primary_key(attribute.primary_key?)
      ]
      |> join()
    end

    def up(%{attribute: attribute}) do
      size =
        if attribute[:size] do
          "size: #{attribute[:size]}"
        end

      [
        "add #{inspect(attribute.source)}",
        "#{inspect(attribute.type)}",
        maybe_add_null(attribute.allow_nil?),
        maybe_add_default(attribute.default),
        size,
        maybe_add_precision(attribute[:precision]),
        maybe_add_scale(attribute[:scale]),
        maybe_add_primary_key(attribute.primary_key?)
      ]
      |> join()
    end

    def down(
          %{
            attribute: attribute,
            table: table,
            multitenancy: multitenancy
          } = op
        ) do
      AshPostgres.MigrationGenerator.Operation.RemoveAttribute.up(%{
        op
        | attribute: attribute,
          table: table,
          multitenancy: multitenancy
      })
    end
  end

  defmodule AlterDeferrability do
    @moduledoc false
    defstruct [:table, :schema, :references, :direction, no_phase: true]

    defp prefix_name(name, prefix) do
      if prefix do
        "#{prefix}.#{name}"
      else
        name
      end
    end

    def up(%{
          direction: :up,
          schema: schema,
          table: table,
          references: %{name: name, deferrable: true}
        }) do
      "execute(\"ALTER TABLE #{prefix_name(table, schema)} ALTER CONSTRAINT #{name} DEFERRABLE INITIALLY IMMEDIATE\");"
    end

    def up(%{
          direction: :up,
          schema: schema,
          table: table,
          references: %{name: name, deferrable: :initially}
        }) do
      "execute(\"ALTER TABLE #{prefix_name(table, schema)} ALTER CONSTRAINT #{name} DEFERRABLE INITIALLY DEFERRED\");"
    end

    def up(%{direction: :up, schema: schema, table: table, references: %{name: name}}) do
      "execute(\"ALTER TABLE #{prefix_name(table, schema)} ALTER CONSTRAINT #{name} NOT DEFERRABLE\");"
    end

    def up(_), do: ""

    def down(%{direction: :down} = data), do: up(%{data | direction: :up})
    def down(_), do: ""
  end

  defmodule AlterAttribute do
    @moduledoc false
    defstruct [
      :old_attribute,
      :new_attribute,
      :table,
      :schema,
      :multitenancy,
      :old_multitenancy
    ]

    import Helper

    defp alter_opts(attribute, old_attribute) do
      primary_key =
        cond do
          attribute.primary_key? and !old_attribute.primary_key? ->
            ", primary_key: true"

          old_attribute.primary_key? and !attribute.primary_key? ->
            ", primary_key: false"

          true ->
            nil
        end

      default =
        if !renders_as_serial?(attribute) && attribute.default != old_attribute.default do
          if is_nil(attribute.default) do
            ", default: nil"
          else
            ", default: #{attribute.default}"
          end
        end

      null =
        if attribute.allow_nil? != old_attribute.allow_nil? do
          ", null: #{attribute.allow_nil?}"
        end

      size =
        if attribute[:size] &&
             (Map.get(attribute, :size) != Map.get(old_attribute, :size) ||
                attribute.type != old_attribute.type) do
          ", size: #{attribute.size}"
        end

      precision =
        if Map.get(attribute, :precision) != Map.get(old_attribute, :precision) do
          if attribute.precision do
            ", precision: #{attribute.precision}"
          end
        end

      scale =
        if Map.get(attribute, :scale) != Map.get(old_attribute, :scale) do
          if attribute.scale do
            ", scale: #{attribute.scale}"
          end
        end

      "#{null}#{default}#{size}#{precision}#{scale}#{primary_key}"
    end

    def up(%{
          multitenancy: multitenancy,
          old_attribute: old_attribute,
          new_attribute: attribute,
          schema: schema
        }) do
      type_or_reference =
        if AshPostgres.MigrationGenerator.has_reference?(multitenancy, attribute) and
             Map.get(old_attribute, :references) != Map.get(attribute, :references) do
          reference(multitenancy, attribute, schema)
        else
          if attribute.type == :identity do
            ":identity"
          else
            inspect(attribute.type)
          end
        end

      "modify #{inspect(attribute.source)}, #{type_or_reference}#{alter_opts(attribute, old_attribute)}"
    end

    defp reference(
           %{strategy: :context},
           %{
             references:
               %{
                 multitenancy: %{strategy: :context},
                 table: table,
                 destination_attribute: destination_attribute
               } = reference
           } = attribute,
           _schema
         ) do
      with_match = with_match(reference)

      join([
        "references(:#{as_atom(table)}, column: #{inspect(destination_attribute)}",
        with_match,
        "name: #{inspect(reference.name)}",
        "type: #{inspect(reference_type(attribute, reference))}",
        "prefix: prefix()",
        on_delete(reference),
        on_update(reference),
        ")"
      ])
    end

    defp reference(
           %{strategy: :attribute, attribute: source_attribute},
           %{
             references:
               %{
                 multitenancy: %{strategy: :attribute},
                 table: table,
                 schema: destination_schema,
                 destination_attribute: reference_attribute
               } = reference
           } = attribute,
           schema
         ) do
      destination_schema =
        if schema != destination_schema do
          destination_schema
        end

      with_match = with_match(reference, source_attribute)

      join([
        "references(:#{as_atom(table)}, column: #{inspect(reference_attribute)}",
        with_match,
        "name: #{inspect(reference.name)}",
        "type: #{inspect(reference_type(attribute, reference))}",
        option("prefix", destination_schema),
        on_delete(reference),
        on_update(reference),
        ")"
      ])
    end

    defp reference(
           %{strategy: :context},
           %{
             references:
               %{
                 table: table,
                 destination_attribute: destination_attribute,
                 schema: destination_schema
               } = reference
           } = attribute,
           schema
         ) do
      with_match = with_match(reference)

      destination_schema =
        if schema != destination_schema do
          destination_schema
        end

      join([
        "references(:#{as_atom(table)}, column: #{inspect(destination_attribute)}",
        with_match,
        "name: #{inspect(reference.name)}",
        "type: #{inspect(reference_type(attribute, reference))}",
        option("prefix", destination_schema),
        on_delete(reference),
        on_update(reference),
        ")"
      ])
    end

    defp reference(
           _,
           %{
             references:
               %{
                 table: table,
                 destination_attribute: destination_attribute,
                 schema: destination_schema
               } = reference
           } = attribute,
           schema
         ) do
      with_match = with_match(reference)

      destination_schema =
        if schema != destination_schema do
          destination_schema
        end

      join([
        "references(:#{as_atom(table)}, column: #{inspect(destination_attribute)}",
        with_match,
        "name: #{inspect(reference.name)}",
        "type: #{inspect(reference_type(attribute, reference))}",
        option("prefix", destination_schema),
        on_delete(reference),
        on_update(reference),
        ")"
      ])
    end

    def down(op) do
      up(%{
        op
        | old_attribute: op.new_attribute,
          new_attribute: Map.put(op.old_attribute, :source, op.new_attribute.source),
          old_multitenancy: op.multitenancy,
          multitenancy: op.old_multitenancy
      })
    end

    def serial_transition(%{
          old_attribute: old_attribute,
          new_attribute: new_attribute
        }) do
      case {renders_as_serial?(old_attribute), renders_as_serial?(new_attribute)} do
        {true, false} -> :remove
        {false, true} -> :add
        {same, same} -> nil
      end
    end

    def serial_sequence_statement(operation) do
      schema = schema_expression(operation)
      table = sql_literal(operation.table)
      column = sql_literal(operation.new_attribute.source)
      drop_sequence = drop_serial_sequence_sql(schema, table, column)
      restore_sequence = restore_serial_sequence_sql(schema, table, column)

      case serial_transition(operation) do
        :remove ->
          %{code?: false, up: drop_sequence, down: restore_sequence}

        :add ->
          %{code?: false, up: restore_sequence, down: drop_sequence}
      end
    end

    # Snapshot defaults are serialized expressions. "nil" means that no explicit
    # default replaces the sequence default generated by :bigserial.
    defp renders_as_serial?(%{
           type: :bigint,
           default: "nil",
           generated?: true
         }),
         do: true

    defp renders_as_serial?(_), do: false

    defp schema_expression(%{multitenancy: %{strategy: :context}}) do
      ~S['#{String.replace(prefix(), "'", "''")}']
    end

    defp schema_expression(%{schema: schema}), do: sql_literal(schema || "public")

    defp drop_serial_sequence_sql(schema, table, column) do
      """
      DO $$
      BEGIN
        EXECUTE format(
          'DROP SEQUENCE %s',
          pg_get_serial_sequence(format('%I.%I', #{schema}, #{table}), #{column})
        );
      END
      $$;
      """
    end

    defp restore_serial_sequence_sql(schema, table, column) do
      """
      DO $$
      DECLARE sequence_name text := format('%I.%I', #{schema}, #{table} || '_' || #{column} || '_seq');
      BEGIN
        EXECUTE format('CREATE SEQUENCE %s AS bigint', sequence_name);
        EXECUTE format('ALTER SEQUENCE %s OWNED BY %I.%I.%I', sequence_name, #{schema}, #{table}, #{column});
        EXECUTE format(
          'SELECT setval(%L::regclass, COALESCE(MAX(%I), 1), MAX(%I) IS NOT NULL) FROM %I.%I',
          sequence_name, #{column}, #{column}, #{schema}, #{table}
        );
        EXECUTE format(
          'ALTER TABLE %I.%I ALTER COLUMN %I SET DEFAULT nextval(%L::regclass)',
          #{schema}, #{table}, #{column}, sequence_name
        );
      END
      $$;
      """
    end

    defp sql_literal(value) do
      escaped_value = value |> to_string() |> String.replace("'", "''")
      "'#{escaped_value}'"
    end
  end

  defmodule SerialSequenceTransition do
    @moduledoc false
    defstruct [:table, :schema, :column, :transition, :statement, no_phase: true]

    alias AshPostgres.MigrationGenerator.Operation.AddCustomStatement

    def up(%{statement: statement}) do
      AddCustomStatement.up(%{statement: statement})
    end

    def down(%{statement: statement}) do
      AddCustomStatement.down(%{statement: statement})
    end
  end

  defmodule DropForeignKey do
    @moduledoc false
    # We only run this migration in one direction, based on the input
    # This is because the creation of a foreign key is handled by `references/3`
    # We only need to drop it before altering an attribute with `references/3`
    defstruct [:attribute, :schema, :table, :multitenancy, :direction, no_phase: true]

    import Helper

    def up(%{table: table, schema: schema, attribute: %{references: reference}, direction: :up}) do
      "drop constraint(:#{as_atom(table)}, #{join([inspect(reference.name), option("prefix", schema)])})"
    end

    def up(_) do
      ""
    end

    def down(%{
          table: table,
          schema: schema,
          attribute: %{references: reference},
          direction: :down
        }) do
      "drop constraint(:#{as_atom(table)}, #{join([inspect(reference.name), option("prefix", schema)])})"
    end

    def down(_) do
      ""
    end
  end

  defmodule RenameAttribute do
    @moduledoc false
    defstruct [
      :old_attribute,
      :new_attribute,
      :table,
      :schema,
      :multitenancy,
      :old_multitenancy,
      no_phase: true
    ]

    import Helper

    def up(%{
          old_attribute: old_attribute,
          new_attribute: new_attribute,
          schema: schema,
          table: table
        }) do
      table_statement = join([":#{as_atom(table)}", option("prefix", schema)])

      "rename table(#{table_statement}), #{inspect(old_attribute.source)}, to: #{inspect(new_attribute.source)}"
    end

    def down(
          %{
            old_attribute: old_attribute,
            new_attribute: new_attribute
          } = data
        ) do
      up(%{data | new_attribute: old_attribute, old_attribute: new_attribute})
    end
  end

  defmodule RemoveAttribute do
    @moduledoc false
    defstruct [:attribute, :schema, :table, :multitenancy, :old_multitenancy, commented?: true]

    def up(%{attribute: attribute, commented?: true}) do
      """
      # Attribute removal has been commented out to avoid data loss. See the migration generator documentation for more
      # If you uncomment this, be sure to also uncomment the corresponding attribute *addition* in the `down` migration
      # remove #{inspect(attribute.source)}
      """
    end

    def up(%{attribute: attribute}) do
      "remove #{inspect(attribute.source)}"
    end

    def down(%{attribute: attribute, multitenancy: multitenancy, commented?: true}) do
      prefix = """
      # This is the `down` migration of the statement:
      #
      #     remove #{inspect(attribute.source)}
      #
      """

      contents =
        %AshPostgres.MigrationGenerator.Operation.AddAttribute{
          attribute: attribute,
          multitenancy: multitenancy
        }
        |> AshPostgres.MigrationGenerator.Operation.AddAttribute.up()
        |> String.split("\n")
        |> Enum.map_join("\n", &"# #{&1}")

      prefix <> "\n" <> contents
    end

    def down(%{attribute: attribute, multitenancy: multitenancy, table: table, schema: schema}) do
      AshPostgres.MigrationGenerator.Operation.AddAttribute.up(
        %AshPostgres.MigrationGenerator.Operation.AddAttribute{
          attribute: attribute,
          table: table,
          schema: schema,
          multitenancy: multitenancy
        }
      )
    end
  end

  defmodule AddUniqueIndex do
    @moduledoc false
    defstruct [
      :identity,
      :table,
      :schema,
      :multitenancy,
      :old_multitenancy,
      :temporal,
      citext_keys: [],
      no_phase: true,
      concurrently: false
    ]

    import Helper

    def up(
          %{
            identity: %{
              name: name,
              keys: keys,
              nils_distinct?: nils_distinct?,
              where: where,
              base_filter: base_filter,
              index_name: index_name,
              all_tenants?: all_tenants?
            },
            table: table,
            schema: schema,
            multitenancy: multitenancy
          } = op
        ) do
      keys = index_keys(keys, all_tenants?, multitenancy)

      index_name = index_name || "#{table}_#{name}_index"

      concurrently_option = if Map.get(op, :concurrently), do: "concurrently: true"

      plain =
        cond do
          base_filter && where ->
            where = "(#{where}) AND (#{base_filter})"

            "create unique_index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{join(["name: \"#{index_name}\"", option("prefix", schema), option("nulls_distinct", nils_distinct?), option("where", where), concurrently_option])})"

          base_filter ->
            # 3.0: escape `base_filter` here, as the other branches do through `option/2`.
            # Today it is written into a plain string as is: a `"` in `base_filter_sql` ends
            # the string and Elixir reinterprets backslash escapes and `#{`, so the same SQL
            # comes out differently here than with an identity `where`. See #876.
            base_filter = "(#{base_filter})"

            "create unique_index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], where: \"#{base_filter}\", #{join(["name: \"#{index_name}\"", option("prefix", schema), option("nulls_distinct", nils_distinct?), concurrently_option])})"

          where ->
            where = "(#{where})"

            "create unique_index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{join(["name: \"#{index_name}\"", option("prefix", schema), option("nulls_distinct", nils_distinct?), option("where", where), concurrently_option])})"

          true ->
            "create unique_index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{join(["name: \"#{index_name}\"", option("prefix", schema), option("nulls_distinct", nils_distinct?), concurrently_option])})"
        end

      case temporal_attribute(op) do
        nil ->
          plain

        period ->
          # Period-aware uniqueness: the same key values may recur across non-overlapping
          # periods (history), but never within a single instant. Enforced with a
          # `WITHOUT OVERLAPS`-style GiST exclusion (`key WITH =`, `period WITH &&`,
          # needs `btree_gist`).
          predicate =
            cond do
              base_filter && where -> "(#{where}) AND (#{base_filter})"
              base_filter -> "(#{base_filter})"
              where -> "(#{where})"
              true -> nil
            end

          citext_keys = op |> Map.get(:citext_keys, []) |> Enum.map(&to_string/1)

          # GiST has no operator class for citext, so compare it the way citext does.
          exclude_cols =
            Enum.map_join(keys, ", ", fn key ->
              if to_string(key) in citext_keys,
                do: "(lower(#{key}::text)) WITH =",
                else: "#{key} WITH ="
            end) <>
              ", #{period} WITH &&" <>
              if(op.temporal[:knowledge_attribute],
                do: ", #{op.temporal.knowledge_attribute} WITH &&",
                else: ""
              )

          where_sql = if predicate, do: " WHERE (#{predicate})", else: ""

          # 3.0: escape `predicate` and `exclude_cols` (from `identity_wheres_to_sql`,
          # `base_filter_sql` and `calculations_to_sql`) for the generated `execute("...")`.
          # Today they are written into it as is: a `"` ends the string and Elixir
          # reinterprets backslash escapes and `#{`, unlike the non-temporal branches,
          # which escape the same SQL through `option/2`. See #876.
          body =
            "ADD CONSTRAINT \\\"#{index_name}\\\" EXCLUDE USING gist (#{exclude_cols})#{where_sql}"

          alter_table(table, schema, multitenancy, body)
      end
    end

    def down(
          %{
            identity: %{
              name: name,
              keys: keys,
              index_name: index_name,
              all_tenants?: all_tenants?
            },
            table: table,
            schema: schema,
            multitenancy: multitenancy
          } = op
        ) do
      keys = index_keys(keys, all_tenants?, multitenancy)

      index_name = index_name || "#{table}_#{name}_index"

      plain =
        "drop_if_exists unique_index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{join(["name: \"#{index_name}\"", option("prefix", schema)])})"

      case temporal_attribute(op) do
        nil ->
          plain

        _period ->
          body = "DROP CONSTRAINT IF EXISTS \\\"#{index_name}\\\""

          alter_table(table, schema, multitenancy, body)
      end
    end

    defp temporal_attribute(%{temporal: %{strategy: :context, attribute: attribute}})
         when is_binary(attribute),
         do: attribute

    defp temporal_attribute(_), do: nil

    # An `execute("ALTER TABLE <qualified> <body>")` line, qualifying the table the same
    # way the temporal primary key does (context multitenancy -> runtime `prefix()`).
    defp alter_table(table, schema, multitenancy, body) do
      cond do
        multitenancy.strategy == :context ->
          "execute(\"ALTER TABLE \\\"\#{prefix()}\\\".\\\"#{table}\\\" #{body}\")"

        schema ->
          "execute(\"ALTER TABLE \\\"#{schema}\\\".\\\"#{table}\\\" #{body}\")"

        true ->
          "execute(\"ALTER TABLE \\\"#{table}\\\" #{body}\")"
      end
    end
  end

  defmodule AddCustomStatement do
    @moduledoc false
    defstruct [:statement, :table, :schema, no_phase: true]

    # 3.0: escape `up` and `down` in the generated `execute("""...""")` heredoc
    # when `code?` is false. Today they are written into it as is, so Elixir
    # reinterprets backslash escapes and `#{` in the SQL, and users escape it
    # themselves to compensate (see #876). `SerialSequenceTransition` also renders
    # through here and relies on `#{prefix()}` being interpolated at runtime.
    def up(%{statement: %{up: up, code?: false}}) do
      """
      execute(\"\"\"
      #{String.trim(up)}
      \"\"\")
      """
    end

    def up(%{statement: %{up: up, code?: true}}) do
      up
    end

    def down(%{statement: %{down: down, code?: false}}) do
      """
      execute(\"\"\"
      #{String.trim(down)}
      \"\"\")
      """
    end

    def down(%{statement: %{down: down, code?: true}}) do
      down
    end
  end

  defmodule RemoveCustomStatement do
    @moduledoc false
    defstruct [:statement, :table, :schema, no_phase: true]

    def up(%{statement: statement, table: table}) do
      AddCustomStatement.down(%AddCustomStatement{statement: statement, table: table})
    end

    def down(%{statement: statement, table: table}) do
      AddCustomStatement.up(%AddCustomStatement{statement: statement, table: table})
    end
  end

  defmodule AddCustomIndex do
    @moduledoc false
    defstruct [:table, :schema, :index, :base_filter, :multitenancy, no_phase: true]
    import Helper

    def up(%{
          index: index,
          table: table,
          schema: schema,
          base_filter: base_filter,
          multitenancy: multitenancy
        }) do
      keys =
        index.fields
        |> index_keys(index.all_tenants?, multitenancy)
        |> Enum.map(&AshPostgres.CustomIndex.field_for_migration/1)

      index =
        if index.include_base_filter? do
          case {index.where, base_filter} do
            {_where, nil} -> index
            {nil, base_filter} -> %{index | where: base_filter}
            {where, base_filter} -> %{index | where: base_filter <> " AND " <> where}
          end
        else
          index
        end

      opts =
        join([
          option(:name, index.name),
          option(:unique, index.unique),
          option(:concurrently, index.concurrently),
          option(:using, index.using),
          option(:prefix, index.prefix),
          option(:where, index.where),
          option(:include, index.include),
          option(:nulls_distinct, index.nulls_distinct),
          option(:prefix, schema)
        ])

      columns = Enum.join(keys, ", ")

      if opts == "" do
        "create index(:#{as_atom(table)}, [#{columns}])"
      else
        "create index(:#{as_atom(table)}, [#{columns}], #{opts})"
      end
    end

    def down(%{schema: schema, index: index, table: table, multitenancy: multitenancy}) do
      keys =
        index.fields
        |> index_keys(index.all_tenants?, multitenancy)
        |> Enum.map(&AshPostgres.CustomIndex.field_for_migration/1)

      opts =
        join([
          option(:name, index.name),
          option(:prefix, schema)
        ])

      columns = Enum.join(keys, ", ")

      if opts == "" do
        "drop_if_exists index(:#{as_atom(table)}, [#{columns}])"
      else
        "drop_if_exists index(:#{as_atom(table)}, [#{columns}], #{opts})"
      end
    end
  end

  defmodule AddReferenceIndex do
    @moduledoc false
    defstruct [:table, :schema, :source, :where, :multitenancy, no_phase: true]
    import Helper

    def up(%{
          source: source,
          table: table,
          schema: schema,
          where: where,
          multitenancy: multitenancy
        }) do
      keys =
        case multitenancy do
          %{strategy: :attribute, attribute: attribute} when attribute != source ->
            [attribute, source]

          _ ->
            [source]
        end

      opts =
        join([
          option(:prefix, schema),
          option(:where, where)
        ])

      if opts == "" do
        "create index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}])"
      else
        "create index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{opts})"
      end
    end

    def down(%{schema: schema, source: source, table: table, multitenancy: multitenancy}) do
      keys =
        case multitenancy do
          %{strategy: :attribute, attribute: attribute} when attribute != source ->
            [attribute, source]

          _ ->
            [source]
        end

      opts =
        join([
          option(:prefix, schema)
        ])

      if opts == "" do
        "drop_if_exists index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}])"
      else
        "drop_if_exists index(:#{as_atom(table)}, [#{Enum.map_join(keys, ", ", &inspect/1)}], #{opts})"
      end
    end
  end

  defmodule AddPrimaryKey do
    @moduledoc false
    defstruct [:schema, :table, :keys, :temporal, no_phase: true]

    def up(%{schema: schema, table: table, keys: keys, multitenancy: multitenancy} = op) do
      temporal? =
        match?(%{strategy: :context, attribute: attribute} when is_binary(attribute), op.temporal)

      key_clause =
        if temporal? && op.temporal[:knowledge_attribute],
          do: "CONSTRAINT \\\"#{table}_pkey\\\" EXCLUDE USING gist",
          else: "PRIMARY KEY"

      alter_for = fn key_string ->
        cond do
          multitenancy.strategy == :context ->
            "execute(\"ALTER TABLE \\\"\#{prefix()}\\\".\\\"#{table}\\\" ADD #{key_clause} (#{key_string})\")"

          schema ->
            "execute(\"ALTER TABLE \\\"#{schema}\\\".\\\"#{table}\\\" ADD #{key_clause} (#{key_string})\")"

          true ->
            "execute(\"ALTER TABLE \\\"#{table}\\\" ADD #{key_clause} (#{key_string})\")"
        end
      end

      plain_keys = Enum.join(keys, ", ")

      if temporal? do
        # Temporal primary key: the period column is checked for non-overlap
        # rather than equality (SQL:2011 / PG18+, `WITHOUT OVERLAPS`, backed by a
        # GiST exclusion constraint requiring `btree_gist` — enforced via
        # `installed_extensions`, see VerifyTemporal). Needs PG18+, which VerifyTemporal
        # requires of the repo's `min_pg_version/0`.
        if known = op.temporal[:knowledge_attribute] do
          equalities = Enum.map_join(keys, ", ", &"#{&1} WITH =")
          periods = "#{op.temporal.attribute} WITH &&, #{known} WITH &&"

          alter_for.("#{equalities}, #{periods}")
        else
          alter_for.(plain_keys <> ", #{op.temporal.attribute} WITHOUT OVERLAPS") <> "\n"
        end
      else
        alter_for.(plain_keys) <> "\n"
      end
    end

    def down(_) do
      ""
    end
  end

  defmodule AddPrimaryKeyDown do
    @moduledoc false
    defstruct [:schema, :table, :keys, :remove_old?, no_phase: true]

    def up(_) do
      ""
    end

    def down(%{
          schema: schema,
          table: table,
          remove_old?: remove_old?,
          keys: keys,
          multitenancy: multitenancy
        }) do
      keys = Enum.join(keys, ", ")

      cond do
        multitenancy.strategy == :context ->
          remove_old =
            if remove_old? do
              """
              execute("ALTER TABLE \\\"\#{prefix()}\\\".\\\"#{table}\\\" DROP constraint #{table}_pkey")
              """
            end

          """
          #{remove_old}
          execute("ALTER TABLE \\\"\#{prefix()}\\\".\\\"#{table}\\\" ADD PRIMARY KEY (#{keys})")
          """

        not is_nil(schema) ->
          remove_old =
            if remove_old? do
              """
              execute("ALTER TABLE \\\"#{schema}\\\".\\\"#{table}\\\" DROP constraint #{table}_pkey")
              """
            end

          """
          #{remove_old}
          execute("ALTER TABLE \\\"#{schema}\\\".\\\"#{table}\\\" ADD PRIMARY KEY (#{keys})")
          """

        true ->
          remove_old =
            if remove_old? do
              """
              execute("ALTER TABLE \\\"#{table}\\\" DROP constraint #{table}_pkey")
              """
            end

          """
          #{remove_old}
          execute("ALTER TABLE \\\"#{table}\\\" ADD PRIMARY KEY (#{keys})")
          """
      end
    end
  end

  defmodule AddTemporalForeignKey do
    @moduledoc false
    # A temporal (SQL:2011 `PERIOD`) foreign key. Ecto's `references/2` cannot
    # express `PERIOD`, so it is emitted as a raw `ALTER TABLE` after the tables
    # exist. Postgres temporal FKs support only `NO ACTION`.
    defstruct [
      :schema,
      :table,
      :name,
      :column,
      :source_period,
      :destination_schema,
      :destination_table,
      :destination_attribute,
      :destination_period,
      no_phase: true
    ]

    def up(op) do
      name = op.name || "#{op.table}_#{op.column}_tfkey"

      destination =
        if op.destination_schema do
          "\\\"#{op.destination_schema}\\\".\\\"#{op.destination_table}\\\""
        else
          "\\\"#{op.destination_table}\\\""
        end

      # PERIOD foreign keys need PG18+, which VerifyTemporal requires of the repo's
      # `min_pg_version/0`.
      """
      execute("ALTER TABLE \\\"#{op.table}\\\" ADD CONSTRAINT #{name} FOREIGN KEY (#{op.column}, PERIOD #{op.source_period}) REFERENCES #{destination} (#{op.destination_attribute}, PERIOD #{op.destination_period})")
      """
    end

    def down(op) do
      name = op.name || "#{op.table}_#{op.column}_tfkey"

      """
      execute("ALTER TABLE \\\"#{op.table}\\\" DROP CONSTRAINT #{name}")
      """
    end
  end

  defmodule RemovePrimaryKey do
    @moduledoc false
    defstruct [:schema, :table, :keys, no_phase: true]

    def up(%{schema: schema, table: table, old_multitenancy: multitenancy}) do
      cond do
        multitenancy.strategy == :context ->
          "drop constraint(#{inspect(table)}, \"#{table}_pkey\", prefix: prefix())"

        schema ->
          "drop constraint(#{inspect(table)}, \"#{table}_pkey\", prefix: \"#{schema}\")"

        true ->
          "drop constraint(#{inspect(table)}, \"#{table}_pkey\")"
      end
    end

    def down(_) do
      ""
    end
  end

  defmodule RemovePrimaryKeyDown do
    @moduledoc false
    defstruct [:schema, :table, commented?: false, no_phase: true]

    def up(_) do
      ""
    end

    def down(%{schema: schema, table: table, commented?: commented?, multitenancy: multitenancy}) do
      comment =
        if commented? do
          """
          # Primary key removal is dropped because a corresponding attribute removal
          # has been commented out. If you uncomment this, uncomment the attribute removal and vice versa.
          """
        else
          ""
        end

      cond do
        multitenancy.strategy == :context ->
          "#{comment}drop constraint(#{inspect(table)}, \"#{table}_pkey\", prefix: prefix())"

        schema ->
          "#{comment}drop constraint(#{inspect(table)}, \"#{table}_pkey\", prefix: \"#{schema}\")"

        true ->
          "#{comment}drop constraint(#{inspect(table)}, \"#{table}_pkey\")"
      end
    end
  end

  defmodule RemoveCustomIndex do
    @moduledoc false
    defstruct [
      :schema,
      :table,
      :index,
      :base_filter,
      :multitenancy,
      :old_multitenancy,
      no_phase: true
    ]

    import Helper

    def up(operation) do
      AddCustomIndex.down(%{operation | multitenancy: operation.old_multitenancy})
    end

    def down(operation) do
      AddCustomIndex.up(%{operation | multitenancy: operation.old_multitenancy})
    end
  end

  defmodule RemoveReferenceIndex do
    @moduledoc false
    defstruct [:schema, :table, :source, :where, :multitenancy, :old_multitenancy, no_phase: true]
    import Helper

    def up(operation) do
      AddReferenceIndex.down(%{operation | multitenancy: operation.old_multitenancy})
    end

    def down(operation) do
      AddReferenceIndex.up(%{operation | multitenancy: operation.old_multitenancy})
    end
  end

  defmodule RenameUniqueIndex do
    @moduledoc false
    defstruct [
      :new_identity,
      :old_identity,
      :table,
      :schema,
      :multitenancy,
      :old_multitenancy,
      no_phase: true
    ]

    defp prefix_name(name, prefix) do
      if prefix do
        "#{prefix}.#{name}"
      else
        name
      end
    end

    def up(%{
          old_identity: %{index_name: old_index_name, name: old_name},
          new_identity: %{index_name: new_index_name},
          schema: schema,
          table: table
        }) do
      old_index_name = old_index_name || "#{table}_#{old_name}_index"

      "execute(\"ALTER INDEX #{prefix_name(old_index_name, schema)} " <>
        "RENAME TO #{prefix_name(new_index_name, schema)}\")\n"
    end

    def down(%{
          old_identity: %{index_name: old_index_name, name: old_name},
          new_identity: %{index_name: new_index_name},
          schema: schema,
          table: table
        }) do
      old_index_name = old_index_name || "#{table}_#{old_name}_index"

      "execute(\"ALTER INDEX #{prefix_name(new_index_name, schema)} " <>
        "RENAME TO #{prefix_name(old_index_name, schema)}\")\n"
    end
  end

  defmodule RemoveUniqueIndex do
    @moduledoc false
    defstruct [:identity, :schema, :table, :multitenancy, :old_multitenancy, no_phase: true]

    import Helper

    def up(operation) do
      AddUniqueIndex.down(%{operation | multitenancy: operation.old_multitenancy})
    end

    def down(operation) do
      AddUniqueIndex.up(%{operation | multitenancy: operation.old_multitenancy})
    end
  end

  defmodule AddCheckConstraint do
    @moduledoc false
    defstruct [:table, :schema, :constraint, :multitenancy, :old_multitenancy, no_phase: true]

    import Helper

    def up(%{
          schema: schema,
          constraint: %{
            name: name,
            check: check,
            base_filter: base_filter
          },
          table: table
        }) do
      prefix = if schema, do: ", " <> option(:prefix, schema), else: ""

      # 3.0: escape `check` and `base_filter` in the generated migration, for example
      # with a `~S"""` heredoc. Today they are written into the `"""` heredoc as is, so
      # Elixir reinterprets backslash escapes and `#{` in the SQL, and users escape it
      # themselves to compensate (see #876). Escaping it changes what those users get.
      if base_filter do
        ~s'''
        create constraint(:#{as_atom(table)}, :#{as_atom(name)}, check: """
          (#{check}) OR NOT (#{base_filter})
        """#{prefix})
        '''
      else
        ~s'''
        create constraint(:#{as_atom(table)}, :#{as_atom(name)}, check: """
          #{check}
        """#{prefix})
        '''
      end
    end

    def down(%{
          constraint: %{name: name},
          schema: schema,
          table: table
        }) do
      "drop_if_exists constraint(:#{as_atom(table)}, #{join([":#{as_atom(name)}", option(:prefix, schema)])})"
    end
  end

  defmodule RemoveCheckConstraint do
    @moduledoc false
    defstruct [:table, :schema, :constraint, :multitenancy, :old_multitenancy, no_phase: true]

    import Helper

    def up(%{constraint: %{name: name}, schema: schema, table: table}) do
      "drop_if_exists constraint(:#{as_atom(table)}, #{join([":#{as_atom(name)}", option(:prefix, schema)])})"
    end

    def down(%{
          constraint: %{
            name: name,
            check: check,
            base_filter: base_filter
          },
          schema: schema,
          table: table
        }) do
      prefix = if schema, do: ", " <> option(:prefix, schema), else: ""

      # 3.0: escape `check` and `base_filter` here too; see `AddCheckConstraint.up/1`.
      if base_filter do
        ~s'''
        create constraint(:#{as_atom(table)}, :#{as_atom(name)}, check: """
          (#{check}) OR NOT (#{base_filter})
        """#{prefix})
        '''
      else
        ~s'''
        create constraint(:#{as_atom(table)}, :#{as_atom(name)}, check: """
          #{check}
        """#{prefix})
        '''
      end
    end
  end
end
