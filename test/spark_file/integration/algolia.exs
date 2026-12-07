# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>

# SPDX-License-Identifier: MIT

app_lib = System.fetch_env!("SPARK_CHECK_APP_LIB")

for dependency <- ~w(algolia algoliax inflex) do
  true = Code.append_path(Path.join([app_lib, dependency, "ebin"]))
end

providers = Application.get_env(:ash, :spark_file_extensions, [])

Application.put_env(
  :ash,
  :spark_file_extensions,
  Keyword.update(providers, :resource, [Ash.Algolia], &[Ash.Algolia | &1])
)

defmodule SparkExamples.Integration.AlgoliaCheck do
  import ExUnit.Assertions

  def uppercase(value), do: String.upcase(value)
  def location(venue), do: venue.location

  def run do
    native = SparkExamples.Integration.NativeAlgoliaVenue
    spark = SparkExamples.Integration.AlgoliaVenue
    path = Path.expand("algolia.spark", __DIR__)
    sources = [{path, File.read!(path)}]

    assert_raise CompileError, ~r/unknown resource section 'algolia'/, fn ->
      Ash.SparkFile.compile!(sources)
    end

    Code.compile_string("""
    defmodule #{inspect(native)} do
      use Ash.Resource, data_layer: :embedded, extensions: [Ash.Algolia]

      attributes do
        uuid_primary_key :id
        attribute :name, :string
        attribute :location, :string
      end

      algolia do
        index :venues do
          settings do
            hits_per_page 12
            attributes_for_faceting [:location]
          end

          projection do
            field :name, &#{inspect(__MODULE__)}.uppercase/1
            compute :location, &#{inspect(__MODULE__)}.location/1
          end
        end
      end
    end
    """)

    assert [] =
             Ash.SparkFile.Diagnostics.check(sources,
               extensions: Application.fetch_env!(:ash, :spark_file_extensions),
               bindings: Application.fetch_env!(:ash, :spark_file_bindings)
             )

    venue = %{id: "1", name: "Tastebuds", location: "Nairobi"}
    assert [:venues] = Ash.Algolia.index_names(spark)
    assert Ash.Algolia.settings!(spark) == Ash.Algolia.settings!(native)

    assert Ash.Algolia.object(spark, venue) == Ash.Algolia.object(native, venue)
    assert %{name: "TASTEBUDS", location: "Nairobi"} = Ash.Algolia.object(spark, venue)

    IO.puts("Registered Ash.Algolia matched native settings and projection callbacks.")
  end
end

bindings = Application.get_env(:ash, :spark_file_bindings, %{})

Application.put_env(
  :ash,
  :spark_file_bindings,
  Map.merge(Map.new(bindings), %{
    "uppercase_venue_name" => &SparkExamples.Integration.AlgoliaCheck.uppercase/1,
    "venue_location" => &SparkExamples.Integration.AlgoliaCheck.location/1
  })
)
