# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule SparkExamples.Integration.SearchIndex do
  @settings %Spark.Dsl.Section{
    name: :settings,
    describe: "Settings supplied by the installed search extension.",
    schema: [
      visibility: [
        type: {:in, [:shared, :private]},
        doc: "Who can search the index."
      ]
    ]
  }

  @index %Spark.Dsl.Section{
    name: :search_index,
    describe: "Configure the search index for this resource.",
    sections: [@settings]
  }

  use Spark.Dsl.Extension, sections: [@index]
end

Application.put_env(:ash, :spark_file_extensions,
  resource: [SparkExamples.Integration.SearchIndex]
)
