# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Compiled do
  @moduledoc false

  @module_alias ~r/\A[A-Z][A-Za-z_0-9]*(?:\.[A-Z][A-Za-z_0-9]*)*\z/

  def project_names(apps) do
    domains =
      apps
      |> Enum.flat_map(&Ash.Info.domains/1)
      |> Enum.uniq()
      |> Enum.filter(&Spark.Dsl.is?(&1, Ash.Domain))

    resources =
      domains
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)
      |> Enum.uniq()
      |> Enum.filter(&Ash.Resource.Info.resource?/1)

    %{domain: Enum.map(domains, &inspect/1), resource: Enum.map(resources, &inspect/1)}
  end

  def fields(name, mode) do
    case resource(name) do
      {:ok, resource} ->
        attributes =
          for attribute <- Ash.Resource.Info.attributes(resource), into: %{} do
            {Atom.to_string(attribute.name),
             %{
               section: "attributes",
               writable?: attribute.writable?,
               sortable?: attribute.sortable?
             }}
          end

        if mode in [:expression, :filter, :sort] do
          fields =
            [
              {"relationships", Ash.Resource.Info.relationships(resource)},
              {"aggregates", Ash.Resource.Info.aggregates(resource)},
              {"calculations", Ash.Resource.Info.calculations(resource)}
            ]

          for {section, items} <- fields, field <- items, into: attributes do
            {Atom.to_string(field.name),
             %{section: section, sortable?: field.sortable?, destination: destination(field)}}
          end
        else
          attributes
        end

      :error ->
        %{}
    end
  end

  def read_actions(name) do
    case resource(name) do
      {:ok, resource} ->
        for %Ash.Resource.Actions.Read{name: name, arguments: arguments} <-
              Ash.Resource.Info.actions(resource),
            not Enum.any?(arguments, &(!&1.allow_nil? and is_nil(&1.default))),
            do: Atom.to_string(name)

      :error ->
        []
    end
  end

  defp destination(%{destination: module}) when is_atom(module) and not is_nil(module),
    do: inspect(module)

  defp destination(_), do: nil

  defp resource(name) when is_binary(name) do
    with true <- Regex.match?(@module_alias, name),
         module when not is_nil(module) <- module_atom(name),
         true <- Ash.Resource.Info.resource?(module) do
      {:ok, module}
    else
      _ -> :error
    end
  end

  defp resource(_), do: :error

  defp module_atom("Elixir." <> _ = name), do: existing_or_compiled_atom(name)
  defp module_atom(name), do: existing_or_compiled_atom("Elixir." <> name)

  defp existing_or_compiled_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError ->
      # The code path may contain a BEAM that has not been loaded in this VM.
      # A completion request alone should not intern arbitrary module names.
      case :code.where_is_file(String.to_charlist(name <> ".beam")) do
        :non_existing -> nil
        _path -> String.to_atom(name)
      end
  end
end
