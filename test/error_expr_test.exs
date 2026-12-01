# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.ErrorExprTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.{Organization, Post, User}

  require Ash.Query
  import Ash.Expr

  test "exceptions in filters are treated as regular Ash exceptions" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "title"})
    |> Ash.create!()

    assert_raise Ash.Error.Invalid, ~r/this is bad!/, fn ->
      Post
      |> Ash.Query.filter(
        error(Ash.Error.Query.InvalidFilterValue, message: "this is bad!", value: 10)
      )
      |> Ash.read!()
    end
  end

  test "exceptions in calculations are treated as regular Ash exceptions" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "title"})
    |> Ash.create!()

    assert_raise Ash.Error.Invalid, ~r/this is bad!/, fn ->
      Post
      |> Ash.Query.calculate(
        :test,
        :string,
        expr(error(Ash.Error.Query.InvalidFilterValue, message: "this is bad!", value: 10))
      )
      |> Ash.read!()
      |> Enum.map(& &1.calculations)
    end
  end

  test "exceptions in calculations are treated as regular Ash exceptions in transactions" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "title"})
    |> Ash.create!()

    assert_raise Ash.Error.Invalid, ~r/this is bad!/, fn ->
      AshPostgres.TestRepo.transaction!(fn ->
        Post
        |> Ash.Query.calculate(
          :test,
          :string,
          expr(error(Ash.Error.Query.InvalidFilterValue, message: "this is bad!", value: 10))
        )
        |> Ash.read!()
        |> Enum.map(& &1.calculations)
      end)
    end
  end

  # The savepoint that turns a raised expression into a regular Ash error (rather than a raw
  # Postgrex error that aborts the transaction) must cover the upsert condition too, not just
  # the SET clause.
  test "exceptions raised by an upsert condition are treated as regular Ash exceptions" do
    id = Ash.UUID.generate()

    Post
    |> Ash.Changeset.for_create(:create, %{id: id, title: "title"})
    |> Ash.create!()

    result =
      Ash.bulk_create(
        [%{id: id, title: "title2"}],
        Post,
        :create,
        upsert?: true,
        upsert_fields: [:title],
        upsert_condition:
          expr(error(Ash.Error.Query.InvalidFilterValue, message: "this is bad!", value: 10)),
        return_errors?: true
      )

    assert %Ash.BulkResult{status: :error, errors: [error]} = result
    assert Exception.message(error) =~ "this is bad!"

    # The connection is still usable afterwards rather than left in an aborted-transaction state.
    assert Ash.count!(Post) == 1
  end

  # A refused read with `authorize_with: :error` raises in Postgres, which the data layer returns
  # as `{:error, :no_rollback, error}`. The page count must turn that into an error instead of
  # raising. The count only runs before the rows query when it can't run in a task (inside a
  # transaction, or with async disabled), so async is disabled to make that ordering deterministic.
  test "a refused count-paginated read with authorize_with: :error returns Forbidden" do
    previous = Application.get_env(:ash, :disable_async?)
    Application.put_env(:ash, :disable_async?, true)
    on_exit(fn -> Application.put_env(:ash, :disable_async?, previous) end)

    organization = Ash.create!(Organization, %{name: "mine"})
    not_my_organization = Ash.create!(Organization, %{name: "not mine"})
    user = Ash.create!(User, %{organization_id: organization.id})
    Ash.create!(Post, %{organization_id: not_my_organization.id})

    for count? <- [false, true] do
      assert {:error, %Ash.Error.Forbidden{}} =
               Post
               |> Ash.Query.for_read(:paginated)
               |> Ash.read(
                 actor: user,
                 authorize?: true,
                 authorize_with: :error,
                 page: [limit: 1, count: count?]
               )
    end
  end
end
