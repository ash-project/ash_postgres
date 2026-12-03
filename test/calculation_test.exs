# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.CalculationTest do
  alias AshPostgres.Test.RecordTempEntity
  use AshPostgres.RepoCase, async: false

  alias AshPostgres.Test.{
    Account,
    Author,
    Comedian,
    Comment,
    Container,
    Item,
    Organization,
    Post,
    PostTag,
    Record,
    Tag,
    TempEntity,
    User
  }

  require Ash.Query
  import Ash.Expr
  import ExUnit.CaptureLog

  test "a calculation that references a first optimizable aggregate can be sorted on" do
    author1 =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "abc"
      })
      |> Ash.create!()

    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", author_id: author1.id})
      |> Ash.create!()

    author2 =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "def"
      })
      |> Ash.create!()

    post2 =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", author_id: author2.id})
      |> Ash.create!()

    post1_id = post.id
    post2_id = post2.id

    assert [%{id: ^post2_id}, %{id: ^post1_id}] =
             Post
             |> Ash.Query.sort(author_first_name_ref_agg_calc: :desc)
             |> Ash.read!()

    assert [%{id: ^post1_id}, %{id: ^post2_id}] =
             Post
             |> Ash.Query.sort(author_first_name_ref_agg_calc: :asc)
             |> Ash.read!()
  end

  test "start_of_day functions the same as Elixir's start of day" do
    assert Ash.calculate!(Post, :start_of_day, data_layer?: true) ==
             Ash.Expr.eval!(Ash.Expr.expr(start_of_day(now(), "EST")))
  end

  describe "start_of_day/2 with a time zone" do
    # 02:00 UTC on 16 June is 22:00 on 15 June in New York (UTC-4 in June), so the
    # day that instant falls in starts, in New York, at 04:00 UTC on 15 June.
    @instant ~U[2026-06-16 02:00:00.000000Z]
    @start_of_day ~U[2026-06-15 04:00:00Z]

    setup do
      # `created_at` is a `timestamp` column and `datetime` a `timestamptz` column.
      Ash.Seed.seed!(Post, %{title: "America/New_York", created_at: @instant, datetime: @instant})
      :ok
    end

    defp start_of_day_in_sql(query \\ Post, expr) do
      query
      |> Ash.Query.calculate(:start, :utc_datetime, expr)
      |> Ash.read_one!()
      |> then(& &1.calculations.start)
    end

    test "a timestamptz column and a literal zone" do
      assert @start_of_day ==
               start_of_day_in_sql(expr(start_of_day(datetime, "America/New_York")))
    end

    test "a timestamp column and a literal zone" do
      assert @start_of_day ==
               start_of_day_in_sql(expr(start_of_day(created_at, "America/New_York")))
    end

    test "a column and a zone from another column" do
      assert @start_of_day == start_of_day_in_sql(expr(start_of_day(datetime, title)))
    end

    test "now() and a zone from a column" do
      assert @start_of_day ==
               Post
               |> Ash.Query.as_of(@instant)
               |> start_of_day_in_sql(expr(start_of_day(now(), title)))
    end

    test "now() and a literal zone" do
      # The `if` keeps a column in the expression, so that it is sent to Postgres
      # rather than evaluated in Elixir.
      expr = expr(if is_nil(id), do: now(), else: start_of_day(now(), "America/New_York"))

      assert @start_of_day == Post |> Ash.Query.as_of(@instant) |> start_of_day_in_sql(expr)
    end

    test "a date and a zone from a column" do
      assert @start_of_day == start_of_day_in_sql(expr(start_of_day(^~D[2026-06-15], title)))
    end

    test "Ash evaluates the same expression correctly in Elixir" do
      assert @start_of_day == Ash.Expr.eval!(expr(start_of_day(^@instant, "America/New_York")))
    end
  end

  @tag :regression
  test "an expression calculation that requires a left join & distinct doesn't raise errors on out of order params" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Post
    |> Ash.Query.load([
      :comment_title,
      :category_label,
      score_plus: %{amount: 10},
      max_comment_similarity: %{to: "foobar"}
    ])
    |> Ash.Query.load_calculation_as(:comment_title, {:some, :example})
    |> Ash.Query.load_calculation_as(:max_comment_similarity, {:some, :other_thing_again}, %{
      to: "foobar"
    })
    |> Ash.Query.load_calculation_as(:category_label, {:some, :other_thing})
    |> Ash.Query.sort(:title)
    |> Ash.read!()
  end

  test "runtime loading calculation with fragment referencing aggregate works correctly" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "test post"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "comment1", likes: 5})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "comment2", likes: 15})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    result =
      Post
      |> Ash.Query.load([:comment_metric, :complex_comment_metric, :multi_agg_calc])
      |> Ash.read!()

    assert [post] = result
    assert is_integer(post.comment_metric)
    assert is_integer(post.complex_comment_metric)
    assert is_integer(post.multi_agg_calc)
  end

  test "expression calculations don't load when `reuse_values?` is true" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.create!()

    log1 =
      capture_log(fn ->
        post
        |> Ash.load!(:title_twice)
      end)

    refute log1 == ""

    log2 =
      capture_log(fn ->
        post
        |> Ash.load!(:title_twice, reuse_values?: true)

        assert "in calc:" <> _ =
                 post
                 |> Ash.load!(:title_twice_with_calc, reuse_values?: true)
                 |> Map.get(:title_twice_with_calc)
      end)

    assert log2 == ""
  end

  test "calculations use `calculate/3` when possible" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.create!()

    log =
      capture_log(fn ->
        assert "in calc:" <> _ = Ash.calculate!(post, :title_twice_with_calc, reuse_values?: true)
      end)

    assert log == ""
  end

  test "an expression calculation can be filtered on" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.create!()

    post2 =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title2"})
      |> Ash.create!()

    post3 =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title3"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "_"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    post
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [post2, post3], type: :append_and_remove)
    |> Ash.update!()

    post2
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [post3], type: :append_and_remove)
    |> Ash.update!()

    assert [%{c_times_p: 6, title: "match"}] =
             Post
             |> Ash.Query.load(:c_times_p)
             |> Ash.read!()
             |> Enum.filter(&(&1.c_times_p == 6))

    assert [
             %{c_times_p: %Ash.NotLoaded{}, title: "match"}
           ] =
             Post
             |> Ash.Query.filter(c_times_p == 6)
             |> Ash.read!()

    assert [] =
             Post
             |> Ash.Query.filter(author: [has_posts: true])
             |> Ash.read!()
  end

  test "calculations can refer to to_one path attributes in filters" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "Foo",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
    |> Ash.create!()

    assert [%{author_first_name_calc: "Foo"}] =
             Post
             |> Ash.Query.filter(author_first_name_calc == "Foo")
             |> Ash.Query.load(:author_first_name_calc)
             |> Ash.read!()
  end

  test "calculations can refer to to_one path attributes in sorts" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "Foo",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
    |> Ash.create!()

    assert [%{author_first_name_calc: "Foo"}] =
             Post
             |> Ash.Query.sort(:author_first_name_calc)
             |> Ash.Query.load(:author_first_name_calc)
             |> Ash.read!()
  end

  test "calculations evaluate `exists` as expected" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "Foo",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    assert [%{has_author: true, has_comments: true}] =
             Post
             |> Ash.Query.load([:has_author, :has_comments])
             |> Ash.read!()

    # building on top of an exists also works
    author =
      author |> Ash.load!([:has_posts, :has_no_posts])

    assert author.has_posts
    refute author.has_no_posts
  end

  test "calculations can refer to embedded attributes" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{bio: %{title: "Mr.", bio: "Bones"}})
      |> Ash.create!()

    assert %{title: "Mr."} =
             Author
             |> Ash.Query.filter(id == ^author.id)
             |> Ash.Query.load(:title)
             |> Ash.read_one!()
  end

  test "calculations can use the || operator" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{bio: %{title: "Mr.", bio: "Bones"}})
      |> Ash.create!()

    assert %{first_name_or_bob: "bob"} =
             Author
             |> Ash.Query.filter(id == ^author.id)
             |> Ash.Query.load(:first_name_or_bob)
             |> Ash.read_one!()
  end

  test "calculations can use the && operator" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "fred",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    assert %{first_name_and_bob: "bob"} =
             Author
             |> Ash.Query.filter(id == ^author.id)
             |> Ash.Query.load(:first_name_and_bob)
             |> Ash.read_one!()
  end

  test "calculations can be used in related filters" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match"})
      |> Ash.create!()

    post2 =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title2"})
      |> Ash.create!()

    post3 =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title3"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "no_match"})
    |> Ash.Changeset.manage_relationship(:post, post2, type: :append_and_remove)
    |> Ash.create!()

    post
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [post2, post3], type: :append_and_remove)
    |> Ash.update!()

    post2
    |> Ash.Changeset.new()
    |> Ash.Changeset.manage_relationship(:linked_posts, [post3], type: :append_and_remove)
    |> Ash.update!()

    posts_query =
      Post
      |> Ash.Query.load(:c_times_p)

    assert %{post: %{c_times_p: 6}} =
             Comment
             |> Ash.Query.load(post: posts_query)
             |> Ash.read!()
             |> Enum.filter(&(&1.post.c_times_p == 6))
             |> Enum.at(0)

    query =
      Comment
      |> Ash.Query.filter(post.c_times_p == 6)
      |> Ash.Query.load(post: posts_query)
      |> Ash.Query.limit(1)

    assert [
             %{post: %{c_times_p: 6, title: "match"}}
           ] = Ash.read!(query)

    post |> Ash.load!(:c_times_p)
  end

  test "concat calculation can be filtered on" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "is", last_name: "match"})
      |> Ash.create!()

    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "not", last_name: "match"})
    |> Ash.create!()

    author_id = author.id

    assert %{id: ^author_id} =
             Author
             |> Ash.Query.load(:full_name)
             |> Ash.Query.filter(full_name == "is match")
             |> Ash.read_one!()
  end

  test "concat can be used with a reference" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "is",
        last_name: "match",
        badges: [:foo, :bar]
      })
      |> Ash.create!()

    badges_string =
      Author
      |> Ash.Query.filter(id == ^author.id)
      |> Ash.Query.calculate(:badges_string, :string, expr(string_join(badges)))
      |> Ash.read_one!()
      |> Map.get(:calculations)
      |> Map.get(:badges_string)

    assert badges_string == "foobar"
  end

  test "calculations that refer to aggregates in comparison expressions can be filtered on" do
    Post
    |> Ash.Query.load(:has_future_comment)
    |> Ash.read!()
  end

  test ".calculate works with `exists`" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title"})
      |> Ash.create!()

    assert_raise Ash.Error.Invalid, ~r/Primary key is required for/, fn ->
      refute Ash.calculate!(Post, :author_has_post_with_follower_named_fred)
    end

    refute Ash.calculate!(post, :author_has_post_with_follower_named_fred)
    refute Ash.calculate!(Post, :author_has_post_with_follower_named_fred, refs: %{id: post.id})
  end

  test "calculation works with simple fragments" do
    Post.upper_title!("example")
  end

  test "calculations that refer to aggregates can be authorized" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "title"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "comment",
      created_at: DateTime.add(DateTime.utc_now(), 1, :day)
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    assert %{has_future_comment: false} =
             Post
             |> Ash.Query.load([:has_future_comment, :latest_comment_created_at])
             |> Ash.Query.for_read(:allow_any, %{})
             |> Ash.read_one!(authorize?: true)

    assert %{has_future_comment: true} =
             Post
             |> Ash.Query.load([:has_future_comment, :latest_comment_created_at])
             |> Ash.Query.for_read(:allow_any, %{})
             |> Ash.read_one!(authorize?: false)

    assert %{has_future_comment: false} =
             Post
             |> Ash.Query.for_read(:allow_any, %{})
             |> Ash.read_one!()
             |> Ash.load!([:has_future_comment, :latest_comment_created_at], authorize?: true)

    assert %{has_future_comment: true} =
             Post
             |> Ash.Query.for_read(:allow_any, %{})
             |> Ash.read_one!()
             |> Ash.load!([:has_future_comment, :latest_comment_created_at], authorize?: false)
  end

  test "conditional calculations can be filtered on" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "tom"})
      |> Ash.create!()

    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "tom", last_name: "holland"})
    |> Ash.create!()

    author_id = author.id

    assert %{id: ^author_id} =
             Author
             |> Ash.Query.load([:conditional_full_name, :full_name])
             |> Ash.Query.filter(conditional_full_name == "(none)")
             |> Ash.read_one!()
  end

  test "parameterized calculations can be filtered on" do
    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "tom", last_name: "holland"})
    |> Ash.create!()

    assert %{param_full_name: "tom holland"} =
             Author
             |> Ash.Query.load(:param_full_name)
             |> Ash.read_one!()

    assert %{param_full_name: "tom~holland"} =
             Author
             |> Ash.Query.load(param_full_name: [separator: "~"])
             |> Ash.read_one!()

    assert %{} =
             Author
             |> Ash.Query.filter(param_full_name(separator: "~") == "tom~holland")
             |> Ash.read_one!()
  end

  test "parameterized related calculations can be filtered on" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "tom", last_name: "holland"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "match"})
    |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
    |> Ash.create!()

    assert %{title: "match"} =
             Comment
             |> Ash.Query.filter(author.param_full_name(separator: "~") == "tom~holland")
             |> Ash.read_one!()

    assert %{title: "match"} =
             Comment
             |> Ash.Query.filter(
               author.param_full_name(separator: "~") == "tom~holland" and
                 author.param_full_name(separator: " ") == "tom holland"
             )
             |> Ash.read_one!()
  end

  test "parameterized calculations can be sorted on" do
    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "tom", last_name: "holland"})
    |> Ash.create!()

    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "abc", last_name: "def"})
    |> Ash.create!()

    assert [%{first_name: "abc"}, %{first_name: "tom"}] =
             Author
             |> Ash.Query.sort(param_full_name: %{separator: "~"})
             |> Ash.read!()
  end

  test "calculations using if and literal boolean results can run" do
    Post
    |> Ash.Query.load(:was_created_in_the_last_month)
    |> Ash.Query.filter(was_created_in_the_last_month == true)
    |> Ash.read!()
  end

  test "nested conditional calculations can be loaded" do
    Author
    |> Ash.Changeset.for_create(:create, %{last_name: "holland"})
    |> Ash.create!()

    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "tom"})
    |> Ash.create!()

    assert [%{nested_conditional: "No First Name"}, %{nested_conditional: "No Last Name"}] =
             Author
             |> Ash.Query.load(:nested_conditional)
             |> Ash.Query.sort(:nested_conditional)
             |> Ash.read!()
  end

  test "calculations load nullable timestamp aggregates compared to a fragment" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "aaa", score: 0})
      |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "aaa", score: 1})
    |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "bbb", score: 0})
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "aaa",
      likes: 1,
      arbitrary_timestamp: DateTime.now!("Etc/UTC")
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "bbb", likes: 1})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "aaa", likes: 2})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Post
    |> Ash.Query.load([:has_future_arbitrary_timestamp])
    |> Ash.read!()
  end

  test "loading a calculation loads its dependent loads" do
    user =
      User
      |> Ash.Changeset.for_create(:create, %{is_active: true})
      |> Ash.create!()

    account =
      Account
      |> Ash.Changeset.for_create(:create, %{is_active: true})
      |> Ash.Changeset.manage_relationship(:user, user, type: :append_and_remove)
      |> Ash.create!()
      |> Ash.load!([:active])

    assert account.active
  end

  describe "string join expression" do
    test "no nil values" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{
          first_name: "Bill",
          last_name: "Jones",
          bio: %{title: "Mr.", bio: "Bones"}
        })
        |> Ash.create!()

      assert %{
               full_name_with_nils: "Bill Jones",
               full_name_with_nils_no_joiner: "BillJones"
             } =
               Author
               |> Ash.Query.filter(id == ^author.id)
               |> Ash.Query.load(:full_name_with_nils)
               |> Ash.Query.load(:full_name_with_nils_no_joiner)
               |> Ash.read_one!()
    end

    test "with nil value" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{
          first_name: "Bill",
          bio: %{title: "Mr.", bio: "Bones"}
        })
        |> Ash.create!()

      assert %{
               full_name_with_nils: "Bill",
               full_name_with_nils_no_joiner: "Bill"
             } =
               Author
               |> Ash.Query.filter(id == ^author.id)
               |> Ash.Query.load(:full_name_with_nils)
               |> Ash.Query.load(:full_name_with_nils_no_joiner)
               |> Ash.read_one!()
    end
  end

  test "arguments with cast_in_query?: false are not cast" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "match", score: 42})
    |> Ash.create!()

    Post
    |> Ash.Changeset.for_create(:create, %{title: "not", score: 42})
    |> Ash.create!()

    assert [post] =
             Post
             |> Ash.Query.filter(similarity(search: expr(query(search: "match"))))
             |> Ash.read!()

    assert post.title == "match"
  end

  describe "string split expression" do
    test "with the default delimiter" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{
          first_name: "Bill",
          last_name: "Jones",
          bio: %{title: "Mr.", bio: "Bones"}
        })
        |> Ash.create!()

      assert %{
               split_full_name: ["Bill", "Jones"]
             } =
               Author
               |> Ash.Query.filter(id == ^author.id)
               |> Ash.Query.load(:split_full_name)
               |> Ash.read_one!()
    end

    test "trimming whitespace" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{
          first_name: "Bill ",
          last_name: "Jones ",
          bio: %{title: "Mr.", bio: "Bones"}
        })
        |> Ash.create!()

      assert %{
               split_full_name_trim: ["Bill", "Jones"],
               split_full_name: ["Bill", "Jones"]
             } =
               Author
               |> Ash.Query.filter(id == ^author.id)
               |> Ash.Query.load([:split_full_name_trim, :split_full_name])
               |> Ash.read_one!()
    end
  end

  describe "count_nils/1" do
    test "counts nil values" do
      Post
      |> Ash.Changeset.for_create(:create, %{list_containing_nils: ["a", nil, "b", nil, "c"]})
      |> Ash.create!()

      Post
      |> Ash.Changeset.for_create(:create, %{list_containing_nils: ["a", nil, "b", "c"]})
      |> Ash.create!()

      assert [_] =
               Post
               |> Ash.Query.filter(count_nils(list_containing_nils) == 2)
               |> Ash.read!()
    end
  end

  describe "-/1" do
    test "makes numbers negative" do
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", score: 42})
      |> Ash.create!()

      assert [%{negative_score: -42}] =
               Post
               |> Ash.Query.load(:negative_score)
               |> Ash.read!()
    end
  end

  describe "maps" do
    test "literal maps inside of conds can be loaded" do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "match", score: 42})
        |> Ash.create!()

      assert Ash.load!(post, :literal_map_in_expr).literal_map_in_expr == %{
               match: true,
               of: "match"
             }
    end

    test "maps can reference filtered aggregates" do
      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "match", score: 42})
        |> Ash.create!()

      Comment
      |> Ash.Changeset.for_create(:create, %{title: "foo", likes: 2})
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()

      Comment
      |> Ash.Changeset.for_create(:create, %{title: "foo", likes: 2})
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()

      Comment
      |> Ash.Changeset.for_create(:create, %{title: "bar", likes: 2})
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()

      assert [%{agg_map: %{called_foo: 2, called_bar: 1}}] =
               Post
               |> Ash.Query.load(:agg_map)
               |> Ash.read!()
    end

    test "maps can be constructed" do
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", score: 42})
      |> Ash.create!()

      assert [%{score_map: %{negative_score: %{foo: -42}}}] =
               Post
               |> Ash.Query.load(:score_map)
               |> Ash.read!()
    end

    test "maps with field constraints and relationship references work" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{first_name: "John", last_name: "Doe"})
        |> Ash.create!()

      Post
      |> Ash.Changeset.for_create(:create, %{title: "test", score: 1})
      |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
      |> Ash.create!()

      assert [%{author_name_map: %{first_name: "John", last_name: "Doe"}}] =
               Post
               |> Ash.Query.load(:author_name_map)
               |> Ash.read!()
    end
  end

  describe "at/2" do
    test "selects items by index" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{
          first_name: "Bill ",
          last_name: "Jones ",
          bio: %{title: "Mr.", bio: "Bones"}
        })
        |> Ash.create!()

      assert %{
               first_name_from_split: "Bill"
             } =
               Author
               |> Ash.Query.filter(id == ^author.id)
               |> Ash.Query.load([:first_name_from_split])
               |> Ash.read_one!()
    end
  end

  test "dependent calc" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", price: 10_024})
      |> Ash.create!()

    Post.get_by_id(post.id,
      query: Post |> Ash.Query.select([:id]) |> Ash.Query.load([:price_string_with_currency_sign])
    )
  end

  test "nested get_path works" do
    assert "thing" =
             Post
             |> Ash.Changeset.for_create(:create, %{
               title: "match",
               price: 10_024,
               stuff: %{foo: %{bar: "thing"}}
             })
             |> Ash.Changeset.deselect(:stuff)
             |> Ash.create!()
             |> Ash.load!(:foo_bar_from_stuff)
             |> Map.get(:foo_bar_from_stuff)
  end

  test "runtime expression calcs" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "Bill",
        last_name: "Jones",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    assert %AshPostgres.Test.Money{} =
             Post
             |> Ash.Changeset.for_create(:create, %{title: "match", price: 10_024})
             |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
             |> Ash.create!()
             |> Ash.load!(:calc_returning_json)
             |> Map.get(:calc_returning_json)

    assert [%AshPostgres.Test.Money{}] =
             author
             |> Ash.load!(posts: :calc_returning_json)
             |> Map.get(:posts)
             |> Enum.map(&Map.get(&1, :calc_returning_json))
  end

  test "string_length and string_trim work" do
    Author
    |> Ash.Changeset.for_create(:create, %{
      first_name: "Bill",
      last_name: "Jones",
      bio: %{title: "Mr.", bio: "Bones"}
    })
    |> Ash.create!()

    assert %{calculations: %{length: 9}} =
             Author
             |> Ash.Query.calculate(
               :length,
               :integer,
               expr(string_length(string_trim(first_name <> last_name <> " ")))
             )
             |> Ash.read_one!()
  end

  test "string_length can count codepoints or bytes" do
    # "é" is one codepoint and two bytes
    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "Zoé"})
    |> Ash.create!()

    assert %{calculations: %{codepoints: 3, bytes: 4}} =
             Author
             |> Ash.Query.calculate(
               :codepoints,
               :integer,
               expr(string_length(first_name, :codepoints))
             )
             |> Ash.Query.calculate(:bytes, :integer, expr(string_length(first_name, :bytes)))
             |> Ash.read_one!()

    assert Author
           |> Ash.Query.filter(string_length(first_name, :bytes) == 4)
           |> Ash.read_one!()
  end

  test "string_trim removes tab and newline whitespace, not just spaces" do
    Author
    |> Ash.Changeset.for_create(:create, %{first_name: "\tadmin\n"})
    |> Ash.create!()

    assert %{calculations: %{trimmed: "admin"}} =
             Author
             |> Ash.Query.calculate(:trimmed, :string, expr(string_trim(first_name)))
             |> Ash.read_one!()
  end

  test "an expression calculation that loads a runtime calculation works" do
    Author
    |> Ash.Changeset.for_create(:create, %{
      first_name: "Bill",
      last_name: "Jones",
      bio: %{title: "Mr.", bio: "Bones"}
    })
    |> Ash.create!()

    assert [%{expr_referencing_runtime: "Bill Jones Bill Jones"}] =
             Author
             |> Ash.Query.load(:expr_referencing_runtime)
             |> Ash.read!()
  end

  test "lazy values are evaluated lazily" do
    Author
    |> Ash.Changeset.for_create(:create, %{
      first_name: "Bill",
      last_name: "Jones",
      bio: %{title: "Mr.", bio: "Bones"}
    })
    |> Ash.create!()

    assert %{calculations: %{string: "fred"}} =
             Author
             |> Ash.Query.calculate(
               :string,
               :string,
               expr(lazy({__MODULE__, :fred, []}))
             )
             |> Ash.read_one!()
  end

  test "binding() can be used to refer to the current binding in a fragment" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{})
      |> Ash.create!()

    post_id = post.id

    assert [%{id: ^post_id}] =
             Post
             |> Ash.Query.filter(fragment("(?).id", binding()) == type(^post.id, :uuid))
             |> Ash.read!()
  end

  # This test will pass on Ash 3.4.2+
  test "using calculations with input as anonymous aggregate fields works" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "abcdef"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "abc"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "abcd"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "abcde"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    assert %{max_comment_similarity: 0.625} =
             Post
             |> Ash.Query.load(max_comment_similarity: %{to: "abcdef"})
             |> Ash.read_one!()
  end

  test "exists with a relationship that has a filtered read action works" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{})
      |> Ash.create!()

    post_id = post.id

    assert [%{id: ^post_id}] =
             Post
             |> Ash.Query.filter(has_no_followers)
             |> Ash.read!()
  end

  test "module calculation inside expr calculation works" do
    commedian = Comedian.create!(%{name: "John"})
    commedian = Ash.get!(Comedian, commedian.id, load: [:has_jokes_expr], authorize?: false)
    assert %{has_jokes_expr: false} = commedian
  end

  def fred do
    "fred"
  end

  test "calculation references use the appropriate schema" do
    record = Record |> Ash.Changeset.for_create(:create, %{full_name: "name"}) |> Ash.create!()

    temp_entity =
      TempEntity |> Ash.Changeset.for_create(:create, %{full_name: "name"}) |> Ash.create!()

    Ash.Seed.seed!(RecordTempEntity, %{record_id: record.id, temp_entity_id: temp_entity.id})

    full_name =
      Record
      |> Ash.Query.load(:temp_entity_full_name)
      |> Ash.read_first!()
      |> Map.get(:temp_entity_full_name)

    assert full_name == "name"
  end

  test "cond/if calculation can be used in query filters" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "match", score: 75})
      |> Ash.create!()

    # Loading the cond-based calculation works fine
    post = Ash.load!(post, :score_category)
    assert post.score_category == 2

    # Filtering by a cond-based calculation should also work.
    # This currently fails with DBConnection.EncodeError because the THEN
    # clause literals in the generated CASE WHEN are not type-cast when the
    # expression appears in a WHERE clause (they ARE cast in SELECT).
    assert [_] =
             Post
             |> Ash.Query.filter(score_category == 2)
             |> Ash.read!()

    assert [] =
             Post
             |> Ash.Query.filter(score_category == 3)
             |> Ash.read!()
  end

  test "sorting by a calculation through a to-many relationship is rejected" do
    Post
    |> Ash.Changeset.for_create(:create, %{title: "hello ash lovers"})
    |> Ash.create!()

    error =
      assert_raise Ash.Error.Invalid, fn ->
        Post
        |> Ash.Query.sort("posts_with_matching_title.relevance_score")
        |> Ash.read!()
      end

    assert [%Ash.Error.Query.UnsortableField{field: :posts_with_matching_title, reason: :to_many}] =
             error.errors
  end

  test "sorting with filtered relationship by calculated field" do
    tag = Ash.Changeset.for_create(Tag, :create) |> Ash.create!()
    scores = [0, 3, 111, 22, 9, 4, 2, 33, 10]

    scores
    |> Enum.each(fn score ->
      post =
        Ash.Changeset.for_create(Post, :create, %{score: score})
        |> Ash.create!()

      Ash.Changeset.for_create(PostTag, :create, post_id: post.id, tag_id: tag.id)
      |> Ash.create!()
    end)

    post_with_highest_score = Ash.load!(tag, :post_with_highest_score).post_with_highest_score
    highest_score = hd(Enum.sort(scores, :desc))
    assert post_with_highest_score.score == highest_score
  end

  test "an expression calculation can use an aggregate" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "my post"})
      |> Ash.create!()

    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "ashley"
      })
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "first comment"})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    first_comment_by_author =
      Comment
      |> Ash.Changeset.for_create(:create, %{title: "first comment by Ashley"})
      |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()

    post =
      Post
      |> Ash.Query.for_read(:read_by_comment_author, %{
        author_id: author.id
      })
      |> Ash.Query.sort_input([
        {"datetime_of_first_comment_by_author", {%{author_id: author.id}, :desc}}
      ])
      |> Ash.read_one!()

    assert DateTime.compare(
             post.datetime_of_first_comment_by_author,
             first_comment_by_author.created_at
           )
  end

  test "nested calculation with parent() in exists works" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "John", last_name: "Doe"})
      |> Ash.create!()

    _post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "test", author_id: author.id})
      |> Ash.create!()

    result =
      Post
      |> Ash.Query.load(:author_has_post_with_title_matching_their_first_name)
      |> Ash.read!()
      |> List.first()

    # Should be false since post title doesn't match author first name
    refute result.author_has_post_with_title_matching_their_first_name
  end

  test "nested calculation with parent() and arguments in exists works" do
    user_id = Ash.UUID.generate()

    # Create a food category
    category =
      AshPostgres.Test.FoodCategory
      |> Ash.Changeset.for_create(:create, %{name: "Dairy"})
      |> Ash.create!()

    # Create a food item in that category
    food_item =
      AshPostgres.Test.FoodItem
      |> Ash.Changeset.for_create(:create, %{
        name: "Cheese",
        food_category_id: category.id
      })
      |> Ash.create!()

    # Create a meal
    meal =
      AshPostgres.Test.Meal
      |> Ash.Changeset.for_create(:create, %{name: "Breakfast"})
      |> Ash.create!()

    # Create a meal item with that food item
    AshPostgres.Test.MealItem
    |> Ash.Changeset.for_create(:create, %{meal_id: meal.id, food_item_id: food_item.id})
    |> Ash.create!()

    # User has not excluded any categories, so meal should be allowed
    result =
      AshPostgres.Test.Meal
      |> Ash.Query.load(allowed_for_user: %{user_id: user_id})
      |> Ash.read_one!()

    assert result.allowed_for_user == true

    # Now exclude the category for the user
    AshPostgres.Test.UserExcludedCategory
    |> Ash.Changeset.for_create(:create, %{
      user_id: user_id,
      food_category_id: category.id
    })
    |> Ash.create!()

    # Now the meal should not be allowed for the user (because it contains an excluded food)
    result =
      AshPostgres.Test.Meal
      |> Ash.Query.load(allowed_for_user: %{user_id: user_id})
      |> Ash.read_one!()

    refute result.allowed_for_user
  end

  test "can filter on nested calculation with parent() and arguments in exists" do
    user_id = Ash.UUID.generate()

    # Create a food category
    category =
      AshPostgres.Test.FoodCategory
      |> Ash.Changeset.for_create(:create, %{name: "Dairy"})
      |> Ash.create!()

    # Create a food item in that category
    food_item =
      AshPostgres.Test.FoodItem
      |> Ash.Changeset.for_create(:create, %{
        name: "Cheese",
        food_category_id: category.id
      })
      |> Ash.create!()

    # Create a meal
    meal =
      AshPostgres.Test.Meal
      |> Ash.Changeset.for_create(:create, %{name: "Breakfast"})
      |> Ash.create!()

    # Create a meal item with that food item
    AshPostgres.Test.MealItem
    |> Ash.Changeset.for_create(:create, %{meal_id: meal.id, food_item_id: food_item.id})
    |> Ash.create!()

    # Exclude the category for the user
    AshPostgres.Test.UserExcludedCategory
    |> Ash.Changeset.for_create(:create, %{
      user_id: user_id,
      food_category_id: category.id
    })
    |> Ash.create!()

    # Filter MealItems by the calculation - this should trigger the parent() binding issue
    query =
      AshPostgres.Test.MealItem
      |> Ash.Query.filter(allowed_for_user(user_id: ^user_id))

    assert [] == Ash.read!(query)
  end

  test "expression calculation referencing aggregates loaded via code_interface with load option" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{title: "test post"})
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "comment1", likes: 5})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{title: "comment2", likes: 15})
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    result = Post.get_by_id!(post.id, load: [:comment_metric])

    assert result.comment_metric == 200
  end

  test "complex SQL fragment calculation with multiple aggregates" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: "test post",
        base_reading_time: 500
      })
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "comment1",
      edited_duration: 100,
      planned_duration: 80,
      reading_time: 30,
      version: :edited
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "comment2",
      edited_duration: 0,
      planned_duration: 120,
      reading_time: 45,
      version: :planned
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    result = Post.get_by_id!(post.id, load: [:estimated_reading_time])

    assert result.estimated_reading_time == 175
  end

  test "calculation with missing aggregate dependencies" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: "test post",
        base_reading_time: 500
      })
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "modified comment",
      edited_duration: 100,
      planned_duration: 0,
      reading_time: 30,
      version: :edited
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "planned comment",
      edited_duration: 0,
      planned_duration: 80,
      reading_time: 20,
      version: :planned
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    result = Post.get_by_id!(post.id, load: [:estimated_reading_time])

    refute match?(%Ash.NotLoaded{}, result.estimated_reading_time),
           "Expected calculated value, got: #{inspect(result.estimated_reading_time)}"
  end

  test "calculation with filtered aggregates and keyset pagination" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: "test post",
        base_reading_time: 500
      })
      |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "completed comment",
      edited_duration: 100,
      reading_time: 30,
      version: :edited,
      status: :published
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    Comment
    |> Ash.Changeset.for_create(:create, %{
      title: "pending comment",
      planned_duration: 80,
      reading_time: 20,
      version: :planned,
      status: :pending
    })
    |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
    |> Ash.create!()

    result_both = Post.get_by_id!(post.id, load: [:published_comments, :estimated_reading_time])

    assert result_both.estimated_reading_time == 150,
           "Should calculate correctly with both loaded"

    assert result_both.published_comments == 1, "Should count correctly with both loaded"
  end

  test "calculation with keyset pagination works correctly (previously returned NotLoaded)" do
    _posts =
      Enum.map(1..5, fn i ->
        post =
          Post
          |> Ash.Changeset.for_create(:create, %{
            title: "test post #{i}",
            base_reading_time: 100 * i
          })
          |> Ash.create!()

        Comment
        |> Ash.Changeset.for_create(:create, %{
          title: "comment#{i}",
          edited_duration: 50 * i,
          planned_duration: 40 * i,
          reading_time: 10 * i,
          version: :edited,
          status: :published
        })
        |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
        |> Ash.create!()

        post
      end)

    first_page =
      Post
      |> Ash.Query.load([:published_comments, :estimated_reading_time])
      |> Ash.read!(action: :read_with_related_list_agg_filter, page: [limit: 2, count: true])

    Enum.each(first_page.results, fn post ->
      refute match?(%Ash.NotLoaded{}, post.estimated_reading_time),
             "First page post #{post.id} should have loaded estimated_reading_time, got: #{inspect(post.estimated_reading_time)}"
    end)

    if first_page.more? do
      second_page =
        Post
        |> Ash.Query.load([:published_comments, :estimated_reading_time])
        |> Ash.read!(
          action: :read_with_related_list_agg_filter,
          page: [
            limit: 2,
            after: first_page.results |> List.last() |> Map.get(:__metadata__) |> Map.get(:keyset)
          ]
        )

      assert second_page.results != [], "Second page should have results"

      Enum.each(second_page.results, fn post ->
        refute match?(%Ash.NotLoaded{}, post.estimated_reading_time),
               "estimated_reading_time should be calculated, not NotLoaded"

        refute match?(%Ash.NotLoaded{}, post.published_comments),
               "published_comments should be calculated, not NotLoaded"

        assert post.estimated_reading_time > 0, "estimated_reading_time should be positive"
        assert post.published_comments == 1, "Each post has exactly 1 completed comment"
      end)
    end
  end

  describe "multiple relationships to the same resource with different filters don't affect calculations" do
    test "calculations use correct read actions from their respective relationships" do
      container = Ash.Seed.seed!(Container, %{})

      item_active =
        Ash.Seed.seed!(Item, %{
          container_id: container.id,
          name: "Active Item",
          active: true
        })

      _item_inactive =
        Ash.Seed.seed!(Item, %{
          container_id: container.id,
          name: "Inactive Item",
          active: false
        })

      loaded_container = Ash.load!(container, [:item_all])
      assert item_active.id == loaded_container.item_all.id

      loaded_container = Ash.load!(container, [:item_active])
      assert item_active.id == loaded_container.item_active.id

      loaded_container = Ash.load!(container, [:active_item_name, :all_item_name])

      assert loaded_container.active_item_name == "Active Item"

      assert loaded_container.all_item_name == "Active Item"
    end
  end

  test "calculations use correct read actions from their respective relationships" do
    container = Ash.Seed.seed!(Container, %{})

    item =
      Ash.Seed.seed!(Item, %{
        container_id: container.id,
        name: "Inactive Item",
        active: false
      })

    loaded_container = Ash.load!(container, [:item_all])
    assert item.id == loaded_container.item_all.id

    loaded_container = Ash.load!(container, [:item_active])
    assert nil == loaded_container.item_active

    loaded_container = Ash.load!(container, [:active_item_name, :all_item_name])

    assert loaded_container.active_item_name == nil

    assert loaded_container.all_item_name == "Inactive Item"
  end

  test "loading calculations one at a time works" do
    container = Ash.Seed.seed!(Container, %{})

    item =
      Ash.Seed.seed!(Item, %{
        container_id: container.id,
        name: "Inactive Item",
        active: false
      })

    loaded_container = Ash.load!(container, [:item_all])
    assert item.id == loaded_container.item_all.id

    loaded_container = Ash.load!(container, [:item_active])
    assert nil == loaded_container.item_active

    loaded_container = Ash.load!(container, [:active_item_name])
    assert loaded_container.active_item_name == nil

    loaded_container = Ash.load!(container, [:all_item_name])
    assert loaded_container.all_item_name == "Inactive Item"
  end

  test "with active item, both calculations return values" do
    container = Ash.Seed.seed!(Container, %{})

    item =
      Ash.Seed.seed!(Item, %{
        container_id: container.id,
        name: "Active Item",
        active: true
      })

    loaded_container = Ash.load!(container, [:item_all])
    assert item.id == loaded_container.item_all.id

    loaded_container = Ash.load!(container, [:item_active])
    assert item.id == loaded_container.item_active.id

    loaded_container = Ash.load!(container, [:active_item_name, :all_item_name])

    assert loaded_container.active_item_name == "Active Item"
    assert loaded_container.all_item_name == "Active Item"
  end

  test "multiple containers with mixed active/inactive items" do
    container1 = Ash.Seed.seed!(Container, %{})

    Ash.Seed.seed!(Item, %{
      container_id: container1.id,
      name: "Inactive Item 1",
      active: false
    })

    container2 = Ash.Seed.seed!(Container, %{})

    Ash.Seed.seed!(Item, %{
      container_id: container2.id,
      name: "Active Item 2",
      active: true
    })

    _container3 = Ash.Seed.seed!(Container, %{})

    containers =
      Container
      |> Ash.Query.sort(:id)
      |> Ash.Query.load([:active_item_name, :all_item_name])
      |> Ash.read!()

    [loaded1, loaded2, loaded3] = containers

    assert loaded1.active_item_name == nil
    assert loaded1.all_item_name == "Inactive Item 1"

    assert loaded2.active_item_name == "Active Item 2"
    assert loaded2.all_item_name == "Active Item 2"

    assert loaded3.active_item_name == nil
    assert loaded3.all_item_name == nil
  end

  test "expr(has_one.function_based_calculation) in batch with nil relationships" do
    alias AshPostgres.Test.{Chat, Message}

    chat1 = Ash.Seed.seed!(Chat, %{name: "Chat 1"})

    chat2 = Ash.Seed.seed!(Chat, %{name: "Chat 2"})

    Ash.Seed.seed!(Message, %{
      chat_id: chat2.id,
      content: "Unread message",
      read_at: nil
    })

    chat3 = Ash.Seed.seed!(Chat, %{name: "Chat 3"})

    Ash.Seed.seed!(Message, %{
      chat_id: chat3.id,
      content: "Read message",
      read_at: DateTime.utc_now()
    })

    single =
      Chat
      |> Ash.Query.filter(id == ^chat2.id)
      |> Ash.Query.load([:last_unread_message_formatted_fn])
      |> Ash.read!()
      |> hd()

    assert single.last_unread_message_formatted_fn == "FnMessage: Unread message"

    chats =
      Chat
      |> Ash.Query.filter(id in [^chat1.id, ^chat2.id, ^chat3.id])
      |> Ash.Query.sort(:name)
      |> Ash.Query.load([:last_unread_message_formatted_fn])
      |> Ash.read!()

    [loaded1, loaded2, loaded3] = chats

    assert loaded1.last_unread_message_formatted_fn == nil
    assert loaded2.last_unread_message_formatted_fn == "FnMessage: Unread message"
    assert loaded3.last_unread_message_formatted_fn == nil
  end

  test "can correctly compare timestamptz, regardless of database timezone" do
    post =
      Post
      |> Ash.Changeset.for_create(:create, %{
        title: "match",
        price: 10_024,
        datetime: DateTime.utc_now()
      })
      |> Ash.create!()

    assert {:ok, %Postgrex.Result{}} =
             Ecto.Adapters.SQL.query(
               AshPostgres.TestRepo,
               """
               set timezone = 'Europe/Copenhagen';
               """
             )

    assert Ash.calculate!(post, :past_datetime1?)
    assert Ash.calculate!(post, :past_datetime2?)
  end

  test "bug repro" do
    author =
      Author
      |> Ash.Changeset.for_create(:create, %{
        first_name: "Bill",
        last_name: "Jones",
        bio: %{title: "Mr.", bio: "Bones"}
      })
      |> Ash.create!()

    [author_with_loads] =
      Author
      |> Ash.Query.for_read(:read, %{}, actor: %{id: "it's a me"})
      |> Ash.Query.load([:true_if_actor_in_context, :true_if_actor_in_context_nested])
      |> Ash.Query.filter(id == ^author.id)
      |> Ash.read!()

    assert author_with_loads.true_if_actor_in_context
    assert author_with_loads.true_if_actor_in_context_nested
  end

  describe "nested exists with calculation containing parent() inside unrelated exists" do
    test "parent() references in a calculation are scoped to the calculation's own resource, not the outer exists" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{first_name: "Alice"})
        |> Ash.create!()

      Post
      |> Ash.Changeset.for_create(:create, %{title: "Alice", author_id: author.id})
      |> Ash.create!()

      assert %{has_post_matching_author_via_nested_exists: true} =
               Ash.load!(author, [:has_post_matching_author_via_nested_exists])
    end

    test "the inner calculation works correctly when loaded directly on the child resource" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{first_name: "Bob"})
        |> Ash.create!()

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "Bob", author_id: author.id})
        |> Ash.create!()

      assert %{has_matching_author_by_unrelated_exists: true} =
               Ash.load!(post, [:has_matching_author_by_unrelated_exists])
    end
  end

  describe "field?: false calculations" do
    test "can be loaded and appear in the calculations map" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{first_name: "zach", last_name: "daniel"})
        |> Ash.create!()

      author = Ash.load!(author, [:non_field_full_name])
      assert author.calculations[:non_field_full_name] == "zach daniel"
    end

    test "can be loaded via Ash.Query.load" do
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "zach", last_name: "daniel"})
      |> Ash.create!()

      author =
        Author
        |> Ash.Query.load(:non_field_full_name)
        |> Ash.read_one!()

      assert author.calculations[:non_field_full_name] == "zach daniel"
    end

    test "can be referenced in other expressions" do
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "zach", last_name: "daniel"})
      |> Ash.create!()

      author =
        Author
        |> Ash.Query.load(:non_field_refers_to_field_calc)
        |> Ash.read_one!()

      assert author.calculations[:non_field_refers_to_field_calc] ==
               "zach daniel (zach daniel)"
    end

    test "can be used in filters" do
      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "zach", last_name: "daniel"})
      |> Ash.create!()

      Author
      |> Ash.Changeset.for_create(:create, %{first_name: "other", last_name: "person"})
      |> Ash.create!()

      assert [author] =
               Author
               |> Ash.Query.filter(non_field_full_name == "zach daniel")
               |> Ash.read!()

      assert author.first_name == "zach"
    end

    test "do not add a key to the resource struct" do
      refute Map.has_key?(%Author{}, :non_field_full_name)
    end

    test "works with Ash.calculate" do
      author =
        Author
        |> Ash.Changeset.for_create(:create, %{first_name: "zach", last_name: "daniel"})
        |> Ash.create!()

      assert {:ok, "zach daniel"} = Ash.calculate(author, :non_field_full_name)
    end
  end

  describe "referencing related resource aggregate in calculation with policies" do
    test "can load a calculation that references an aggregate on a related resource when authorized" do
      org =
        AshPostgres.Test.Organization
        |> Ash.Changeset.for_create(:create, %{name: "The Org"})
        |> Ash.create!()

      user =
        User
        |> Ash.Changeset.for_create(:create, %{})
        |> Ash.Changeset.manage_relationship(:organization, org, type: :append_and_remove)
        |> Ash.create!()

      post =
        Post
        |> Ash.Changeset.for_create(:create, %{title: "Test Post"})
        |> Ash.Changeset.manage_relationship(:organization, org, type: :append_and_remove)
        |> Ash.create!()

      comment =
        Comment
        |> Ash.Changeset.for_create(:create, %{title: "Test Comment"})
        |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
        |> Ash.create!()

      Comment
      |> Ash.Changeset.for_create(:create, %{title: "Another Comment"})
      |> Ash.Changeset.manage_relationship(:post, post, type: :append_and_remove)
      |> Ash.create!()

      # Here without authorization, the calculation is loaded succesfully
      result =
        Comment
        |> Ash.Query.filter(id == ^comment.id)
        |> Ash.Query.load(:post_count_of_comments)
        |> Ash.read_one!(actor: user, authorize?: false)

      assert result.post_count_of_comments == 2

      # With authorization enabled the query fails.
      result =
        Comment
        |> Ash.Query.filter(id == ^comment.id)
        |> Ash.Query.load(:post_count_of_comments)
        |> Ash.read_one!(actor: user)

      assert result.post_count_of_comments == 2
    end
  end

  defp repeated_calculation_expected(posts) do
    raw = Map.new(posts, &{&1.id, &1})
    comments = Comment |> Ash.read!() |> Enum.group_by(& &1.post_id)

    base =
      Map.new(posts, fn post ->
        comments = Map.get(comments, post.id, [])
        match = if Enum.any?(comments, &(&1.title == "match")), do: 100, else: 0
        {post.id, (post.score || 0) + length(comments) + match}
      end)

    top =
      Map.new(base, fn {id, base} ->
        mid = base * 3
        {id, if(mid > 10, do: mid - base + mid, else: mid + base)}
      end)

    Map.new(posts, fn post ->
      base = base[post.id]
      comments = Map.get(comments, post.id, [])
      parent_top = if post.parent_post_id, do: top[raw[post.parent_post_id].id], else: 0

      {post.id,
       %{
         chain_base: base,
         chain_mid: base * 3,
         chain_top: top[post.id],
         chain_plus_both: (base + 1) * 1000 + (base + 2) + (base + 1),
         chain_with_parent_post: top[post.id] + parent_top * 100_000 + top[post.id],
         chain_in_exists: base > 0 and Enum.any?(comments, &(&1.likes > base)) and base < 1000,
         has_comments: comments != []
       }}
    end)
  end

  @repeated_calculation_chain [
    :chain_base,
    :chain_mid,
    :chain_top,
    :chain_plus_both,
    :chain_with_parent_post,
    :chain_in_exists
  ]

  describe "repeated calculations" do
    setup do
      org = Ash.create!(Organization, %{name: "org"})

      user =
        User
        |> Ash.Changeset.for_create(:create, %{})
        |> Ash.Changeset.manage_relationship(:organization, org, type: :append_and_remove)
        |> Ash.create!()

      outsider = Ash.create!(User, %{})
      author = Ash.create!(Author, %{first_name: "a"})

      post = fn attrs, comments ->
        post =
          Post
          |> Ash.Changeset.for_create(:create, attrs)
          |> Ash.Changeset.manage_relationship(:organization, org, type: :append_and_remove)
          |> Ash.Changeset.manage_relationship(:author, author, type: :append_and_remove)
          |> Ash.create!()

        for {title, likes} <- comments do
          Ash.create!(Comment, %{title: title, likes: likes, post_id: post.id})
        end

        post
      end

      p1 = post.(%{title: "p1", score: 5}, [])
      p2 = post.(%{title: "p2", score: 3}, [{"match", 2}, {"x", 10}])
      p3 = post.(%{title: "p3", parent_post_id: p2.id}, [{"y", 0}])
      p4 = post.(%{title: "p4", score: 50, parent_post_id: p1.id}, [{"z", 100}])

      %{user: user, outsider: outsider, author: author, posts: [p1, p2, p3, p4]}
    end

    test "repeated calculations have the same values loaded together or alone", %{posts: posts} do
      expected = repeated_calculation_expected(posts)

      together = Post |> Ash.Query.load(@repeated_calculation_chain) |> Ash.read!()

      assert length(together) == 4

      for post <- together, calc <- @repeated_calculation_chain do
        assert Map.fetch!(post, calc) == expected[post.id][calc],
               "#{calc} of #{post.title}: expected #{inspect(expected[post.id][calc])}, got #{inspect(Map.fetch!(post, calc))}"
      end

      for calc <- @repeated_calculation_chain do
        for post <- Post |> Ash.Query.load(calc) |> Ash.read!() do
          assert Map.fetch!(post, calc) == expected[post.id][calc]
        end
      end
    end

    test "a calculation referenced with different arguments keeps each argument", %{posts: posts} do
      expected = repeated_calculation_expected(posts)

      for post <-
            Post |> Ash.Query.load([:chain_plus_both, chain_plus: %{amount: 7}]) |> Ash.read!() do
        assert post.chain_plus_both == expected[post.id].chain_plus_both
        assert post.chain_plus == expected[post.id].chain_base + 7
      end
    end

    test "a calculation referenced at different relationship paths keeps each path", %{
      posts: posts
    } do
      expected = repeated_calculation_expected(posts)
      [p1, p2, p3, p4] = posts

      loaded =
        Post
        |> Ash.Query.load([
          :chain_with_parent_post,
          parent_post: [:chain_top, :chain_with_parent_post]
        ])
        |> Ash.read!()
        |> Map.new(&{&1.id, &1})

      for post <- posts do
        assert loaded[post.id].chain_with_parent_post == expected[post.id].chain_with_parent_post
      end

      assert loaded[p3.id].parent_post.chain_top == expected[p2.id].chain_top
      assert loaded[p4.id].parent_post.chain_top == expected[p1.id].chain_top
      refute expected[p3.id].chain_with_parent_post == 2 * expected[p3.id].chain_top
    end

    test "a calculation referenced inside and outside of `parent/1` keeps each scope", %{
      posts: posts
    } do
      expected = repeated_calculation_expected(posts)
      [_p1, _p2, _p3, p4] = posts

      for post <- Post |> Ash.Query.load(:chain_in_exists) |> Ash.read!() do
        assert post.chain_in_exists == expected[post.id].chain_in_exists
      end

      assert expected[p4.id].chain_in_exists

      assert [%{id: id}] = Post |> Ash.Query.filter(chain_in_exists) |> Ash.read!()
      assert id == p4.id

      # inside of the `exists`, `chain_base` is the parent post's and `parent(chain_base)` is ours
      above =
        Post
        |> Ash.Query.load(:chain_base_above_parent_post)
        |> Ash.read!()
        |> Map.new(&{&1.id, &1.chain_base_above_parent_post})

      for post <- posts do
        assert above[post.id] ==
                 (not is_nil(post.parent_post_id) and
                    expected[post.parent_post_id].chain_base < expected[post.id].chain_base)
      end

      assert above[p4.id]

      # inside of the `exists`, `chain_base` is the comment's calculation of the same name
      comment_above =
        Post
        |> Ash.Query.load(:comment_chain_base_above_chain_base)
        |> Ash.read!()
        |> Map.new(&{&1.id, &1.comment_chain_base_above_chain_base})

      comments = Comment |> Ash.read!() |> Enum.group_by(& &1.post_id)

      for post <- posts do
        assert comment_above[post.id] ==
                 Enum.any?(
                   Map.get(comments, post.id, []),
                   &(&1.likes * 2 > expected[post.id].chain_base)
                 )
      end

      assert comment_above[p4.id]
    end

    test "calculations of the same name on different resources are kept apart", %{posts: posts} do
      expected = repeated_calculation_expected(posts)

      comments = Comment |> Ash.Query.load(:chain_base_plus_post_chain_base) |> Ash.read!()

      assert length(comments) == 4

      for comment <- comments do
        assert comment.chain_base_plus_post_chain_base ==
                 comment.likes * 2 + expected[comment.post_id].chain_base * 1000
      end
    end

    test "filtering and sorting on repeated calculations", %{posts: posts} do
      expected = repeated_calculation_expected(posts)

      expected_ids =
        posts
        |> Enum.filter(&(expected[&1.id].chain_top > 20))
        |> Enum.sort_by(&{-expected[&1.id].chain_top, &1.id})
        |> Enum.map(& &1.id)

      assert expected_ids != []

      ids =
        Post
        |> Ash.Query.filter(chain_top > 20 and chain_mid > 0)
        |> Ash.Query.sort(chain_top: :desc, id: :asc)
        |> Ash.Query.load(:chain_top)
        |> Ash.read!()
        |> Enum.map(& &1.id)

      assert ids == expected_ids
    end

    test "aggregates over repeated calculations", %{author: author, posts: posts} do
      expected = repeated_calculation_expected(posts)

      author =
        Author
        |> Ash.Query.filter(id == ^author.id)
        |> Ash.Query.calculate(:posts_chain_top, :integer, expr(sum(posts, field: :chain_top)))
        |> Ash.read_one!()

      assert author.calculations.posts_chain_top ==
               posts |> Enum.map(&expected[&1.id].chain_top) |> Enum.sum()
    end

    test "a repeated authorized calculation is authorized at every reference", %{
      user: user,
      outsider: outsider,
      posts: posts
    } do
      expected = repeated_calculation_expected(posts)

      chain = fn opts ->
        Post
        |> Ash.Query.for_read(:allow_any, %{}, opts)
        |> Ash.Query.load(:authorized_has_comments_chain)
        |> Ash.read!(opts)
        |> Map.new(&{&1.id, &1.authorized_has_comments_chain})
      end

      for {id, value} <- chain.(actor: user, authorize?: true) do
        assert value == if(expected[id].has_comments, do: "ac", else: "bd")
      end

      for {_id, value} <- chain.(actor: outsider, authorize?: true) do
        assert value == "bd"
      end

      for {id, value} <- chain.(authorize?: false) do
        assert value == if(expected[id].has_comments, do: "ac", else: "bd")
      end
    end
  end
end
