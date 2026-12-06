# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Signals.Field do
  @moduledoc "Represents an `argument` of a signal."
  defstruct [
    :name,
    :type,
    :description,
    :default,
    constraints: [],
    allow_nil?: true,
    __spark_metadata__: nil
  ]

  @type t :: %__MODULE__{
          name: atom(),
          type: Ash.Type.t(),
          constraints: Keyword.t(),
          allow_nil?: boolean(),
          default: term(),
          description: String.t() | nil,
          __spark_metadata__: Spark.Dsl.Entity.spark_meta()
        }

  @schema [
    name: [
      type: :atom,
      required: true,
      doc: "The name of the field."
    ],
    type: [
      type: Ash.OptionsHelpers.ash_type(),
      required: true,
      doc: "The type of the field."
    ],
    constraints: [
      type: :keyword_list,
      default: [],
      doc: "Constraints for the type."
    ],
    allow_nil?: [
      type: :boolean,
      default: true,
      doc: "Whether the field may be `nil`."
    ],
    default: [
      type: :any,
      doc: "A default value for the field."
    ],
    description: [
      type: :string,
      doc: "A description of the field."
    ]
  ]

  @doc false
  def schema, do: @schema

  @doc false
  def name_errors(names) do
    for {name, count} <- Enum.frequencies(names),
        message = name_error(name, count),
        into: %{},
        do: {name, message}
  end

  defp name_error("signal_id", _count),
    do: "`signal_id` is reserved: every signal has a `signal_id`, generated when it is emitted."

  defp name_error("__struct__", _count),
    do: "`__struct__` is reserved for the generated payload struct."

  defp name_error(name, count) when count > 1,
    do: "Signal argument #{inspect(name)} is declared more than once."

  defp name_error(_name, _count), do: nil

  @doc false
  def transform(field) do
    {:ok, %{field | type: Ash.Type.get_type(field.type)}}
  end
end
