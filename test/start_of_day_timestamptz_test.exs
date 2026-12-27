# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.StartOfDayTimestamptzTest do
  @moduledoc """
  `start_of_day/1` and `start_of_day/2` give the same instant whatever the session's
  `TimeZone`, when they are given a timestamptz value and when they return one.
  """
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Test.Post
  alias AshPostgres.TestRepo

  import Ash.Expr
  require Ash.Query

  # 02:30 UTC is still the day before in New York.
  @datetime ~U[2026-07-15 02:30:00.000000Z]
  @utc_midnight ~U[2026-07-15 00:00:00.000000Z]
  @new_york_midnight ~U[2026-07-14 04:00:00.000000Z]

  setup do
    # `datetime` is a timestamptz column, `created_at` a timestamp column.
    Post
    |> Ash.Changeset.for_create(:create, %{
      title: "post",
      datetime: @datetime,
      created_at: @datetime
    })
    |> Ash.create!()

    :ok
  end

  defp in_session(time_zone, fun) do
    {:ok, result} =
      TestRepo.transaction(fn ->
        TestRepo.query!("SELECT set_config('TimeZone', $1, true)", [time_zone])
        fun.()
      end)

    result
  end

  defp calculate(expr, type) do
    [post] =
      Post
      |> Ash.Query.calculate(:start, type, expr)
      |> Ash.read!()

    post.calculations.start
  end

  for session <- ["UTC", "America/New_York", "Asia/Tokyo"],
      type <- [AshPostgres.TimestamptzUsec, :utc_datetime_usec],
      column <- [:datetime, :created_at] do
    describe "#{column} as #{inspect(type)} in a #{session} session" do
      test "start_of_day/1 is midnight UTC" do
        assert in_session(unquote(session), fn ->
                 calculate(expr(start_of_day(^ref(unquote(column)))), unquote(type))
               end) == @utc_midnight
      end

      test "start_of_day/2 is midnight in the given time zone" do
        assert in_session(unquote(session), fn ->
                 calculate(
                   expr(start_of_day(^ref(unquote(column)), "America/New_York")),
                   unquote(type)
                 )
               end) == @new_york_midnight
      end
    end
  end

  test "can be compared with a timestamptz column" do
    # Midnight on the 15th is before `datetime`, but Chicago's offset would put it after.
    for query <- [
          Ash.Query.filter(Post, datetime > start_of_day(datetime)),
          Ash.Query.filter(Post, datetime > start_of_day(created_at)),
          Ash.Query.filter(Post, datetime > start_of_day(created_at, "Etc/UTC"))
        ] do
      assert [_] = in_session("America/Chicago", fn -> Ash.read!(query) end)
    end
  end

  test "literal values still work" do
    for type <- [AshPostgres.TimestamptzUsec, :utc_datetime_usec],
        {expr, expected} <- [
          {expr(start_of_day(^@datetime)), @utc_midnight},
          {expr(start_of_day(^@datetime, "America/New_York")), @new_york_midnight},
          # Referencing a column keeps the literal from being evaluated in Elixir
          {expr(if(is_nil(id), do: datetime, else: start_of_day(^@datetime))), @utc_midnight},
          {expr(if(is_nil(id), do: datetime, else: start_of_day(^~D[2026-07-15]))), @utc_midnight}
        ] do
      start = in_session("America/Chicago", fn -> calculate(expr, type) end)
      assert DateTime.compare(start, expected) == :eq
    end
  end
end
