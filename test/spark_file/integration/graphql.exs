# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

graphql_lib = System.fetch_env!("SPARK_CHECK_GRAPHQL_LIB")

for dependency <- ~w(ash_graphql absinthe absinthe_relay dataloader nimble_parsec) do
  true = Code.append_path(Path.join([graphql_lib, dependency, "ebin"]))
end

providers =
  :ash
  |> Application.get_env(:spark_file_extensions, [])
  |> Keyword.update(:resource, [AshGraphql.Resource], &[AshGraphql.Resource | &1])
  |> Keyword.update(:domain, [AshGraphql.Domain], &[AshGraphql.Domain | &1])

Application.put_env(:ash, :spark_file_extensions, providers)

defmodule SparkExamples.Integration.GraphqlCheck do
  import ExUnit.Assertions

  def run do
    {:ok, _} = Application.ensure_all_started(:absinthe)
    Code.ensure_loaded!(AshGraphql.Resource)
    Code.ensure_loaded!(AshGraphql.Domain)

    path = Path.expand("../fixtures/graphql_posts.spark", __DIR__)
    sources = [{path, File.read!(path)}]

    assert_raise CompileError, ~r/unknown (resource|domain) section 'graphql'/, fn ->
      Ash.SparkFile.compile!(sources)
    end

    extensions = Application.fetch_env!(:ash, :spark_file_extensions)
    assert [] = Ash.SparkFile.Diagnostics.check(sources, extensions: extensions)

    Code.compile_string("""
    defmodule SparkExamples.Integration.GraphqlSchema do
      use Absinthe.Schema
      use AshGraphql, domains: [SparkExamples.GraphQL.Blog]

      query do
      end

      mutation do
      end
    end
    """)

    assert [%{name: :publish_post}] =
             AshGraphql.Resource.Info.mutations(SparkExamples.GraphQL.Post)

    assert %{id: id} =
             Ash.create!(SparkExamples.GraphQL.Post, %{title: "Registered provider"})

    query = """
    query {
      postById(id: "#{id}") { title }
      posts { results { title } }
    }
    """

    assert {:ok,
            %{
              data: %{
                "postById" => %{"title" => "Registered provider"},
                "posts" => %{"results" => [%{"title" => "Registered provider"}]}
              }
            }} = Absinthe.run(query, SparkExamples.Integration.GraphqlSchema)

    IO.puts(
      "Registered AshGraphql queried a Spark resource through resource and domain fragments."
    )
  end
end
