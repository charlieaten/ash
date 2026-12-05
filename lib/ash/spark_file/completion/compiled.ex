# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Compiled do
  @moduledoc false

  alias Ash.SparkFile.Declarations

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

  def type_module({:tuple, [array, type]}) when array in ["array", {:symbol, "array"}] do
    if module = type_module(type), do: {:array, module}
  end

  def type_module({:symbol, name}), do: type_module(name)

  def type_module(name) when is_binary(name) do
    module =
      Enum.find_value(Ash.Type.Registry.short_names(), fn {key, module} ->
        if Atom.to_string(key) == name, do: module
      end) || module_alias(name)

    if module && Ash.Type.ash_type?(module), do: module
  end

  def type_module(name) when is_atom(name) and not is_nil(name) do
    type = Ash.Type.get_type(name)
    if Ash.Type.ash_type?(type), do: type
  end

  def type_module(_value), do: nil

  def fragment(name) do
    with module when is_atom(module) and not is_nil(module) <- module_alias(name),
         true <- Declarations.loaded_fragment?(module, Ash.Resource),
         true <- function_exported?(module, :spark_dsl_config, 0) do
      attachments = Declarations.loaded_fragment_attachments(module, Ash.Resource)
      {:ok, module.spark_dsl_config(), Enum.map(attachments, &inspect/1)}
    else
      _ -> :error
    end
  end

  def fields(name, mode) do
    case resource(name) do
      {:ok, resource} -> configured_fields(resource, mode)
      :error -> %{}
    end
  end

  def fragment_fields(config, mode) do
    fields = configured_fields(config, mode)

    if mode == :expression do
      fields
    else
      config
      |> Ash.Resource.Info.relationships()
      |> Enum.reduce(fields, fn
        %Ash.Resource.Relationships.BelongsTo{
          define_attribute?: true,
          source_attribute: source,
          attribute_writable?: writable?
        },
        fields
        when is_atom(source) and not is_nil(source) ->
          Map.put_new(fields, Atom.to_string(source), attribute(writable?, true))

        _, fields ->
          fields
      end)
    end
  end

  defp configured_fields(config, mode) do
    attributes =
      for attribute <- Ash.Resource.Info.attributes(config), into: %{} do
        {Atom.to_string(attribute.name), attribute(attribute.writable?, attribute.sortable?)}
      end

    if mode in [:expression, :filter, :sort] do
      fields =
        [
          {"relationships", Ash.Resource.Info.relationships(config)},
          {"aggregates", Ash.Resource.Info.aggregates(config)},
          {"calculations", Ash.Resource.Info.calculations(config)}
        ]

      for {section, items} <- fields, field <- items, into: attributes do
        {Atom.to_string(field.name),
         %{section: section, sortable?: field.sortable?, destination: destination(field)}}
      end
    else
      attributes
    end
  end

  defp attribute(writable?, sortable?),
    do: %{section: "attributes", writable?: writable?, sortable?: sortable?}

  def read_actions(name) do
    case resource(name) do
      {:ok, resource} -> configured_read_actions(resource)
      :error -> []
    end
  end

  def fragment_read_actions(config) do
    defaults = Spark.Dsl.Extension.get_opt(config, [:actions], :defaults, [])

    default_reads =
      if :read in List.wrap(defaults),
        do: [%{name: "read", inputs: [], requires_inputs?: false}],
        else: []

    default_reads ++ configured_read_actions(config)
  end

  defp configured_read_actions(config) do
    for %Ash.Resource.Actions.Read{name: name, arguments: arguments} <-
          Ash.Resource.Info.actions(config) do
      %{
        name: Atom.to_string(name),
        inputs: for(argument <- arguments, argument.public?, do: Atom.to_string(argument.name)),
        requires_inputs?: Enum.any?(arguments, &(!&1.allow_nil? and is_nil(&1.default)))
      }
    end
  end

  defp destination(%{destination: module}) when is_atom(module) and not is_nil(module),
    do: inspect(module)

  defp destination(_), do: nil

  defp resource(name) do
    with module when is_atom(module) and not is_nil(module) <- module_alias(name),
         true <- Ash.Resource.Info.resource?(module) do
      {:ok, module}
    else
      _ -> :error
    end
  end

  defp module_alias(name) when is_binary(name) do
    if Regex.match?(@module_alias, name), do: module_atom(name)
  end

  defp module_alias(_), do: nil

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
