# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

import ExUnit.Assertions
import Ash.Signals.Test, only: [assert_emits_signal: 4]

[tastebuds_dir, socket_dir] = System.argv()

tastebuds_build =
  System.get_env("TASTEBUDS_BUILD_PATH", Path.join(tastebuds_dir, "_build/test"))

for app <- ~w(ash_postgres ash_sql ecto_sql postgrex db_connection) do
  path = Path.join([tastebuds_build, "lib", app, "ebin"])

  if !Code.append_path(path) do
    raise "Missing Tastebuds dependency build at #{path}"
  end
end

defmodule SparkExamples.ParityRepo do
  use AshPostgres.Repo, otp_app: :ash, warn_on_missing_ash_functions?: false

  def min_pg_version, do: %Version{major: 16, minor: 0, patch: 0}
end

alias SparkExamples.ParityRepo
alias SparkExamples.Accounts.User
alias SparkExamples.Groups.{Bite, Group, Membership}
alias SparkExamples.Reviews.{Comment, CommentLike, NativeCommentLike, Signals}

Application.put_env(:ash, ParityRepo,
  socket_dir: socket_dir,
  port: 5432,
  database: "postgres",
  username: "spark_parity",
  pool_size: 1,
  log: false
)

assert {:ok, _} = Application.ensure_all_started(:ecto_sql)
assert {:ok, _} = Application.ensure_all_started(:postgrex)
assert {:ok, _} = ParityRepo.start_link()

for statement <- [
      "create table parity_user (id uuid primary key)",
      "create table parity_group (id uuid primary key)",
      "create table parity_membership (id uuid primary key, status text, label text, user_id uuid, group_id uuid)",
      "create table parity_bite (id uuid primary key, group_id uuid)",
      "create table parity_comment (id uuid primary key, bite_id uuid)",
      """
      create table comment_likes (
        user_id uuid references parity_user (id) on delete cascade,
        comment_id uuid references parity_comment (id) on delete cascade,
        inserted_at timestamp(6),
        updated_at timestamp(6),
        primary key(user_id, comment_id)
      )
      """,
      "create table native_comment_likes (like comment_likes including all)",
      "alter table native_comment_likes add foreign key (user_id) references parity_user (id) on delete cascade",
      "alter table native_comment_likes add foreign key (comment_id) references parity_comment (id) on delete cascade"
    ] do
  Ecto.Adapters.SQL.query!(ParityRepo, statement, [])
end

support =
  Path.join(__DIR__, "../fixtures/comment_like_support.spark")
  |> File.read!()
  |> String.replace("mnesia do table :spark_comment_like_users end", "storage mnesia")
  |> then(fn source ->
    Regex.replace(~r/(resource (\S+) do\n    domain \S+\n)    storage mnesia/, source, fn _,
                                                                                          head,
                                                                                          module ->
      table = "parity_" <> (module |> String.split(".") |> List.last() |> Macro.underscore())

      head <>
        "    postgres do\n        table \"#{table}\"\n        repo SparkExamples.ParityRepo\n    end"
    end)
  end)

native_path = Path.join(tastebuds_dir, "lib/tastebuds/reviews/comment/like.ex")

native =
  native_path
  |> File.read!()
  |> String.replace("Tastebuds.Reviews.Comment.Like", "SparkExamples.Reviews.NativeCommentLike")
  |> String.replace("Tastebuds.Repo", "SparkExamples.ParityRepo")
  |> String.replace("Tastebuds.", "SparkExamples.")
  |> String.replace(~s|table "comment_likes"|, ~s|table "native_comment_likes"|)

spark_path = Path.join(__DIR__, "tastebuds_comment_like.spark")
spark = File.read!(spark_path)

generated =
  Ash.SparkFile.compile!([
    {spark_path, spark},
    {"comment_like_support.spark", support}
  ])

Code.compile_string(generated <> "\n" <> native, "tastebuds_comment_like_parity.ex")

