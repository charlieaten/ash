# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Relationships.Through do
  @moduledoc false

  defmodule Window do
    @moduledoc false
    defstruct [:name, :source, :destination, :source_attribute, :destination_attribute, :filter]

    @type t :: %__MODULE__{}
  end

  def bounded_path?(resource, path), do: bounded_path?(resource, path, false)

  defp bounded_path?(_resource, [], _in_through?), do: false

  defp bounded_path?(resource, [name | rest], in_through?) do
    case Ash.Resource.Info.relationship(resource, name) do
      %{destination: destination, through: [_ | _] = through} = relationship ->
        bounded?(relationship) || bounded_path?(resource, through, true) ||
          bounded_path?(destination, rest, in_through?)

      %{destination: destination} = relationship ->
        (in_through? && bounded?(relationship)) || bounded_path?(destination, rest, in_through?)

      nil ->
        false
    end
  end

  def bounded?(relationship) do
    Map.get(relationship, :from_many?, false) || not is_nil(Map.get(relationship, :limit)) ||
      Map.get(relationship, :offset) not in [nil, 0]
  end

  def find_cycle(resource, name, path, lookup) do
    case walk(resource, path, [{resource, name}], MapSet.new(), lookup) do
      {:cycle, chain, step, index} -> {chain, step, index}
      _ -> nil
    end
  end

  def closed_cycle(relationship, ancestors) do
    case Enum.split_while(ancestors, &(&1 != relationship)) do
      {_, []} -> nil
      {between, [^relationship | _]} -> [relationship | Enum.reverse(between, [relationship])]
    end
  end

  def cycle_message(chain) do
    steps =
      Enum.map_join(chain, " -> ", fn {resource, name} -> "#{inspect(resource)}.#{name}" end)

    "Circular through relationship path: #{steps}"
  end

  defp walk(resource, path, ancestors, checked, lookup) do
    path
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, resource, checked}, fn {name, index}, {:ok, resource, checked} ->
      case visit(resource, name, ancestors, checked, lookup) do
        {:ok, destination, checked} -> {:cont, {:ok, destination, checked}}
        {:cycle, chain} -> {:halt, {:cycle, chain, name, index}}
        :unknown -> {:halt, :unknown}
      end
    end)
  end

  defp visit(resource, name, ancestors, checked, lookup) do
    key = {resource, name}

    if chain = closed_cycle(key, ancestors) do
      {:cycle, chain}
    else
      case lookup.(resource, name) do
        %{destination: destination, through: [_ | _] = path} ->
          if MapSet.member?(checked, key) do
            {:ok, destination, checked}
          else
            case walk(resource, path, [key | ancestors], checked, lookup) do
              {:ok, _, checked} -> {:ok, destination, MapSet.put(checked, key)}
              {:cycle, chain, _, _} -> {:cycle, chain}
              :unknown -> :unknown
            end
          end

        %{destination: destination} ->
          {:ok, destination, checked}

        nil ->
          :unknown
      end
    end
  end
end
