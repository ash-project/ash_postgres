# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.SubqueryTest do
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Test.Subquery.{Access, Child, Parent, Through}

  require Ash.Query

  test "joins are correctly wrapped in subqueries" do
    {:ok, child} = Child.create(%{})

    {:ok, parent} =
      Parent.create(%{visible: true})

    Access.create(%{parent_id: parent.id, email: "foo@bar.com"})

    Through.create(%{parent_id: parent.id, child_id: child.id})

    Child.read!(actor: %{email: "foo@bar.com"})
  end

  describe "an aggregate whose path continues past a many_to_many" do
    setup do
      {:ok, child} = Child.create(%{state: "public"})
      {:ok, parent} = Parent.create(%{visible: true, owner_email: "foo@bar.com"})
      {:ok, access} = Access.create(%{parent_id: parent.id, email: "foo@bar.com"})
      Through.create(%{parent_id: parent.id, child_id: child.id})

      %{access: access}
    end

    # `Child`'s read policy refers to `throughs`, which only `Child` has, so it fails if it is
    # applied to the many_to_many's source (`Parent`) instead of its destination.
    test "applies the many_to_many destination's read policy to the destination", %{
      access: access
    } do
      assert [%{child_throughs: 1}] =
               Access
               |> Ash.Query.filter(id == ^access.id)
               |> Ash.Query.load(:child_throughs)
               |> Ash.read!(actor: %{email: "foo@bar.com"}, authorize?: true)
    end

    test "applies it when the many_to_many reads with another action", %{access: access} do
      assert [%{listed_child_throughs: 1}] =
               Access
               |> Ash.Query.filter(id == ^access.id)
               |> Ash.Query.load(:listed_child_throughs)
               |> Ash.read!(actor: %{email: "foo@bar.com"}, authorize?: true)
    end
  end
end
