# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.BulkCreateTest do
  use AshPostgres.RepoCase, async: false
  alias AshPostgres.Test.{IntegerPost, Post, Record}

  require Ash.Query
  import Ash.Expr
  import ExUnit.CaptureLog

  describe "bulk creates" do
    test "bulk creates insert each input" do
      Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create)

      assert [%{title: "fred"}, %{title: "george"}] =
               Post
               |> Ash.Query.sort(:title)
               |> Ash.read!()
    end

    test "bulk creates with atomic_set applies to all records" do
      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create(
                 [%{title: "post1"}, %{title: "post2"}, %{title: "post3"}],
                 Post,
                 :create_with_atomic_set,
                 return_records?: true
               )

      assert length(records) == 3

      for record <- records do
        assert record.score == 100
      end
    end

    test "bulk creates perform before action hooks" do
      Ash.bulk_create!(
        [%{title: "before_action"}, %{title: "before_action"}],
        Post,
        :create_with_before_action,
        return_errors?: true,
        return_records?: true
      )

      assert [%{title: "before_action"}, %{title: "before_action"}] =
               Post
               |> Ash.Query.sort(:title)
               |> Ash.read!()
    end

    test "bulk creates can be streamed" do
      assert [{:ok, %{title: "fred"}}, {:ok, %{title: "george"}}] =
               Ash.bulk_create!([%{title: "fred"}, %{title: "george"}], Post, :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn {:ok, result} -> result.title end)
    end

    test "bulk creates can upsert" do
      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two", price: 10}},
               {:ok, %{title: "george", uniq_one: "three", uniq_two: "four", price: 20}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fred", uniq_one: "one", uniq_two: "two", price: 10},
                   %{title: "george", uniq_one: "three", uniq_two: "four", price: 20}
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn {:ok, result} -> result.title end)

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two", price: 1000}},
               {:ok, %{title: "george", uniq_one: "three", uniq_two: "four", price: 20_000}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "something", uniq_one: "one", uniq_two: "two", price: 1000},
                   %{title: "else", uniq_one: "three", uniq_two: "four", price: 20_000}
                 ],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_identity: :uniq_one_and_two,
                 upsert_fields: [:price],
                 return_stream?: true,
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn
                 {:ok, result} ->
                   result.title

                 _ ->
                   nil
               end)
    end

    test "bulk creates with upsert updates update_timestamp" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two"} = initial}
             ] =
               Ash.bulk_create!(
                 [
                   %{
                     title: "fred",
                     uniq_one: "one",
                     uniq_two: "two",
                     price: 10,
                     updated_at: past
                   }
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert DateTime.compare(initial.updated_at, past) == :eq

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two", price: 1000} = upserted}
             ] =
               Ash.bulk_create!(
                 [%{title: "something", uniq_one: "one", uniq_two: "two", price: 1000}],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_identity: :uniq_one_and_two,
                 upsert_fields: [:price],
                 return_stream?: true,
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert DateTime.after?(upserted.updated_at, initial.updated_at)
    end

    test "bulk creates with empty upsert does not update update_timestamp" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two"} = initial}
             ] =
               Ash.bulk_create!(
                 [
                   %{
                     title: "fred",
                     uniq_one: "one",
                     uniq_two: "two",
                     price: 10,
                     updated_at: past
                   }
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert [
               {:ok, %{title: "fred"} = upserted}
             ] =
               Ash.bulk_create!(
                 [%{title: "something", uniq_one: "one", uniq_two: "two", price: 1000}],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_identity: :uniq_one_and_two,
                 upsert_fields: [],
                 return_stream?: true,
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert DateTime.compare(upserted.updated_at, initial.updated_at) == :eq
    end

    test "bulk creates with upsert does not update update_timestamp when touch_update_defaults? is false" do
      past = DateTime.add(DateTime.utc_now(), -60, :second)

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two"} = initial}
             ] =
               Ash.bulk_create!(
                 [
                   %{
                     title: "fred",
                     uniq_one: "one",
                     uniq_two: "two",
                     price: 10,
                     updated_at: past
                   }
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert DateTime.compare(initial.updated_at, past) == :eq

      assert [
               {:ok, %{title: "fred", uniq_one: "one", uniq_two: "two", price: 1000} = upserted}
             ] =
               Ash.bulk_create!(
                 [%{title: "something", uniq_one: "one", uniq_two: "two", price: 1000}],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_identity: :uniq_one_and_two,
                 upsert_fields: [:price],
                 touch_update_defaults?: false,
                 return_stream?: true,
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.to_list()

      assert DateTime.compare(upserted.updated_at, initial.updated_at) == :eq
    end

    test "bulk upsert skips with filter" do
      assert [
               {:ok, %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10}},
               {:ok, %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20}},
               {:ok, %{title: "herbert", uniq_if_contains_foo: "3", price: 30}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20},
                   %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn {:ok, result} -> result.title end)

      assert [
               {:ok, %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000}},
               {:ok, %{title: "herbert", uniq_if_contains_foo: "3", price: 30}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000},
                   %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
                 ],
                 Post,
                 :upsert_with_filter,
                 return_stream?: true,
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn
                 {:ok, result} ->
                   result.title

                 _ ->
                   nil
               end)
    end

    test "bulk upsert skips with upsert_condition" do
      assert [
               {:ok, %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10}},
               {:ok, %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20}},
               {:ok, %{title: "herbert", uniq_if_contains_foo: "3", price: 30}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20},
                   %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn {:ok, result} -> result.title end)

      assert [
               {:ok, %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000}},
               {:ok, %{title: "herbert", uniq_if_contains_foo: "3", price: 30}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000},
                   %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
                 ],
                 Post,
                 :upsert_with_no_filter,
                 return_stream?: true,
                 upsert_condition: expr(price != upsert_conflict(:price)),
                 return_errors?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn
                 {:ok, result} ->
                   result.title

                 _ ->
                   nil
               end)
    end

    # Bulk upserts correlate the returned rows back to their changesets by the upsert
    # identity's keys, so those keys have to be read back even when the action's select
    # doesn't ask for them - otherwise no row correlates and every record is silently
    # dropped from the result while still being written to the database.
    #
    # `:upsert_with_no_filter` declares no changes or notifiers, so its `action_select`
    # is just the primary key; an explicit `select` therefore can't widen it to include
    # `:uniq_if_contains_foo`. `select: []` is what `Ash.Reactor`'s `bulk_create` step
    # passes.
    test "bulk upsert returns inserted records when select excludes the identity keys" do
      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20}
                 ],
                 Post,
                 :upsert_with_no_filter,
                 return_records?: true,
                 return_errors?: true,
                 select: []
               )

      assert length(records) == 2
      assert Enum.all?(records, & &1.id)

      assert [10, 20] == Post |> Ash.read!() |> Enum.map(& &1.price) |> Enum.sort()
    end

    test "bulk upsert returns updated records when select excludes the identity keys" do
      Ash.bulk_create!(
        [
          %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
          %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20}
        ],
        Post,
        :create
      )

      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 1000},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000}
                 ],
                 Post,
                 :upsert_with_no_filter,
                 return_records?: true,
                 return_errors?: true,
                 select: [:id]
               )

      assert length(records) == 2
      assert Enum.all?(records, & &1.id)

      assert [1000, 20_000] == Post |> Ash.read!() |> Enum.map(& &1.price) |> Enum.sort()
    end

    # The correlation key is built per changeset from the upsert identity's keys. When a
    # multi-field identity leaves one key unset (a nullable field left `nil`, as with a
    # natural key like `[barcode, timestamp, order_id, route_id]` where `route_id` is
    # often nil), that key must still appear in the correlation key - otherwise it has
    # fewer fields than the returned row's key and no row correlates, silently dropping
    # every record from the result while still writing them.
    test "bulk upsert returns records when a multi-field identity leaves a key unset (nil)" do
      assert %Ash.BulkResult{status: :success, records: records} =
               Ash.bulk_create(
                 [
                   %{title: "one-a", uniq_one: "a", price: 10},
                   %{title: "one-b", uniq_one: "b", price: 20}
                 ],
                 Post,
                 :create,
                 upsert?: true,
                 upsert_identity: :uniq_one_and_two,
                 upsert_fields: [],
                 return_records?: true,
                 return_errors?: true,
                 select: []
               )

      assert length(records) == 2
      assert Enum.all?(records, & &1.id)

      assert [10, 20] == Post |> Ash.read!() |> Enum.map(& &1.price) |> Enum.sort()
    end

    test "bulk upsert returns skipped records with return_skipped_upsert?" do
      assert [
               {:ok, %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10}},
               {:ok, %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20}},
               {:ok, %{title: "herbert", uniq_if_contains_foo: "3", price: 30}}
             ] =
               Ash.bulk_create!(
                 [
                   %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
                   %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20},
                   %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
                 ],
                 Post,
                 :create,
                 return_stream?: true,
                 return_records?: true
               )
               |> Enum.sort_by(fn {:ok, result} -> result.title end)

      results =
        Ash.bulk_create!(
          [
            %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 10},
            %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 20_000},
            %{title: "herbert", uniq_if_contains_foo: "3", price: 30}
          ],
          Post,
          :upsert_with_no_filter,
          return_stream?: true,
          upsert_condition: expr(price != upsert_conflict(:price)),
          return_errors?: true,
          return_records?: true,
          return_skipped_upsert?: true
        )
        |> Enum.sort_by(fn
          {:ok, result} ->
            result.title

          _ ->
            nil
        end)

      assert [
               {:ok, skipped},
               {:ok, updated},
               {:ok, no_conflict}
             ] = results

      assert skipped.title == "fredfoo"
      assert skipped.price == 10
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped) == true

      assert updated.title == "georgefoo"
      assert updated.price == 20_000
      refute Ash.Resource.get_metadata(updated, :upsert_skipped)

      assert no_conflict.title == "herbert"
      assert no_conflict.price == 30
      refute Ash.Resource.get_metadata(no_conflict, :upsert_skipped)
    end

    test "bulk upsert with return_skipped_upsert? when all records are not skipped" do
      %Ash.BulkResult{records: records, errors: errors} =
        Ash.bulk_create!(
          [
            %{title: "fredfoo", uniq_if_contains_foo: "1foo", price: 100},
            %{title: "georgefoo", uniq_if_contains_foo: "2foo", price: 200}
          ],
          Post,
          :upsert_with_no_filter,
          upsert_condition: expr(price != upsert_conflict(:price)),
          return_errors?: true,
          return_records?: true,
          return_skipped_upsert?: true
        )

      assert errors == []

      assert [row1, row2] = records

      assert row1.title == "fredfoo"
      assert row1.price == 100
      refute Ash.Resource.get_metadata(row1, :upsert_skipped)

      assert row2.title == "georgefoo"
      assert row2.price == 200
      refute Ash.Resource.get_metadata(row2, :upsert_skipped)
    end

    # confirmed that this doesn't work because it can't. An upsert must map to a potentially successful insert.
    # leaving this test here for posterity
    # test "bulk creates can upsert with id" do
    #   org_id = Ash.UUID.generate()

    #   _new_org =
    #     Organization
    #     |> Ash.Changeset.for_create(:create, %{
    #       id: org_id,
    #       title: "Avengers"
    #     })
    #     |> Ash.create!()

    #   assert [
    #            {:ok,
    #             %{
    #               name: "Bruce Banner",
    #               code: "BB01",
    #               must_be_present: "I am Hulk",
    #               organization_id: org_id
    #             }},
    #            {:ok,
    #             %{
    #               name: "Tony Stark",
    #               code: "TS01",
    #               must_be_present: "I am Iron Man",
    #               organization_id: org_id
    #             }}
    #          ] =
    #            Ash.bulk_create!(
    #              [
    #                %{
    #                  name: "Tony Stark",
    #                  code: "TS01",
    #                  must_be_present: "I am Iron Man",
    #                  organization_id: org_id
    #                },
    #                %{
    #                  name: "Bruce Banner",
    #                  code: "BB01",
    #                  must_be_present: "I am Hulk",
    #                  organization_id: org_id
    #                }
    #              ],
    #              Manager,
    #              :create,
    #              return_stream?: true,
    #              return_records?: true,
    #              return_errors?: true
    #            )
    #            |> Enum.sort_by(fn {:ok, result} -> result.name end)

    #   assert [
    #            {:ok,
    #             %{
    #               name: "Bruce Banner",
    #               code: "BB01",
    #               must_be_present: "I am Hulk",
    #               organization_id: org_id,
    #               role: "bone breaker"
    #             }},
    #            {:ok,
    #             %{
    #               name: "Tony Stark",
    #               code: "TS01",
    #               must_be_present: "I am Iron Man",
    #               organization_id: org_id,
    #               role: "master in chief"
    #             }}
    #          ] =
    #            Ash.bulk_create!(
    #              [
    #                %{
    #                  name: "Tony Stark",
    #                  code: "TS01",
    #                  organization_id: org_id,
    #                  role: "master in chief"
    #                },
    #                %{
    #                  name: "Brice Brenner",
    #                  code: "BB01",
    #                  organization_id: org_id,
    #                  role: "bone breaker"
    #                }
    #              ],
    #              Manager,
    #              :create,
    #              upsert?: true,
    #              upsert_identity: :uniq_code,
    #              upsert_fields: [:role],
    #              return_stream?: true,
    #              return_records?: true,
    #              return_errors?: true
    #            )
    #            |> Enum.sort_by(fn
    #              {:ok, result} ->
    #                result.name

    #              _ ->
    #                nil
    #            end)
    # end

    test "bulk creates can create relationships" do
      Ash.bulk_create!(
        [%{title: "fred", rating: %{score: 5}}, %{title: "george", rating: %{score: 0}}],
        Post,
        :create
      )

      assert [
               %{title: "fred", ratings: [%{score: 5}]},
               %{title: "george", ratings: [%{score: 0}]}
             ] =
               Post
               |> Ash.Query.sort(:title)
               |> Ash.Query.load(:ratings)
               |> Ash.read!()
    end

    test "bulk creates with integer primary key return records" do
      %Ash.BulkResult{records: records} =
        Ash.bulk_create!(
          [%{title: "first"}, %{title: "second"}, %{title: "third"}],
          IntegerPost,
          :create,
          return_records?: true
        )

      assert length(records) == 3
    end
  end

  describe "validation errors" do
    test "skips invalid with stop_on_error?: false" do
      assert %{records: [_], errors: [_]} =
               Ash.bulk_create([%{title: "fred"}, %{title: "not allowed"}], Post, :create,
                 stop_on_error?: false,
                 return_records?: true,
                 return_errors?: true
               )
    end

    test "returns errors in the stream" do
      assert [{:ok, _}, {:error, _}] =
               Ash.bulk_create!([%{title: "fred"}, %{title: "not allowed"}], Post, :create,
                 return_records?: true,
                 return_stream?: true,
                 return_errors?: true
               )
               |> Enum.to_list()
    end

    test "handle allow_nil? false correctly" do
      assert %{
               errors: [
                 %Ash.Error.Invalid{errors: [%Ash.Error.Changes.Required{field: :full_name}]}
               ]
             } =
               Ash.bulk_create([%{full_name: ""}], Record, :create,
                 return_records?: true,
                 return_errors?: true
               )
    end
  end

  describe "database errors" do
    test "database errors affect the entire batch" do
      # assert %{records: [_], errors: [_]} =
      Ash.bulk_create(
        [%{title: "fred"}, %{title: "george", organization_id: Ash.UUID.generate()}],
        Post,
        :create,
        return_records?: true
      )

      assert [] =
               Post
               |> Ash.Query.sort(:title)
               |> Ash.read!()
    end

    test "database errors don't affect other batches" do
      Ash.bulk_create(
        [%{title: "george", organization_id: Ash.UUID.generate()}, %{title: "fred"}],
        Post,
        :create,
        stop_on_error?: false,
        return_records?: true,
        batch_size: 1
      )

      assert [%{title: "fred"}] =
               Post
               |> Ash.Query.sort(:title)
               |> Ash.read!()
    end
  end

  describe "nested bulk operations" do
    test "supports bulk_create in after_action callbacks" do
      result =
        Ash.bulk_create!(
          [%{title: "trigger_nested"}],
          Post,
          :create_with_nested_bulk_create,
          return_records?: true,
          authorize?: false
        )

      # Assert the bulk result contains the expected data
      assert %Ash.BulkResult{records: [original_post]} = result
      assert original_post.title == "trigger_nested"

      # Verify all posts that should exist after the nested operation
      all_posts =
        Post
        |> Ash.Query.sort(:title)
        |> Ash.read!()

      # Should have: 1 original + 2 nested = 3 total posts
      assert length(all_posts) == 3

      # Verify we have the expected posts with correct titles
      post_titles = Enum.map(all_posts, & &1.title) |> Enum.sort()
      assert post_titles == ["nested_post_1", "nested_post_2", "trigger_nested"]

      # Verify the specific nested posts were created by the after_action callback
      nested_posts =
        Post
        |> Ash.Query.filter(expr(title in ["nested_post_1", "nested_post_2"]))
        |> Ash.Query.sort(:title)
        |> Ash.read!()

      assert length(nested_posts) == 2
      assert [%{title: "nested_post_1"}, %{title: "nested_post_2"}] = nested_posts

      # Verify that each nested post has proper metadata
      Enum.each(nested_posts, fn post ->
        assert is_binary(post.id)
        assert post.title in ["nested_post_1", "nested_post_2"]
      end)
    end

    test "supports bulk_update in after_action callbacks" do
      # Create the original post - the after_action callback will create and update additional posts
      result =
        Ash.bulk_create!(
          [%{title: "trigger_nested_update"}],
          Post,
          :create_with_nested_bulk_update,
          return_records?: true,
          authorize?: false
        )

      # Assert the bulk result contains the expected data
      assert %Ash.BulkResult{records: [original_post]} = result
      assert original_post.title == "trigger_nested_update"

      # Verify all posts that should exist after the nested operations
      # The after_action callback should have created 2 posts and updated them
      all_posts =
        Post
        |> Ash.Query.sort(:title)
        |> Ash.read!()

      # Should have: 1 original + 2 created and updated = 3 total posts
      assert length(all_posts) == 3

      # Verify the original post still exists
      original_posts =
        Post
        |> Ash.Query.filter(expr(title == "trigger_nested_update"))
        |> Ash.read!()

      assert length(original_posts) == 1
      assert hd(original_posts).title == "trigger_nested_update"

      # Verify the nested posts were created and then updated by the after_action callback
      updated_posts =
        Post
        |> Ash.Query.filter(expr(title == "updated_via_nested_bulk"))
        |> Ash.read!()

      assert length(updated_posts) == 2

      # Verify that the updated posts have proper metadata and were actually updated
      Enum.each(updated_posts, fn post ->
        assert is_binary(post.id)
        assert post.title == "updated_via_nested_bulk"
      end)

      # Verify no posts remain with the intermediate titles (they should have been updated)
      intermediate_posts =
        Post
        |> Ash.Query.filter(expr(title in ["post_to_update_1", "post_to_update_2"]))
        |> Ash.read!()

      assert intermediate_posts == [],
             "Posts should have been updated, not left with intermediate titles"
    end

    test "nested bulk operations handle metadata indexing correctly" do
      # Create multiple posts in the parent bulk operation to test indexing
      # Each parent post's after_action callback will create nested posts
      result =
        Ash.bulk_create!(
          [
            %{title: "trigger_nested"},
            %{title: "trigger_nested_2"}
          ],
          Post,
          :create_with_nested_bulk_create,
          return_records?: true,
          authorize?: false
        )

      # Assert both parent posts were created
      assert %Ash.BulkResult{records: parent_posts} = result
      assert length(parent_posts) == 2

      parent_titles = Enum.map(parent_posts, & &1.title) |> Enum.sort()
      assert parent_titles == ["trigger_nested", "trigger_nested_2"]

      # Verify total posts: 2 parent + (2 nested per parent from after_action) = 6 total
      all_posts = Post |> Ash.Query.sort(:title) |> Ash.read!()
      assert length(all_posts) == 6

      # Count posts by type
      nested_posts =
        Post
        |> Ash.Query.filter(expr(title in ["nested_post_1", "nested_post_2"]))
        |> Ash.read!()

      # Should have 4 nested posts (2 for each parent operation via after_action callbacks)
      assert length(nested_posts) == 4

      # Verify each nested post has proper structure
      Enum.each(nested_posts, fn post ->
        assert is_binary(post.id)
        assert post.title in ["nested_post_1", "nested_post_2"]
      end)
    end
  end

  describe "unconditional bulk upsert positional correlation and empty upsert_fields" do
    defmodule BulkUpsertDomain do
      use Ash.Domain

      resources do
        allow_unregistered?(true)
      end
    end

    defmodule DbDefaultKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_db_default_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:cell_id, :string, allow_nil?: false, generated?: true, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_email_cell, [:email, :cell_id])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_email_cell)
          upsert_fields([:label])
        end
      end
    end

    defmodule NullableKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_nullable_key_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:code, :string, allow_nil?: true, public?: true)
        attribute(:label, :string, allow_nil?: false, public?: true)
      end

      identities do
        identity(:unique_code, [:code])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:code, :label])
          upsert?(true)
          upsert_identity(:unique_code)
          upsert_fields([:label])
        end
      end
    end

    defmodule CalcIdentityItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_calc_identity_items")
        repo(AshPostgres.TestRepo)
        calculations_to_sql(lower_email: "lower(email)")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      calculations do
        calculate(:lower_email, :string, expr(fragment("lower(?)", email)))
      end

      identities do
        identity(:unique_lower_email, [:lower_email])
      end

      actions do
        defaults([:read])

        create :upsert_noop do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_lower_email)
          upsert_fields([])
        end

        create :upsert do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_lower_email)
          upsert_fields([:label])
        end
      end
    end

    defmodule CiStringKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_cistring_key_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :ci_string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_email, [:email])
      end

      actions do
        defaults([:read, create: [:email, :label]])

        create :upsert_noop do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_email)
          upsert_fields([])
        end

        create :upsert do
          accept([:email, :label])
          upsert?(true)
          upsert_identity(:unique_email)
          upsert_fields([:label])
        end
      end
    end

    test "bulk upsert correlates rows whose conflict key includes a DB-defaulted column" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_db_default_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_db_default_items_unique_email_cell_index
        ON bulk_upsert_db_default_items (email, cell_id)
      """)

      %Ash.BulkResult{records: inserted, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "a@example.com", label: "first"},
            %{email: "b@example.com", label: "second"}
          ],
          DbDefaultKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert Enum.map(inserted, &{&1.email, &1.cell_id, &1.label}) == [
               {"a@example.com", "us-east-1", "first"},
               {"b@example.com", "us-east-1", "second"}
             ]

      %Ash.BulkResult{records: updated, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "b@example.com", label: "second-v2"},
            %{email: "a@example.com", label: "first-v2"}
          ],
          DbDefaultKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert Enum.map(updated, &{&1.email, &1.label}) == [
               {"b@example.com", "second-v2"},
               {"a@example.com", "first-v2"}
             ]

      assert Enum.map(updated, & &1.id) == Enum.reverse(Enum.map(inserted, & &1.id))
    end

    test "bulk upsert preserves all rows with NULL conflict keys under NULLS DISTINCT" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_nullable_key_items (
        id uuid PRIMARY KEY,
        code text,
        label text NOT NULL
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_nullable_key_items_unique_code_index
        ON bulk_upsert_nullable_key_items (code)
      """)

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{code: nil, label: "nil-one"},
            %{code: nil, label: "nil-two"}
          ],
          NullableKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      assert Enum.map(records, &{&1.code, &1.label}) == [
               {nil, "nil-one"},
               {nil, "nil-two"}
             ]

      assert length(Enum.uniq(Enum.map(records, & &1.id))) == 2
    end

    test "bulk upsert with upsert_fields: [] works on a calculation-only identity without overwriting the primary key" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_calc_identity_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_calc_identity_items_unique_lower_email_index
        ON bulk_upsert_calc_identity_items (lower(email))
      """)

      %Ash.BulkResult{records: [existing], errors: []} =
        Ash.bulk_create!(
          [%{email: "alice@example.com", label: "original"}],
          CalcIdentityItem,
          :upsert_noop,
          return_records?: true,
          return_errors?: true
        )

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "ALICE@EXAMPLE.COM", label: "ignored"},
            %{email: "bob@example.com", label: "new"}
          ],
          CalcIdentityItem,
          :upsert_noop,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [conflict_row, new_row] = records
      assert conflict_row.id == existing.id
      assert conflict_row.email == "alice@example.com"
      assert conflict_row.label == "original"
      assert new_row.email == "bob@example.com"
      assert new_row.label == "new"
    end

    test "bulk upsert with upsert_fields: [] preserves existing ci_string casing and correlates returned rows" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_cistring_key_items (
        id uuid PRIMARY KEY,
        email citext NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_cistring_key_items_unique_email_index
        ON bulk_upsert_cistring_key_items (email)
      """)

      %Ash.BulkResult{records: [existing], errors: []} =
        Ash.bulk_create!(
          [%{email: "alice@example.com", label: "original"}],
          CiStringKeyItem,
          :upsert_noop,
          return_records?: true,
          return_errors?: true
        )

      %Ash.BulkResult{records: [returned], errors: []} =
        Ash.bulk_create!(
          [%{email: "Alice@Example.com", label: "ignored"}],
          CiStringKeyItem,
          :upsert_noop,
          return_records?: true,
          return_errors?: true
        )

      assert returned.id == existing.id
      assert to_string(returned.email) == "alice@example.com"
      assert returned.label == "original"

      %Ash.BulkResult{records: [normalized], errors: []} =
        Ash.bulk_create!(
          [%{email: "Alice@Example.com", label: "updated"}],
          CiStringKeyItem,
          :create,
          upsert?: true,
          upsert_identity: :unique_email,
          upsert_fields: [:email, :label],
          return_records?: true,
          return_errors?: true
        )

      assert normalized.id == existing.id
      assert to_string(normalized.email) == "Alice@Example.com"
      assert normalized.label == "updated"
    end

    test "bulk upserts do not widen RETURNING with unselected identity keys" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_db_default_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_db_default_items_unique_email_cell_index
        ON bulk_upsert_db_default_items (email, cell_id)
      """)

      parent = self()
      handler = "upsert-returning-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ash_postgres, :test_repo, :query],
        fn _, _, %{query: query}, _ ->
          if String.starts_with?(query, "INSERT") && String.contains?(query, "ON CONFLICT") do
            send(parent, {:upsert_sql, query})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      # Unconditional bulk upsert: RETURNING should not widen beyond selected :id.
      %Ash.BulkResult{records: [_, _], errors: []} =
        Ash.bulk_create!(
          [
            %{email: "a@example.com", label: "one"},
            %{email: "b@example.com", label: "two"}
          ],
          DbDefaultKeyItem,
          :upsert,
          select: [:id],
          return_records?: true,
          return_errors?: true
        )

      assert_receive {:upsert_sql, unconditional_bulk_sql}
      [_, unconditional_returning] = String.split(unconditional_bulk_sql, " RETURNING ")
      assert unconditional_returning =~ ~s("id")
      refute unconditional_returning =~ ~s("email")
      refute unconditional_returning =~ ~s("cell_id")

      # Single-row conditional upsert: RETURNING still does not need key widening.
      DbDefaultKeyItem
      |> Ash.Changeset.for_create(:upsert, %{email: "c@example.com", label: "three"},
        upsert_condition: expr(label != upsert_conflict(:label))
      )
      |> Ash.Changeset.select([:id])
      |> Ash.create!()

      assert_receive {:upsert_sql, single_conditional_sql}
      [_, single_returning] = String.split(single_conditional_sql, " RETURNING ")
      assert single_returning =~ ~s("id")
      refute single_returning =~ ~s("email")
      refute single_returning =~ ~s("cell_id")

      # Conditional bulk upsert: skipped rows are matched by primary key, not by identity keys.
      %Ash.BulkResult{records: [_], errors: []} =
        Ash.bulk_create!(
          [%{email: "d@example.com", label: "four"}],
          DbDefaultKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          select: [:id],
          return_records?: true,
          return_errors?: true
        )

      assert_receive {:upsert_sql, conditional_bulk_sql}
      [_, conditional_returning] = String.split(conditional_bulk_sql, " RETURNING ")
      assert conditional_returning =~ ~s("id")
      refute conditional_returning =~ ~s("email")
      refute conditional_returning =~ ~s("cell_id")
    end

    test "conditional bulk upsert with zero skipped rows correlates in one pass without reloading" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_db_default_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_db_default_items_unique_email_cell_index
        ON bulk_upsert_db_default_items (email, cell_id)
      """)

      parent = self()
      handler = "zero-skip-select-#{System.unique_integer()}"

      :telemetry.attach(
        handler,
        [:ash_postgres, :test_repo, :query],
        fn _, _, %{query: query}, _ ->
          if String.starts_with?(query, "SELECT") &&
               String.contains?(query, "bulk_upsert_db_default_items") do
            send(parent, {:reload_select, query})
          end
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler) end)

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "a@example.com", label: "first"},
            %{email: "b@example.com", label: "second"}
          ],
          DbDefaultKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert Enum.map(records, &{&1.email, &1.cell_id, &1.label}) == [
               {"a@example.com", "us-east-1", "first"},
               {"b@example.com", "us-east-1", "second"}
             ]

      refute_received {:reload_select, _}
    end

    test "unconditional bulk upsert returns an error when a BEFORE trigger suppresses a row" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_db_default_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_db_default_items_unique_email_cell_index
        ON bulk_upsert_db_default_items (email, cell_id)
      """)

      AshPostgres.TestRepo.query!("""
      CREATE FUNCTION suppress_drop_email() RETURNS trigger AS $$
      BEGIN
        IF NEW.email = 'drop@example.com' THEN
          RETURN NULL;
        END IF;
        RETURN NEW;
      END;
      $$ LANGUAGE plpgsql;
      """)

      AshPostgres.TestRepo.query!("""
      CREATE TRIGGER suppress_drop_email_trigger
      BEFORE INSERT ON bulk_upsert_db_default_items
      FOR EACH ROW EXECUTE FUNCTION suppress_drop_email();
      """)

      result =
        Ash.bulk_create(
          [
            %{email: "drop@example.com", label: "dropped"},
            %{email: "keep@example.com", label: "kept"}
          ],
          DbDefaultKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true
        )

      assert result.status == :error

      assert Enum.any?(result.errors, fn err ->
               Exception.message(err) =~ "different number of rows than input changesets"
             end)
    end
  end

  describe "conditional bulk upsert correlation" do
    alias AshPostgres.BulkCreateTest.{
      BulkUpsertDomain,
      CalcIdentityItem,
      CiStringKeyItem,
      DbDefaultKeyItem,
      NullableKeyItem
    }

    defmodule DecimalTimestampKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_decimal_ts_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:amount, :decimal, allow_nil?: false, public?: true)
        attribute(:recorded_at, :utc_datetime_usec, allow_nil?: false, public?: true)
        attribute(:version, :integer, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_amount_at, [:amount, :recorded_at])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:amount, :recorded_at, :version, :label])
          upsert?(true)
          upsert_identity(:unique_amount_at)
          upsert_fields([:version, :label])
        end
      end
    end

    defmodule CCollationItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_c_collation_items")
        repo(AshPostgres.TestRepo)
        calculations_to_sql(lower_email: ~s[lower(email COLLATE "C")])
        identity_index_names(unique_key: "bulk_upsert_c_collation_items_unique_lower_email_index")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      calculations do
        calculate(:lower_email, :string, expr(string_downcase(email)))
      end

      identities do
        identity(:unique_key, [:lower_email])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept(:*)
          upsert?(true)
          upsert_identity(:unique_key)
          upsert_fields([:label])
        end
      end
    end

    defmodule SerialItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_serial_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        integer_primary_key(:id)
        attribute(:code, :string, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_key, [:code])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept(:*)
          upsert?(true)
          upsert_identity(:unique_key)
          upsert_fields([:label])
        end
      end
    end

    defmodule PartialItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_partial_items")
        repo(AshPostgres.TestRepo)
        identity_wheres_to_sql(unique_key: "active")
      end

      attributes do
        integer_primary_key(:id)
        attribute(:code, :string, public?: true)
        attribute(:active, :boolean, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_key, [:code], where: expr(active == true))
      end

      actions do
        defaults([:read])

        create :upsert do
          accept(:*)
          upsert?(true)
          upsert_identity(:unique_key)
          upsert_fields([:label])
        end
      end
    end

    defmodule NoPkeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      resource do
        require_primary_key?(false)
      end

      postgres do
        table("bulk_upsert_no_pkey_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        attribute(:code, :ci_string, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_key, [:code])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept(:*)
          upsert?(true)
          upsert_identity(:unique_key)
          upsert_fields([:label])
        end
      end
    end

    defmodule NilsNotDistinctKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_nils_not_distinct_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:code, :string, allow_nil?: false, public?: true)
        attribute(:scope, :string, allow_nil?: true, public?: true)
        attribute(:version, :integer, allow_nil?: false, public?: true)
      end

      identities do
        identity(:unique_code_scope, [:code, :scope], nils_distinct?: false)
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:code, :scope, :version])
          upsert?(true)
          upsert_identity(:unique_code_scope)
          upsert_fields([:version])
        end
      end
    end

    defmodule PureCalcIdentityItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_pure_calc_items")
        repo(AshPostgres.TestRepo)
        calculations_to_sql(lower_email: "lower(email)")
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:email, :string, allow_nil?: false, public?: true)
        attribute(:version, :integer, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      calculations do
        calculate(:lower_email, :string, expr(string_downcase(email)))
      end

      identities do
        identity(:unique_lower_email, [:lower_email])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:email, :version, :label])
          upsert?(true)
          upsert_identity(:unique_lower_email)
          upsert_fields([:version, :label])
        end
      end
    end

    defmodule AtomicKeyItem do
      use Ash.Resource,
        domain: BulkUpsertDomain,
        data_layer: AshPostgres.DataLayer

      postgres do
        table("bulk_upsert_atomic_key_items")
        repo(AshPostgres.TestRepo)
      end

      attributes do
        uuid_primary_key(:id)
        attribute(:code, :string, allow_nil?: false, public?: true)
        attribute(:bucket, :ci_string, allow_nil?: false, public?: true)
        attribute(:label, :string, public?: true)
      end

      identities do
        identity(:unique_code_bucket, [:code, :bucket])
      end

      actions do
        defaults([:read])

        create :upsert do
          accept([:code, :bucket, :label])
          upsert?(true)
          upsert_identity(:unique_code_bucket)
          upsert_fields([:label])
        end

        create :upsert_atomic_bucket do
          accept([:code, :label])
          change(atomic_set(:bucket, expr(fragment("(SELECT 'shared')"))))
          upsert?(true)
          upsert_identity(:unique_code_bucket)
          upsert_fields([:label])
        end
      end
    end

    test "conditional bulk upsert correlates ci_string keys and reloads skipped rows" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_cistring_key_items (
        id uuid PRIMARY KEY,
        email citext NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_cistring_key_items_unique_email_index
        ON bulk_upsert_cistring_key_items (email)
      """)

      %Ash.BulkResult{records: [alice, carol], errors: []} =
        Ash.bulk_create!(
          [
            %{email: "alice@example.com", label: "keep"},
            %{email: "carol@example.com", label: "old"}
          ],
          CiStringKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      %Ash.BulkResult{records: non_skipped, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "Alice@Example.com", label: "keep"},
            %{email: "Bob@Example.com", label: "inserted"},
            %{email: "CAROL@Example.com", label: "updated"}
          ],
          CiStringKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      assert Enum.map(non_skipped, &{to_string(&1.email), &1.label}) == [
               {"Bob@Example.com", "inserted"},
               {"carol@example.com", "updated"}
             ]

      assert Enum.at(non_skipped, 1).id == carol.id

      %Ash.BulkResult{records: with_skipped, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "ALICE@EXAMPLE.COM", label: "keep"},
            %{email: "carol@example.com", label: "updated-again"}
          ],
          CiStringKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [skipped_alice, updated_carol] = with_skipped
      assert skipped_alice.id == alice.id
      assert Ash.Resource.get_metadata(skipped_alice, :upsert_skipped) == true
      assert updated_carol.id == carol.id
      assert updated_carol.label == "updated-again"
      refute Ash.Resource.get_metadata(updated_carol, :upsert_skipped)
    end

    test "conditional bulk upsert correlates Decimal scale and DateTime precision differences" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_decimal_ts_items (
        id uuid PRIMARY KEY,
        amount numeric NOT NULL,
        recorded_at timestamptz NOT NULL,
        version integer NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_decimal_ts_items_unique_amount_at_index
        ON bulk_upsert_decimal_ts_items (amount, recorded_at)
      """)

      t1_stored = ~U[2026-01-01 00:00:00.123000Z]
      t2_stored = ~U[2026-01-02 00:00:00.500000Z]

      %Ash.BulkResult{records: [existing1, existing2], errors: []} =
        Ash.bulk_create!(
          [
            %{amount: Decimal.new("1.00"), recorded_at: t1_stored, version: 5, label: "v5"},
            %{amount: Decimal.new("2.00"), recorded_at: t2_stored, version: 1, label: "v1"}
          ],
          DecimalTimestampKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      %Ash.BulkResult{records: with_skipped, errors: []} =
        Ash.bulk_create!(
          [
            %{
              amount: Decimal.new("1.0"),
              recorded_at: ~U[2026-01-01 00:00:00.123Z],
              version: 3,
              label: "skip"
            },
            %{
              amount: Decimal.new("2.0"),
              recorded_at: ~U[2026-01-02 00:00:00.5Z],
              version: 4,
              label: "v4"
            }
          ],
          DecimalTimestampKeyItem,
          :upsert,
          upsert_condition: expr(version < upsert_conflict(:version)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [skipped1, updated2] = with_skipped
      assert skipped1.id == existing1.id
      assert skipped1.label == "v5"
      assert Ash.Resource.get_metadata(skipped1, :upsert_skipped) == true
      assert updated2.id == existing2.id
      assert updated2.label == "v4"
      refute Ash.Resource.get_metadata(updated2, :upsert_skipped)
    end

    test "conditional bulk upsert preserves multiple nil keys under NULLS DISTINCT alongside a skipped conflict" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_nullable_key_items (
        id uuid PRIMARY KEY,
        code text,
        label text NOT NULL
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_nullable_key_items_unique_code_index
        ON bulk_upsert_nullable_key_items (code)
      """)

      %Ash.BulkResult{records: [existing], errors: []} =
        Ash.bulk_create!(
          [%{code: "dup", label: "keep"}],
          NullableKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true
        )

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{code: nil, label: "first-nil"},
            %{code: "dup", label: "keep"},
            %{code: nil, label: "second-nil"}
          ],
          NullableKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [nil_first, skipped_dup, nil_second] = records
      assert nil_first.label == "first-nil"
      assert nil_first.code == nil
      refute Ash.Resource.get_metadata(nil_first, :upsert_skipped)

      assert skipped_dup.id == existing.id
      assert Ash.Resource.get_metadata(skipped_dup, :upsert_skipped) == true

      assert nil_second.label == "second-nil"
      assert nil_second.code == nil
      refute Ash.Resource.get_metadata(nil_second, :upsert_skipped)
      refute nil_first.id == nil_second.id
    end

    @tag :postgres_15
    test "conditional bulk upsert reloads skipped nil keys under nils_distinct?: false via IS NULL" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_nils_not_distinct_items (
        id uuid PRIMARY KEY,
        code text NOT NULL,
        scope text,
        version integer NOT NULL
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_nils_not_distinct_items_unique_code_scope_index
        ON bulk_upsert_nils_not_distinct_items (code, scope) NULLS NOT DISTINCT
      """)

      %Ash.BulkResult{records: [_other, existing_alpha, existing_gamma], errors: []} =
        Ash.bulk_create!(
          [
            %{code: "alpha", scope: "other", version: 99},
            %{code: "alpha", scope: nil, version: 5},
            %{code: "gamma", scope: nil, version: 7}
          ],
          NilsNotDistinctKeyItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{code: "alpha", version: 2},
            %{code: "gamma", scope: nil, version: 3},
            %{code: "beta", scope: nil, version: 1}
          ],
          NilsNotDistinctKeyItem,
          :upsert,
          upsert_condition: expr(version < upsert_conflict(:version)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [skipped_alpha, skipped_gamma, inserted_beta] = records
      assert skipped_alpha.id == existing_alpha.id
      assert skipped_alpha.version == 5
      assert Ash.Resource.get_metadata(skipped_alpha, :upsert_skipped) == true
      assert skipped_gamma.id == existing_gamma.id
      assert skipped_gamma.version == 7
      assert Ash.Resource.get_metadata(skipped_gamma, :upsert_skipped) == true
      assert inserted_beta.code == "beta"
      assert inserted_beta.scope == nil
      refute Ash.Resource.get_metadata(inserted_beta, :upsert_skipped)
    end

    test "conditional bulk upsert correlates pure Ash calculation identity keys with select: [:id]" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_pure_calc_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        version integer NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_pure_calc_items_unique_lower_email_index
        ON bulk_upsert_pure_calc_items (lower(email))
      """)

      %Ash.BulkResult{records: [alice, bob], errors: []} =
        Ash.bulk_create!(
          [
            %{email: "Alice@Example.com", version: 5, label: "keep"},
            %{email: "Bob@Example.com", version: 1, label: "old"}
          ],
          PureCalcIdentityItem,
          :upsert,
          return_records?: true,
          return_errors?: true,
          sorted?: true
        )

      %Ash.BulkResult{records: records, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "alice@example.com", version: 2, label: "skip"},
            %{email: "BOB@EXAMPLE.COM", version: 3, label: "new"}
          ],
          PureCalcIdentityItem,
          :upsert,
          upsert_condition: expr(version < upsert_conflict(:version)),
          select: [:id],
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert [skipped_alice, updated_bob] = records
      assert skipped_alice.id == alice.id
      assert Ash.Resource.get_metadata(skipped_alice, :upsert_skipped) == true
      assert updated_bob.id == bob.id
      refute Ash.Resource.get_metadata(updated_bob, :upsert_skipped)
    end

    test "conditional bulk upsert correlates SQL fragment calculation identities" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_calc_identity_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_calc_identity_items_unique_lower_email_index
        ON bulk_upsert_calc_identity_items (lower(email))
      """)

      %{records: [alice, bob]} =
        Ash.bulk_create!(
          [
            %{email: "alice@example.com", label: "keep"},
            %{email: "bob@example.com", label: "old"}
          ],
          CalcIdentityItem,
          :upsert,
          return_records?: true,
          sorted?: true
        )

      assert %Ash.BulkResult{status: :success, records: [skipped, updated]} =
               Ash.bulk_create(
                 [
                   %{email: "ALICE@EXAMPLE.COM", label: "keep"},
                   %{email: "BOB@example.com", label: "new"}
                 ],
                 CalcIdentityItem,
                 :upsert,
                 upsert_condition: expr(label != upsert_conflict(:label)),
                 return_records?: true,
                 return_skipped_upsert?: true,
                 return_errors?: true,
                 sorted?: true
               )

      assert skipped.id == alice.id
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert updated.id == bob.id
      assert updated.label == "new"
    end

    test "conditional bulk upsert matches calculation identities with the database's semantics" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_c_collation_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_c_collation_items_unique_lower_email_index
        ON bulk_upsert_c_collation_items (lower(email COLLATE "C"))
      """)

      %{records: [accented, bob]} =
        Ash.bulk_create!(
          [%{email: "É@Example.com", label: "keep"}, %{email: "bob@example.com", label: "old"}],
          CCollationItem,
          :upsert,
          return_records?: true,
          sorted?: true
        )

      # `lower/1` leaves "É" alone in the C collation, but `String.downcase/1` does not
      %{records: [skipped, updated]} =
        Ash.bulk_create!(
          [%{email: "É@example.com", label: "keep"}, %{email: "BOB@example.com", label: "new"}],
          CCollationItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert skipped.id == accented.id
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert updated.id == bob.id
    end

    test "conditional bulk upsert correlates inserted rows with generated primary keys" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_serial_items (id bigserial PRIMARY KEY, code text UNIQUE, label text)
      """)

      %{records: [dup]} =
        Ash.bulk_create!([%{code: "dup", label: "keep"}], SerialItem, :upsert,
          return_records?: true
        )

      %{records: records} =
        Ash.bulk_create!(
          [
            %{label: "first-nil"},
            %{code: "dup", label: "keep"},
            %{code: "new", label: "new"},
            %{label: "second-nil"}
          ],
          SerialItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert Enum.map(records, & &1.label) == ["first-nil", "keep", "new", "second-nil"]
      assert Enum.at(records, 1).id == dup.id
    end

    test "conditional bulk upsert leaves out rows it cannot find by DB-defaulted conflict keys" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_db_default_items (
        id uuid PRIMARY KEY,
        email text NOT NULL,
        cell_id text NOT NULL DEFAULT 'us-east-1',
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_db_default_items_unique_email_cell_index
        ON bulk_upsert_db_default_items (email, cell_id)
      """)

      AshPostgres.TestRepo.query!(
        "INSERT INTO bulk_upsert_db_default_items (id, email, cell_id, label) VALUES ($1, 'a@example.com', 'us-east-1', 'keep'), ($2, 'a@example.com', 'eu-west-1', 'other-cell')",
        [Ecto.UUID.dump!(Ash.UUID.generate()), Ecto.UUID.dump!(Ash.UUID.generate())]
      )

      log =
        capture_log(fn ->
          result =
            Ash.bulk_create(
              [
                %{email: "a@example.com", label: "keep"},
                %{email: "b@example.com", label: "new"}
              ],
              DbDefaultKeyItem,
              :upsert,
              upsert_condition: expr(label != upsert_conflict(:label)),
              return_records?: true,
              return_skipped_upsert?: true,
              return_errors?: true
            )

          assert %Ash.BulkResult{status: :success, records: [%{email: "b@example.com"}]} = result
        end)

      assert log =~ "conflict key :cell_id is omitted and populated by the database"
    end

    test "conditional bulk upsert correlates conflict keys set by create_atomics" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_atomic_key_items (
        id uuid PRIMARY KEY,
        code text NOT NULL,
        bucket citext NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_atomic_key_items_unique_code_bucket_index
        ON bulk_upsert_atomic_key_items (code, bucket)
      """)

      %{records: [a, b]} =
        Ash.bulk_create!(
          [
            %{code: "a", bucket: "SHARED", label: "keep"},
            %{code: "b", bucket: "shared", label: "old"}
          ],
          AtomicKeyItem,
          :upsert,
          return_records?: true,
          sorted?: true
        )

      %{records: [skipped, updated, inserted]} =
        Ash.bulk_create!(
          [%{code: "a", label: "keep"}, %{code: "b", label: "new"}, %{code: "c", label: "new"}],
          AtomicKeyItem,
          :upsert_atomic_bucket,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert skipped.id == a.id
      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      assert updated.id == b.id
      assert updated.label == "new"
      assert inserted.code == "c"

      single =
        AtomicKeyItem
        |> Ash.Changeset.for_create(:upsert_atomic_bucket, %{code: "a", label: "keep"},
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_skipped_upsert?: true
        )
        |> Ash.create!()

      assert single.id == a.id
    end

    test "conditional bulk upsert ignores rows that inputs outside of a partial identity match" do
      AshPostgres.TestRepo.query!(
        "CREATE TABLE bulk_upsert_partial_items (id bigserial PRIMARY KEY, code text, active boolean, label text)"
      )

      AshPostgres.TestRepo.query!(
        "CREATE UNIQUE INDEX bulk_upsert_partial_items_unique_key_index ON bulk_upsert_partial_items (code) WHERE active"
      )

      %{records: [a, b]} =
        Ash.bulk_create!(
          [%{code: "a", active: true, label: "keep"}, %{code: "b", active: true, label: "old"}],
          PartialItem,
          :upsert,
          return_records?: true,
          sorted?: true
        )

      %{records: records} =
        Ash.bulk_create!(
          [
            %{code: "a", active: true, label: "keep"},
            %{code: "b", active: true, label: "new"},
            %{code: "b", active: false, label: "inactive"}
          ],
          PartialItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert [%{label: "keep"}, %{label: "new"}, %{label: "inactive"} = inactive] = records
      assert Enum.map(Enum.take(records, 2), & &1.id) == [a.id, b.id]
      refute inactive.id in [a.id, b.id]
    end

    test "conditional bulk upsert correlates resources without a primary key" do
      AshPostgres.TestRepo.query!(
        "CREATE TABLE bulk_upsert_no_pkey_items (code citext UNIQUE, label text)"
      )

      Ash.bulk_create!(
        [%{code: "a", label: "keep"}, %{code: "b", label: "old"}],
        NoPkeyItem,
        :upsert
      )

      %{records: records} =
        Ash.bulk_create!(
          [%{code: "A", label: "keep"}, %{code: "B", label: "new"}, %{code: "c", label: "new"}],
          NoPkeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert Enum.map(records, &{to_string(&1.code), &1.label}) == [
               {"a", "keep"},
               {"b", "new"},
               {"c", "new"}
             ]
    end

    test "conditional bulk upsert attributes a written row to the last of its duplicate conflict keys" do
      AshPostgres.TestRepo.query!("""
      CREATE TABLE bulk_upsert_cistring_key_items (
        id uuid PRIMARY KEY,
        email citext NOT NULL,
        label text
      )
      """)

      AshPostgres.TestRepo.query!("""
      CREATE UNIQUE INDEX bulk_upsert_cistring_key_items_unique_email_index
        ON bulk_upsert_cistring_key_items (email)
      """)

      Ash.bulk_create!(
        [%{email: "alice@example.com", label: "keep"}],
        CiStringKeyItem,
        :upsert,
        return_records?: true
      )

      # PostgreSQL raises if a statement affects a row again after writing it
      %{records: [skipped, updated]} =
        Ash.bulk_create!(
          [
            %{email: "alice@example.com", label: "keep"},
            %{email: "ALICE@EXAMPLE.COM", label: "changed"}
          ],
          CiStringKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          sorted?: true
        )

      assert Ash.Resource.get_metadata(skipped, :upsert_skipped)
      refute Ash.Resource.get_metadata(updated, :upsert_skipped)
      assert updated.label == "changed"
      assert updated.id == skipped.id

      # When every duplicate row in the batch is skipped, they are all skipped.
      %Ash.BulkResult{records: all_skipped, errors: []} =
        Ash.bulk_create!(
          [
            %{email: "alice@example.com", label: "changed"},
            %{email: "ALICE@EXAMPLE.COM", label: "changed"}
          ],
          CiStringKeyItem,
          :upsert,
          upsert_condition: expr(label != upsert_conflict(:label)),
          return_records?: true,
          return_skipped_upsert?: true,
          return_errors?: true,
          sorted?: true
        )

      assert length(all_skipped) == 2
      assert Enum.all?(all_skipped, &(Ash.Resource.get_metadata(&1, :upsert_skipped) == true))
    end
  end
end
