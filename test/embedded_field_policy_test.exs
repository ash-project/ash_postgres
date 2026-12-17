# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.EmbeddedFieldPolicyTest do
  use AshPostgres.RepoCase, async: true

  import Ash.Expr, only: [calc: 1]

  defmodule Author do
    @moduledoc false
    use Ash.Resource,
      domain: AshPostgres.EmbeddedFieldPolicyTest.Domain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    postgres do
      table("authors")
      repo(AshPostgres.TestRepo)
    end

    attributes do
      uuid_primary_key(:id)
      attribute(:first_name, :string, public?: true)
      attribute(:bio, AshPostgres.Test.Bio, public?: true)
    end

    actions do
      defaults([:read, create: [:first_name, :bio]])
    end

    policies do
      policy action_type(:read) do
        authorize_if(always())
      end
    end

    field_policies do
      field_policy :first_name do
        authorize_if(always())
      end

      field_policy :bio do
        authorize_if(actor_attribute_equals(:editor, true))
      end
    end
  end

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      resource(Author)
    end
  end

  setup do
    for {name, title} <- [{"Bob", "Artist"}, {"Ann", "Writer"}] do
      Ash.create!(Author, %{first_name: name, bio: %{title: title}}, authorize?: false)
    end

    :ok
  end

  test "filtering by the title in a forbidden bio matches no authors" do
    query = Ash.Query.filter_input(Author, %{bio: %{at_path: [:title], eq: "Writer"}})

    assert names(query, %{editor: true}) == ["Ann"]
    assert names(query, %{editor: false}) == []
  end

  test "sorting by the title in a forbidden bio leaves the authors in first name order" do
    # The sort is an anonymous calculation. Mark the bio reference as input so
    # Ash applies its field policy before translating the path to SQL.
    bio = %Ash.Query.Ref{attribute: :bio, input?: true}
    title = %{calc(get_path(^bio, [:title])) | authorize?: true}
    query = Ash.Query.sort(Author, [{title, :asc}, {:first_name, :asc}])

    assert names(query, %{editor: true}) == ["Bob", "Ann"]
    assert names(query, %{editor: false}) == ["Ann", "Bob"]
  end

  defp names(query, actor) do
    query |> Ash.read!(actor: actor, authorize?: true) |> Enum.map(& &1.first_name)
  end
end
