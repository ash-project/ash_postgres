# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgresTest do
  use AshPostgres.RepoCase, async: false
  import ExUnit.CaptureLog

  # True for a held post. It can only be decided against the records. The hold
  # is in the title, or in an attribute that is not selected by default.
  defmodule Held do
    @moduledoc false
    use Ash.Policy.Check

    def describe(_), do: "the post is held"
    def strict_check(_actor, _authorizer, _opts), do: {:ok, :unknown}

    def check(_actor, records, _authorizer, _opts),
      do: Enum.filter(records, &("held" in [&1.title, &1.not_selected_by_default]))
  end

  defmodule NotHeld do
    @moduledoc false
    use Ash.Policy.Check

    def describe(_), do: "the post is not held"
    def strict_check(_actor, _authorizer, _opts), do: {:ok, :unknown}

    def check(_actor, records, _authorizer, _opts),
      do: Enum.reject(records, &("held" in [&1.title, &1.not_selected_by_default]))
  end

  defmodule RuntimeCheckDomain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered?(true)
    end
  end

  # A held post may not be changed or deleted, written two ways.
  defmodule RuntimeCheckPost do
    @moduledoc false
    use Ash.Resource,
      domain: AshPostgresTest.RuntimeCheckDomain,
      data_layer: AshPostgres.DataLayer,
      authorizers: [Ash.Policy.Authorizer]

    postgres do
      table("posts")
      repo(AshPostgres.TestRepo)
      migrate?(false)
    end

    actions do
      defaults([:read, create: [:title, :not_selected_by_default]])

      for name <- [:forbid_if_held, :authorize_if_not_held] do
        update name do
          accept([:title])
          require_atomic?(false)
        end

        destroy :"#{name}_destroy" do
          require_atomic?(false)
        end
      end
    end

    attributes do
      uuid_primary_key(:id, writable?: true)

      attribute(:title, :string) do
        public?(true)
        source(:title_column)
      end

      attribute :not_selected_by_default, :string do
        select_by_default?(false)
      end
    end

    policies do
      policy action_type([:read, :create]) do
        authorize_if(always())
      end

      policy action([:forbid_if_held, :forbid_if_held_destroy]) do
        access_type(:runtime)
        forbid_if(Held)
        authorize_if(always())
      end

      policy action([:authorize_if_not_held, :authorize_if_not_held_destroy]) do
        access_type(:runtime)
        authorize_if(NotHeld)
      end
    end
  end

  test "transaction metadata is given to on_transaction_begin" do
    AshPostgres.Test.Post
    |> Ash.Changeset.for_create(:create, %{title: "title"})
    |> Ash.Changeset.after_action(fn _, result ->
      {:ok, result}
    end)
    |> Ash.create!()

    assert_receive %{
      type: :create,
      metadata: %{action: :create, actor: nil, resource: AshPostgres.Test.Post}
    }
  end

  test "filter policies are applied in create" do
    assert_raise Ash.Error.Forbidden, fn ->
      AshPostgres.Test.Post
      |> Ash.Changeset.for_create(:create, %{title: "worst"}, authorize?: true)
      |> Ash.create!()
    end
  end

  test "filter policies are applied in update" do
    post =
      AshPostgres.Test.Post
      |> Ash.Changeset.for_create(:create, %{title: "good"})
      |> Ash.create!()

    assert_raise Ash.Error.Forbidden, fn ->
      post
      |> Ash.Changeset.for_update(:update, %{title: "bad"},
        authorize?: true,
        actor: nil,
        actor: %{id: Ash.UUID.generate()}
      )
      |> Ash.update!(
        authorize?: true,
        actor: nil
      )
      |> Map.get(:title)
    end
  end

  # ETS and Mnesia return every attribute whatever is selected, so only a SQL
  # data layer shows whether `check/4` is given the whole record. The whole
  # record includes the attributes that are not selected by default.
  for action <- [:forbid_if_held, :authorize_if_not_held],
      attribute <- [:title, :not_selected_by_default] do
    describe "a runtime check on #{action} that reads #{attribute}" do
      setup do
        open = Ash.create!(RuntimeCheckPost, %{title: "open"}, authorize?: false)

        held =
          Ash.create!(RuntimeCheckPost, %{unquote(attribute) => "held"}, authorize?: false)

        %{open: open, held: held, actor: %{id: 1}}
      end

      test "forbids updating the held post and allows the open one", ctx do
        update = &Ash.update(&1, %{title: "changed"}, action: unquote(action), actor: ctx.actor)

        assert {:error, %Ash.Error.Forbidden{}} = update.(ctx.held)
        assert {:ok, _} = update.(ctx.open)
      end

      test "forbids destroying the held post and allows the open one", ctx do
        destroy = &Ash.destroy(&1, action: :"#{unquote(action)}_destroy", actor: ctx.actor)

        assert {:error, %Ash.Error.Forbidden{}} = destroy.(ctx.held)
        assert :ok = destroy.(ctx.open)

        assert [ctx.held.id] ==
                 RuntimeCheckPost |> Ash.read!(authorize?: false) |> Enum.map(& &1.id)
      end
    end
  end

  test "it does not run queries for exists/2 expressions that can be determined from loaded data" do
    author =
      AshPostgres.Test.Author
      |> Ash.Changeset.for_create(:create, %{}, authorize?: false)
      |> Ash.create!()

    post =
      AshPostgres.Test.Post
      |> Ash.Changeset.for_create(:create, %{title: "good", author_id: author.id})
      |> Ash.create!()
      |> Ash.load!(:author)

    log =
      capture_log(fn ->
        post
        |> Ash.Changeset.for_update(:update_if_author, %{title: "bad"},
          authorize?: true,
          actor: nil,
          actor: author
        )
        |> then(&AshPostgres.Test.Post.can_update_if_author?(author, &1, reuse_values?: true))
      end)

    assert log == ""
  end
end
