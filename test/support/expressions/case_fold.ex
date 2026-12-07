# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Test.Expressions.CaseFold do
  @moduledoc false

  use Ash.CustomExpression,
    name: :case_fold,
    arguments: [[:string, {:keyword, fields: [enabled?: [type: :boolean]]}]]

  def expression(layer, [value, options])
      when layer in [Ash.DataLayer.Ets, Ash.DataLayer.Simple] do
    result = if options[:enabled?], do: expr(string_downcase(^value)), else: value
    {:ok, result}
  end

  def expression(_layer, _arguments), do: :unknown
end
