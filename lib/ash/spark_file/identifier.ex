# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Identifier do
  @moduledoc false

  @start ~S"[\p{L}\p{Nl}_]"
  @field_start ~S"[\p{Ll}\p{Lo}\p{Lm}\p{Nl}_]"
  @continue ~S"[\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]"
  @name ~r/\A#{@start}#{@continue}*[?!]?\z/u
  @field ~r/\A#{@field_start}#{@continue}*[?!]?\z/u
  @path ~r/\A#{@start}#{@continue}*(?:\.#{@start}#{@continue}*)*[?!]?\z/u

  def start_pattern, do: @start
  def continue_pattern, do: @continue

  def name?(name), do: is_binary(name) and Regex.match?(@name, name)
  def field?(name), do: is_binary(name) and Regex.match?(@field, name)
  def path?(path), do: is_binary(path) and Regex.match?(@path, path)
end
