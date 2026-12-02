# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.TemporalWriteTimeoutTest do
  use AshPostgres.RepoCase, async: false

  @moduletag :temporal
  @moduletag :postgres_18

  import Ash.Expr

  alias AshPostgres.Test.Interest
  alias AshPostgres.Test.Temporal.{Member, Subscription}

  @jan15 ~U[2026-01-15 00:00:00.000000Z]
  @feb1 ~U[2026-02-01 00:00:00.000000Z]

  # A checkout deadline can close the connection or cancel the running statement.
  @timeout_error ~r/\(DBConnection\.ConnectionError\)|\(query_canceled\)/

  setup do
    previous = Application.fetch_env(:ash, :disable_async?)

    # The test repos set `prefer_transaction?: false`, so Ash opens no transaction with the
    # timeout and the only bound on the statement is the timeout passed to the Repo call.
    # Let the repo enforce the timeout without Ash awaiting a task.
    Application.put_env(:ash, :disable_async?, true)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:ash, :disable_async?, value)
        :error -> Application.delete_env(:ash, :disable_async?)
      end
    end)
  end

  test "a non-temporal destroy honors the action timeout" do
    interest = Ash.create!(Interest, %{name: "slow"})

    assert {:error, error} =
             interest
             |> Ash.Changeset.for_destroy(:destroy)
             |> slow_filter()
             |> Ash.destroy(timeout: 100)

    assert Exception.message(error) =~ @timeout_error
  end

  test "a temporal destroy honors the action timeout" do
    member = Ash.create!(Member, %{id: 1, email: "slow@example.com"}, as_of: @jan15)

    assert {:error, error} =
             member
             |> Ash.Changeset.for_destroy(:destroy, %{}, as_of: @feb1)
             |> slow_filter()
             |> Ash.destroy(timeout: 100)

    assert Exception.message(error) =~ @timeout_error
  end

  test "a temporal update honors the action timeout" do
    subscription = Ash.create!(Subscription, %{id: 1, tier: "basic"}, as_of: @jan15)

    assert {:error, error} =
             subscription
             |> Ash.Changeset.for_update(:change_tier_nonatomic, %{tier: "pro"}, as_of: @feb1)
             |> slow_filter()
             |> Ash.update(timeout: 100, atomic_upgrade?: false)

    assert Exception.message(error) =~ @timeout_error
  end

  defp slow_filter(changeset) do
    Ash.Changeset.filter(changeset, expr(fragment("(SELECT true FROM pg_sleep(?))", 0.5)))
  end
end
