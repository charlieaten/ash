# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Compiled do
  @moduledoc false

  alias Ash.SparkFile.{Aliases, Declarations}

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

  def fragment(name) do
    with module when is_atom(module) and not is_nil(module) <- Aliases.compiled_module(name),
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
          attribute_writable?: writable?,
          attribute_public?: public?,
          public?: relationship_public?
        },
        fields
        when is_atom(source) and not is_nil(source) ->
          public? = if is_nil(public?), do: relationship_public?, else: public?
          Map.put_new(fields, Atom.to_string(source), attribute(writable?, true, public?, true))

        _, fields ->
          fields
      end)
    end
  end

  defp configured_fields(config, mode) do
    attributes =
      for attribute <- Ash.Resource.Info.attributes(config), into: %{} do
        {Atom.to_string(attribute.name),
         attribute(
           attribute.writable?,
           attribute.sortable?,
           attribute.public?,
           attribute.filterable?
         )}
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
         %{
           section: section,
           sortable?: field.sortable?,
           destination: destination(field),
           arguments:
             if(section == "calculations",
               do: Enum.map(field.arguments, &Atom.to_string(&1.name)),
               else: []
             ),
           public?: field.public?,
           filterable?: Map.get(field, :filterable?, true)
         }}
      end
    else
      attributes
    end
  end

  defp attribute(writable?, sortable?, public?, filterable?),
    do: %{
      section: "attributes",
      writable?: writable?,
      sortable?: sortable?,
      public?: public?,
      filterable?: filterable?
    }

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
    with module when is_atom(module) and not is_nil(module) <- Aliases.compiled_module(name),
         true <- Ash.Resource.Info.resource?(module) do
      {:ok, module}
    else
      _ -> :error
    end
  end
end
