# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.DistinctCalculationSortTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.{Comment, Post}

  require Ash.Query
  require Ash.Sort

  test "calculation sort added in before_action works with a filter through a to-many relationship" do
    [a, b, c] =
      for title <- ["a", "b", "c"] do
        Post
        |> Ash.Changeset.for_create(:create, %{title: title})
        |> Ash.create!()
      end

    for {post, title} <- [{a, "match"}, {b, "match"}, {b, "match"}, {c, "match"}] do
      Comment
      |> Ash.Changeset.for_create(:create, %{title: title})
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()
    end

    ids = [c.id, a.id, b.id]

    assert ["c", "a", "b"] =
             Post
             |> Ash.Query.filter(comments.title == "match")
             |> Ash.Query.before_action(fn query ->
               Ash.Query.sort(query, [
                 {Ash.Sort.expr_sort(
                    fragment("array_position(?::uuid[], ?)", ^ids, id),
                    :integer
                  ), :asc}
               ])
             end)
             |> Ash.read!()
             |> Enum.map(& &1.title)
  end
end
