# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.TemporalTest do
  use ExUnit.Case, async: false

  defmodule LoadedBodies do
    use Ash.Resource.Calculation

    @impl true
    def load(_query, opts, _context) do
      historical_query =
        SparkExamples.Temporal.Comment
        |> Ash.Query.as_of(Keyword.fetch!(opts, :as_of))
        |> Ash.Query.ensure_selected([:body])

      [comments: historical_query]
    end

    @impl true
    def calculate(records, _opts, _context) do
      {:ok, Enum.map(records, fn record -> Enum.map(record.comments, & &1.body) end)}
    end
  end

  test "a declared temporal section supports historical writes and reads" do
    fixture = Path.join([__DIR__, "fixtures", "temporal.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: %{"historical_bodies" => LoadedBodies})
      |> Code.compile_string("generated_temporal.ex")

    resource = SparkExamples.Temporal.Comment
    posts = SparkExamples.Temporal.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)
      Ash.DataLayer.Ets.stop(posts)

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    first = ~U[2020-01-01 00:00:00.000000Z]
    second = ~U[2021-01-01 00:00:00.000000Z]

    assert Ash.Resource.Info.temporal_attribute(resource) == :effective_at
    assert Ash.Resource.Info.temporal_recorded_at(resource) == :recorded_at

    post = Ash.create!(posts, %{})
    original = Ash.create!(resource, %{body: "Original", post_id: post.id}, as_of: first)
    assert original.effective_at.lower == first
    assert original.inserted_at == first
    assert DateTime.after?(original.recorded_at, second)

    edited = Ash.update!(original, %{body: "Edited"}, as_of: second)
    assert edited.effective_at.lower == second

    assert %{body: "Original", read_at: ^first} =
             Ash.get!(resource, original.id, as_of: first, load: [:read_at])

    assert %{body: "Edited", read_at: ^second} =
             Ash.get!(resource, original.id, as_of: second, load: [:read_at])

    assert %{original_bodies: ["Original"]} = Ash.get!(posts, post.id, load: [:original_bodies])
  end

  test "Ash validates a native duration in a temporal range constraint" do
    source = """
    spark 1
    resource SparkExamples.Temporal.InvalidResolution do
      domain nil
      use_options data_layer: Ash.Test.Temporal.StubDataLayer

      temporal do
        attribute :valid_at
      end

      attributes do
        integer_primary_key :id
        attribute :valid_at, Ash.Type.Range,
          allow_nil?: false,
          constraints: [
            inner_type: :datetime,
            lower: [inclusive?: true],
            upper: [inclusive?: false],
            resolution: Duration.new!(minute: 5)
          ]
      end
    end
    """

    assert_raise Spark.Error.DslError, ~r/not to declare a `resolution:`/, fn ->
      [{"temporal_resolution.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_temporal_resolution.ex")
    end
  end
end
