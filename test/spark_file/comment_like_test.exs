# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.CommentLikeTest do
  use ExUnit.Case, async: false

  alias SparkExamples.Accounts.User
  alias SparkExamples.Groups.{Bite, Group, Membership}
  alias SparkExamples.Reviews.{Comment, CommentLike, Signals}

  import Ash.Signals.Test, only: [assert_emits_signal: 4]

  @resources [User, Group, Membership, Bite, Comment, CommentLike]

  setup_all do
    sources =
      for name <- ["comment_like.spark", "comment_like_support.spark"] do
        path = Path.join([__DIR__, "fixtures", name])
        {path, File.read!(path)}
      end

    modules =
      sources
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_comment_like.ex")

    for domain <- [SparkExamples.Accounts, SparkExamples.Groups, SparkExamples.Reviews] do
      Ash.DataLayer.Mnesia.start(domain)
    end

    on_exit(fn ->
      for resource <- @resources do
        :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(resource))
      end

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    :ok
  end

  setup do
    for resource <- @resources do
      {:atomic, :ok} = :mnesia.clear_table(Ash.DataLayer.Mnesia.Info.table(resource))
    end

    group = create!(Group)
    bite = create!(Bite, %{group_id: group.id})
    private_comment = create!(Comment, %{bite_id: bite.id})
    public_comment = create!(Comment)
    active = create!(User)
    inactive = create!(User)
    other = create!(User)
    outsider = create!(User)

    for {user, status} <- [{active, :active}, {inactive, :inactive}, {other, :active}] do
      create!(Membership, %{
        group_id: group.id,
        user_id: user.id,
        status: status,
        label: if(status == :active, do: "member")
      })
    end

    other_group = create!(Group)
    create!(Membership, %{group_id: other_group.id, user_id: outsider.id, status: :active})

    %{
      active: active,
      inactive: inactive,
      other: other,
      outsider: outsider,
      private: private_comment,
      public: public_comment
    }
  end

  test "only an active member can like a group comment and the actor owns the like", ctx do
    assert {:error, %Ash.Error.Forbidden{}} = like(ctx.private, ctx.inactive)
    assert {:error, %Ash.Error.Forbidden{}} = like(ctx.private, ctx.outsider)
    assert {:error, _} = like(ctx.private, nil)

    assert {:ok, liked} = like(ctx.private, ctx.active)
    assert liked.user_id == ctx.active.id
    assert liked.comment_id == ctx.private.id
    assert liked.inserted_at
    assert Ash.DataLayer.Mnesia.Info.table(User) == :spark_comment_like_users
    assert Ash.get!(User, ctx.active.id).id == ctx.active.id
    assert Ash.Resource.Info.description(CommentLike) == "A like on a review comment."

    assert %{kind: :first, relationship_path: [:comment], field: :id} =
             Ash.Resource.Info.aggregate(CommentLike, :"reviewed-comment-id")

    assert %{
             relationship_path: [:comment, :bite, :group, :memberships],
             join_filters: [%{relationship_path: [:comment, :bite]}]
           } = Ash.Resource.Info.aggregate(CommentLike, :active_members)

    assert Ash.Resource.Info.primary_key(CommentLike) == [:user_id, :comment_id]
    assert {:error, %Ash.Error.Invalid{}} = like(ctx.private, ctx.active)
  end

  test "a successful like emits the same-name signal fields from its record", ctx do
    comment_id = ctx.private.id

    assert {:ok, %{comment_id: ^comment_id, inserted_at: recorded_at}} =
             assert_emits_signal(
               Signals,
               :comment_liked,
               %{comment_id: ^comment_id, inserted_at: emitted_at},
               fn -> like(ctx.private, ctx.active) end
             )

    assert emitted_at == recorded_at
  end

  test "reads filter group likes and any signed-in actor can like a public comment", ctx do
    assert {:error, _} = like(ctx.public, nil)
    assert {:ok, _} = like(ctx.public, ctx.outsider)
    assert {:ok, _} = like(ctx.private, ctx.active)

    assert visible_ids(ctx.active) == Enum.sort([ctx.public.id, ctx.private.id])
    assert visible_ids(ctx.inactive) == [ctx.public.id]
    assert visible_ids(ctx.outsider) == [ctx.public.id]
    assert visible_ids(nil) == [ctx.public.id]
  end

  test "an aggregate can count another resource using a relationship on the parent", ctx do
    assert {:ok, private_like} = like(ctx.private, ctx.active)
    assert {:ok, public_like} = like(ctx.public, ctx.active)

    assert [
             %{active_members: 2, group_active_members: 2, comment: %Ash.NotLoaded{}},
             %{group_active_members: 0}
           ] =
             Ash.load!([private_like, public_like], [:active_members, :group_active_members],
               actor: ctx.active
             )
  end

  test "a direct-resource list aggregate preserves distinct values and includes nil", ctx do
    assert {:ok, liked} = like(ctx.private, ctx.active)

    assert %{group_membership_labels: ["member", nil]} =
             Ash.load!(liked, :group_membership_labels, actor: ctx.active)
  end

  test "exists can query another resource and correlate it with the loaded record", ctx do
    assert {:ok, liked} = like(ctx.private, ctx.active)

    assert %{has_memberships: true, has_active_membership: true} =
             Ash.load!(liked, [:has_memberships, :has_active_membership], actor: ctx.active)

    assert [%{comment_id: comment_id}] =
             CommentLike
             |> Ash.Query.for_read(:by_membership, %{expected_comment: ctx.private.id})
             |> Ash.read!(actor: ctx.active)

    assert comment_id == liked.comment_id

    assert [] =
             CommentLike
             |> Ash.Query.for_read(:by_membership, %{expected_comment: ctx.public.id})
             |> Ash.read!(actor: ctx.active)

    for actor <- [ctx.inactive, ctx.outsider] do
      assert %{has_active_membership: false} =
               Ash.load!(liked, :has_active_membership, actor: actor, authorize?: false)
    end
  end

  test "only the owner can destroy a like and group membership is checked again", ctx do
    assert {:ok, liked} = like(ctx.private, ctx.active)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.destroy(liked, actor: ctx.other, authorize?: true)

    membership =
      Ash.read!(Membership, authorize?: false)
      |> Enum.find(&(&1.user_id == ctx.active.id))

    Ash.destroy!(membership |> Ash.Changeset.for_destroy(:destroy), authorize?: false)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.destroy(liked, actor: ctx.active, authorize?: true)

    assert {:ok, public_like} = like(ctx.public, ctx.active)
    assert :ok = Ash.destroy(public_like, actor: ctx.active, authorize?: true)
  end

  defp create!(resource, params \\ %{}),
    do: resource |> Ash.Changeset.for_create(:create, params) |> Ash.create!(authorize?: false)

  defp like(comment, actor) do
    CommentLike
    |> Ash.Changeset.for_create(:create, %{comment_id: comment.id}, actor: actor)
    |> Ash.create(actor: actor, authorize?: true)
  end

  defp visible_ids(actor) do
    CommentLike
    |> Ash.read!(actor: actor, authorize?: true)
    |> Enum.map(& &1.comment_id)
    |> Enum.sort()
  end
end
