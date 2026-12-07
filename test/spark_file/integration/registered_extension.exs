# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule SparkExamples.Integration.IndexCaption do
  use Ash.Resource.Calculation

  @impl true
  def expression(options, _context), do: Keyword.fetch!(options, :value)
end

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

  @hook_tags [
    {:tagged_tuple, :write, {:spark_behaviour, Ash.Resource.Change}},
    {:tagged_tuple, :caption, {:spark_behaviour, Ash.Resource.Calculation}}
  ]

  @index %Spark.Dsl.Section{
    name: :search_index,
    describe: "Configure the search index for this resource.",
    schema: [
      hook: [type: {:or, [{:spark_behaviour, Ash.Resource.Calculation} | @hook_tags]}],
      strict_hook: [type: {:or, @hook_tags}]
    ],
    sections: [@settings]
  }

  use Spark.Dsl.Extension, sections: [@index]

  def spark_file_behaviors do
    [
      change: [write_index_status: status_change()],
      calculation: [
        index_caption: [
          implementation: SparkExamples.Integration.IndexCaption,
          arguments: [value: [type: :any, required: true]]
        ],
        bounded_caption: [
          implementation: SparkExamples.Integration.IndexCaption,
          arguments: [value: [type: {:in, ["Draft post", "Published post"]}, required: true]]
        ]
      ]
    ]
  end

  def status_change do
    [
      implementation: Ash.Resource.Change.SetAttribute,
      arguments: [
        attribute: [type: {:in, [:status]}, required: true],
        value: [type: :string, required: true]
      ]
    ]
  end
end

defmodule SparkExamples.Integration.IndexAudit do
  alias SparkExamples.Integration.SearchIndex

  @audit %Spark.Dsl.Section{name: :index_audit}
  use Spark.Dsl.Extension, sections: [@audit]

  def spark_file_behaviors do
    [
      change: [
        write_index_status: SearchIndex.status_change(),
        write_audit_status: SearchIndex.status_change()
      ]
    ]
  end
end

Application.put_env(:ash, :spark_file_extensions,
  resource: [SparkExamples.Integration.SearchIndex, SparkExamples.Integration.IndexAudit]
)

defmodule SparkExamples.Integration.CompiledFieldPolicies do
  use Spark.Dsl.Fragment, of: Ash.Resource, authorizers: [Ash.Policy.Authorizer]

  field_policies do
    field_policy :secret do
      authorize_if always()
    end
  end
end
