# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.TemporalTest do
  use ExUnit.Case, async: false

  test "a declared temporal section supports historical writes and reads" do
    fixture = Path.join([__DIR__, "fixtures", "temporal.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_temporal.ex")

    resource = SparkExamples.Temporal.Comment

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    first = ~U[2020-01-01 00:00:00.000000Z]
    second = ~U[2021-01-01 00:00:00.000000Z]

    assert Ash.Resource.Info.temporal_attribute(resource) == :effective_at
    assert Ash.Resource.Info.temporal_recorded_at(resource) == :recorded_at

    original = Ash.create!(resource, %{body: "Original"}, as_of: first)
    assert original.effective_at.lower == first
    assert original.inserted_at == first
    assert DateTime.after?(original.recorded_at, second)

    edited = Ash.update!(original, %{body: "Edited"}, as_of: second)
    assert edited.effective_at.lower == second

    assert %{body: "Original", read_at: ^first} =
             Ash.get!(resource, original.id, as_of: first, load: [:read_at])

    assert %{body: "Edited", read_at: ^second} =
             Ash.get!(resource, original.id, as_of: second, load: [:read_at])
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
