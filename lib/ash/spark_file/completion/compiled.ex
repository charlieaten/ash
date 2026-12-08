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

    %{
      domain: Enum.map(domains, &inspect/1),
      resource: Enum.map(resources, &inspect/1),
      reactor: fn -> reactor_names(apps) end,
      fragment: fn scope -> fragment_names(apps, Declarations.host(scope)) end
    }
  end

  defp reactor_names(apps) do
    for app <- apps,
        _ <- [Application.load(app)],
        module <- Application.spec(app, :modules) || [],
        path when is_list(path) <- [:code.which(module)],
        {:ok, {^module, [exports: exports]}} <- [:beam_lib.chunks(path, [:exports])],
        {:reactor, 0} in exports and {:spark_is, 0} in exports,
        Ash.Resource.Actions.RunReactor.reactor?(module),
        do: inspect(module)
  end

  defp fragment_names(apps, host) when is_atom(host) and not is_nil(host) do
    for app <- apps,
        _ <- [Application.load(app)],
        module <- Application.spec(app, :modules) || [],
        path when is_list(path) <- [:code.which(module)],
        {:ok, {^module, [attributes: attributes]}} <- [:beam_lib.chunks(path, [:attributes])],
        attributes[:spark_fragment_of] == [host],
        do: inspect(module)
  end

  defp fragment_names(_apps, _host), do: []

  def expression_catalog(compiled_modules) do
    for {module, _} <- compiled_modules,
        Ash.Resource.Info.resource?(module),
        entry = resource_expression_functions(module),
        entry["data_layer"] != nil,
        into: %{},
        do: {inspect(module), entry}
  end

  def expression_functions(name, layer, catalog) do
    case Map.get(catalog, name) do
      %{"data_layer" => ^layer, "functions" => functions} ->
        functions

      _ ->
        with {:ok, resource} <- resource(name),
             %{"data_layer" => ^layer, "functions" => functions} <-
               resource_expression_functions(resource) do
          functions
        else
          _ -> []
        end
    end
  end

  def expression_functions(name) do
    case resource(name) do
      {:ok, resource} -> resource_expression_functions(resource)["functions"]
      :error -> []
    end
  end

  defp resource_expression_functions(resource) do
    layer = Ash.DataLayer.data_layer(resource)

    functions =
      for module <- Ash.DataLayer.functions(resource),
          name = Atom.to_string(module.name()),
          do: %{
            "name" => name,
            "module" => inspect(module),
            "zero_arity" => module.args() == [[]],
            "predicate" => module.predicate?(),
            "private" => module.private?()
          }

    %{"data_layer" => inspect(layer), "functions" => functions}
  rescue
    # An optional catalog should not interrupt diagnostics or other suggestions.
    _ -> %{"functions" => []}
  end

  def fragment(name, host \\ Ash.Resource) do
    with module when is_atom(module) and not is_nil(module) <- Aliases.compiled_module(name),
         true <- Declarations.loaded_fragment?(module, host),
         true <- function_exported?(module, :spark_dsl_config, 0) do
      attachments = Declarations.loaded_fragment_attachments(module, host)
      {:ok, module.spark_dsl_config(), Enum.map(attachments, &inspect/1)}
    else
      _ -> :error
    end
  end

  def reactor_inputs(name) do
    with module when not is_nil(module) <- Aliases.compiled_module(name),
         true <- Ash.Resource.Actions.RunReactor.reactor?(module),
         {:ok, reactor} <- Reactor.Info.to_struct(module) do
      Enum.map(reactor.inputs, &Atom.to_string(&1.name))
    else
      _ -> []
    end
  end

  def temporal_period(name) do
    case resource(name) do
      {:ok, resource} -> {:ok, Ash.Resource.Info.temporal_attribute(resource)}
      :error -> :error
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

    config
    |> Ash.Resource.Info.relationships()
    |> Enum.reduce(fields, fn
      %Ash.Resource.Relationships.BelongsTo{
        define_attribute?: true,
        source_attribute: source,
        attribute_type: type,
        attribute_writable?: writable?,
        attribute_public?: public?,
        primary_key?: primary_key?,
        public?: relationship_public?
      },
      fields
      when is_atom(source) and not is_nil(source) ->
        public? = if is_nil(public?), do: relationship_public?, else: public?

        type =
          type || Ash.Resource.Relationships.BelongsTo.opt_schema()[:attribute_type][:default]

        info =
          Map.merge(attribute(writable?, true, public?, true), %{
            type: type,
            primary_key?: primary_key?,
            belongs_to_key?: true
          })

        Map.put_new(fields, Atom.to_string(source), info)

      _, fields ->
        fields
    end)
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
         )
         |> Map.put(:type, attribute.type)
         |> Map.put(:primary_key?, attribute.primary_key?)
         |> Map.put(:constraints, attribute.constraints)
         |> Map.put(:description, attribute.description)}
      end

    if mode in [:expression, :filter, :sort] do
      fields =
        [
          {"relationships", Ash.Resource.Info.relationships(config)},
          {"aggregates", Ash.Resource.Info.aggregates(config)},
          {"calculations", Ash.Resource.Info.calculations(config)}
        ]

      for {section, items} <- fields, field <- items, into: attributes do
        info = %{
          section: section,
          type: Map.get(field, :type),
          constraints: Map.get(field, :constraints),
          sortable?: field.sortable?,
          destination: destination(field),
          read_action:
            if(section == "relationships" and field.read_action,
              do: Atom.to_string(field.read_action)
            ),
          through_path:
            case Map.get(field, :through) do
              [_ | _] = path -> Enum.map(path, &Atom.to_string/1)
              _ -> nil
            end,
          relationship_kind:
            if(section == "relationships" and not is_list(Map.get(field, :through)),
              do: Atom.to_string(field.type)
            ),
          join_resource:
            if(section == "relationships" and field.type == :many_to_many,
              do: if(field.through, do: inspect(field.through))
            ),
          cardinality: Map.get(field, :cardinality),
          belongs_to?: match?(%Ash.Resource.Relationships.BelongsTo{}, field),
          arguments:
            if(section == "calculations",
              do: Enum.map(field.arguments, &Atom.to_string(&1.name)),
              else: []
            ),
          public?: field.public?,
          filterable?: Map.get(field, :filterable?, true)
        }

        info =
          case field do
            %Ash.Resource.Aggregate{relationship_path: path} ->
              Map.put(info, :related_aggregate?, path != [])

            _ ->
              info
          end

        {Atom.to_string(field.name), aggregate_type_source(info, field)}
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

  defp aggregate_type_source(info, %Ash.Resource.Aggregate{kind: {:custom, type}}),
    do: %{info | type: type}

  defp aggregate_type_source(info, %Ash.Resource.Aggregate{kind: kind} = aggregate)
       when kind in [:count, :exists, :first, :sum, :max, :min, :avg, :list] do
    target =
      if aggregate.related?,
        do: {:path, Enum.map(aggregate.relationship_path, &Atom.to_string/1)},
        else: {:module, inspect(aggregate.resource)}

    input = aggregate.field && Atom.to_string(aggregate.field)
    Map.put(info, :aggregate_type_source, {kind, target, input})
  end

  defp aggregate_type_source(info, _), do: info

  def identities(name) do
    case resource(name) do
      {:ok, resource} -> Ash.Resource.Info.identities(resource)
      :error -> []
    end
  end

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
        do: [%{name: "read", inputs: %{}, requires_inputs?: false}],
        else: []

    default_reads ++ configured_read_actions(config)
  end

  defp configured_read_actions(config) do
    for %Ash.Resource.Actions.Read{name: name, arguments: arguments} <-
          Ash.Resource.Info.actions(config) do
      %{
        name: Atom.to_string(name),
        inputs:
          Map.new(
            for argument <- arguments, argument.public? do
              {Atom.to_string(argument.name), Map.take(argument, [:type, :constraints])}
            end
          ),
        requires_inputs?: Enum.any?(arguments, &(!&1.allow_nil? and is_nil(&1.default)))
      }
    end
  end

  def action_section(name) when is_binary(name) do
    case resource(name) do
      {:ok, resource} -> action_section(resource)
      :error -> nil
    end
  end

  def action_section(config) do
    default_accept = Spark.Dsl.Extension.get_opt(config, [:actions], :default_accept)
    defaults = Spark.Dsl.Extension.get_opt(config, [:actions], :defaults)

    actions =
      for action <- Ash.Resource.Info.actions(config) do
        accept =
          case action do
            %{type: :destroy, soft?: false} -> []
            _ -> Map.get(action, :accept)
          end

        %{
          name: Atom.to_string(action.name),
          type: Atom.to_string(action.type),
          primary?: action.primary?,
          arguments: Enum.map(action.arguments, &Atom.to_string(&1.name)),
          argument_fields: Map.new(action.arguments, &{Atom.to_string(&1.name), &1}),
          array_arguments:
            for(%{name: name, type: {:array, _}} <- action.arguments, do: Atom.to_string(name)),
          upsert?: Map.get(action, :upsert?, false),
          skip_global_validations?: Map.get(action, :skip_global_validations?, false),
          accept: listener_field_names(accept),
          reject: listener_field_names(Map.get(action, :reject, []))
        }
      end

    %{
      actions: actions,
      defaults: listener_defaults(defaults),
      default_accept: listener_field_names(default_accept)
    }
  end

  defp listener_defaults(nil), do: nil

  defp listener_defaults(entries) do
    Enum.map(List.wrap(entries), fn
      {type, accept} -> {Atom.to_string(type), listener_field_names(accept)}
      type -> {Atom.to_string(type), nil}
    end)
  end

  defp listener_field_names(nil), do: nil
  defp listener_field_names(value), do: Enum.map(List.wrap(value), &Atom.to_string/1)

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
