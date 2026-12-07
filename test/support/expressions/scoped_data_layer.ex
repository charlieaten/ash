# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Expressions.ScopedDataLayer do
  @moduledoc false

  use Spark.Dsl.Extension
  @behaviour Ash.DataLayer

  defmodule RootScopeFunction do
    use Ash.Query.Function, name: :scope_value
    def args, do: [[:string, {:keyword, fields: [root?: [type: :boolean]]}]]
  end

  defmodule RelatedScopeFunction do
    use Ash.Query.Function, name: :scope_value
    def args, do: [[:string, {:keyword, fields: [width: [type: :integer]]}]]
  end

  defmodule LiteralDottedFunction do
    use Ash.Query.Function, name: :"comments.scope_value"
    def args, do: [[:string, {:keyword, fields: [root?: [type: :boolean]]}]]
  end

  defdelegate resource_to_query(resource, domain), to: Ash.DataLayer.Simple
  def can?(_resource, {:aggregate, _kind}), do: true
  defdelegate can?(resource, feature), to: Ash.DataLayer.Simple

  def functions(SparkDiagnostics.RelatedKeywordScope.Post),
    do: [RootScopeFunction, LiteralDottedFunction]

  def functions(_resource), do: [RelatedScopeFunction]
end