[before_reference, _] = String.split(spark, "reference :user", parts: 2)

labels = fn suffix ->
  (before_reference <> suffix)
  |> Ash.SparkFile.Completion.items([], %{}, fn -> [spark, support] end, spark)
  |> Enum.map(& &1.label)
end

assert labels.("reference ") == [":comment", ":user"]
assert ":delete" in labels.("reference :user, on_delete: ")

create = fn resource, values ->
  Ash.create!(resource, values, action: :create, authorize?: false)
end

group = create.(Group, %{})
bite = create.(Bite, %{group_id: group.id})
private = create.(Comment, %{bite_id: bite.id})
private_id = private.id
public = create.(Comment, %{})
member = create.(User, %{})
other = create.(User, %{})
outsider = create.(User, %{})
membership = create.(Membership, %{user_id: member.id, group_id: group.id, status: :active})
create.(Membership, %{user_id: other.id, group_id: group.id, status: :active})

likes =
  for {resource, table} <- [
        {CommentLike, "comment_likes"},
        {NativeCommentLike, "native_comment_likes"}
      ] do
    assert Ash.DataLayer.data_layer(resource) == AshPostgres.DataLayer
    assert AshPostgres.DataLayer.Info.table(resource) == table
    assert Ash.Resource.Info.primary_key(resource) == [:user_id, :comment_id]
    assert %{on_delete: :delete} = AshPostgres.DataLayer.Info.reference(resource, :user)
    assert %{on_delete: :delete} = AshPostgres.DataLayer.Info.reference(resource, :comment)

    assert %{accept: [:comment_id], emits: [%{signal_module: Signals, signal: :comment_liked}]} =
             Ash.Resource.Info.action(resource, :create)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.create(resource, %{comment_id: private_id}, actor: outsider, authorize?: true)

    assert {:ok, liked} =
             assert_emits_signal(
               Signals,
               :comment_liked,
               %{comment_id: ^private_id, inserted_at: emitted_at},
               fn ->
                 Ash.create(resource, %{comment_id: private_id}, actor: member, authorize?: true)
               end
             )

    assert liked.user_id == member.id
    assert liked.inserted_at == emitted_at

    loaded = Ash.load!(liked, [:user, :comment], authorize?: false)
    assert loaded.user.id == member.id
    assert loaded.comment.id == private_id

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(resource, %{comment_id: private_id}, actor: member, authorize?: true)

    assert {:ok, public_like} =
             Ash.create(resource, %{comment_id: public.id}, actor: outsider, authorize?: true)

    visible_ids = fn actor ->
      resource
      |> Ash.read!(actor: actor, authorize?: true)
      |> Enum.map(& &1.comment_id)
      |> Enum.sort()
    end

    assert visible_ids.(member) == Enum.sort([public.id, private_id])
    assert visible_ids.(outsider) == [public.id]
    assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(liked, actor: other, authorize?: true)

    {liked, public_like}
  end

Ash.destroy!(membership, authorize?: false)

for {liked, public_like} <- likes do
  assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(liked, actor: member, authorize?: true)
  assert :ok = Ash.destroy(public_like, actor: outsider, authorize?: true)
end

create.(Membership, %{user_id: member.id, group_id: group.id, status: :active})
for {liked, _} <- likes, do: assert(:ok = Ash.destroy(liked, actor: member, authorize?: true))

for resource <- [CommentLike, NativeCommentLike] do
  assert {:ok, _} =
           Ash.create(resource, %{comment_id: public.id}, actor: outsider, authorize?: true)
end

Ecto.Adapters.SQL.query!(ParityRepo, "delete from parity_comment where id::text = $1", [public.id])

for resource <- [CommentLike, NativeCommentLike] do
  assert [] = Ash.read!(resource, authorize?: false)
end

IO.puts(
  "Spark and native Tastebuds Comment Like agree on PostgreSQL metadata, authorization, relationship loads, destroys, cascades, and emitted signal values."
)
