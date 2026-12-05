# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Behaviors do
  @moduledoc false

  alias Ash.SparkFile.Identifier

  @kinds %{
    policy_check: {Ash.Policy.Check, Ash.Policy.Check.Builtins},
    validation: {Ash.Resource.Validation, Ash.Resource.Validation.Builtins},
    change: {Ash.Resource.Change, Ash.Resource.Change.Builtins},
    preparation: {Ash.Resource.Preparation, Ash.Resource.Preparation.Builtins},
    calculation: {Ash.Resource.Calculation, Ash.Resource.Calculation.Builtins},
    custom_aggregate: {Ash.Resource.Aggregate.CustomAggregate, nil},
    action_implementation:
      {Ash.Resource.Actions.Implementation, Ash.Resource.Actions.Implementation.Builtins},
    manual_read: {Ash.Resource.ManualRead, nil},
    manual_create: {Ash.Resource.ManualCreate, nil},
    manual_update: {Ash.Resource.ManualUpdate, nil},
    manual_destroy: {Ash.Resource.ManualDestroy, nil},
    manual_relationship: {Ash.Resource.ManualRelationship, nil}
  }

  @schema_kinds Map.new(@kinds, fn {kind, {module, _builtins}} -> {module, kind} end)

  @manual_kinds %{
    "read" => :manual_read,
    "create" => :manual_create,
    "update" => :manual_update,
    "destroy" => :manual_destroy,
    "has_one" => :manual_relationship,
    "has_many" => :manual_relationship
  }

  def position(declaration, position, parent \\ nil)

  def position(declaration, {:argument, 0}, _parent)
      when declaration in ~w(authorize_if authorize_unless forbid_if forbid_unless policy bypass policy_group),
      do: :policy_check

  def position(declaration, {:argument, 1}, _parent)
      when declaration in ~w(field_policy field_policy_bypass),
      do: :policy_check

  def position("validate", {:argument, 0}, _parent), do: :validation
  def position("change", {:argument, 0}, _parent), do: :change
  def position("prepare", {:argument, 0}, _parent), do: :preparation

  def position("calculate", {:argument, 2}, _parent), do: :calculation
  def position("calculate", {:option, "calculation"}, _parent), do: :calculation

  def position("calculation", {:argument, 0}, parent)
      when parent in ["calculate", :unknown_parent],
      do: :calculation

  def position("run", {:argument, 0}, parent) when parent in ["action", :unknown_parent],
    do: :action_implementation

  def position(declaration, {:option, "where"}, _parent)
      when declaration in ~w(change validate prepare emit pipe_through),
      do: :validation

  def position("custom", {:option, "implementation"}, _parent), do: :custom_aggregate

  def position("implementation", {:argument, 0}, parent)
      when parent in ["custom", :unknown_parent],
      do: :custom_aggregate

  def position(declaration, {:option, "manual"}, _parent),
    do: Map.get(@manual_kinds, declaration)

  def position("manual", {:argument, 0}, parent), do: position(parent, {:option, "manual"})
  def position("where", {:argument, 0}, :unknown_parent), do: :validation
  def position("where", {:argument, 0}, parent), do: position(parent, {:option, "where"})
  def position(_declaration, _position, _parent), do: nil

  def entity_schema_positions(entities) do
    positions =
      for entity <- entities,
          {argument, index} <- Enum.with_index(Spark.Dsl.Entity.arg_names(entity)),
          do: {{:argument, index}, entity.schema[argument][:type]}

    positions
    |> Kernel.++(
      for entity <- entities, {key, definition} <- entity.schema do
        {{:option, Atom.to_string(key)}, definition[:type]}
      end
    )
    |> schema_positions()
  end

  def setter_schema_positions(schemas, name) do
    positions =
      for schema <- schemas,
          {key, definition} <- schema,
          Atom.to_string(key) == name,
          do: {{:argument, 0}, definition[:type]}

    schema_positions(positions)
  end

  defp schema_positions(positions) do
    positions
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.flat_map(fn {position, types} ->
      case types |> Enum.map(&schema_kind/1) |> Enum.uniq() do
        [kind] when not is_nil(kind) -> [{position, kind}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  defp schema_kind({wrapper, type}) when wrapper in [:wrap_list, :list],
    do: schema_kind(type)

  defp schema_kind({:or, types}) do
    case types |> Enum.map(&schema_kind/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [kind] -> kind
      _ -> nil
    end
  end

  defp schema_kind({:custom, Ash.Policy.Authorizer, :validate_condition, []}), do: :policy_check

  defp schema_kind({:spark_behaviour, module}),
    do: @schema_kinds[module]

  defp schema_kind({tag, module, _})
       when tag in [:spark_behaviour, :spark_function_behaviour],
       do: @schema_kinds[module]

  defp schema_kind({:spark_function_behaviour, module, _, _}), do: @schema_kinds[module]
  defp schema_kind(_type), do: nil

  def validation_combiner?(:validation, name) do
    function =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Validation.Builtins.", "")

    function in ~w(any all negate)
  end

  def validation_combiner?(_kind, _name), do: false

  def label(:action_implementation), do: "generic action implementation"
  def label(kind), do: kind |> Atom.to_string() |> String.replace("_", " ")

  def new(registrations) when is_list(registrations) do
    Enum.reduce_while(registrations, {:ok, %{}}, fn
      {kind, entries}, {:ok, registry} when is_map_key(@kinds, kind) and is_list(entries) ->
        case register(entries, kind, Map.get(registry, kind, %{})) do
          {:ok, entries} -> {:cont, {:ok, Map.put(registry, kind, entries)}}
          error -> {:halt, error}
        end

      entry, _ ->
        {:halt, {:error, "invalid Spark behavior group #{inspect(entry)}"}}
    end)
  end

  def new(_registrations), do: {:error, "Spark behavior registrations must be a keyword list"}

  defp register(entries, kind, existing) do
    Enum.reduce_while(entries, {:ok, existing}, fn
      {key, options}, {:ok, registry} when is_atom(key) and is_list(options) ->
        name = Atom.to_string(key)

        case registration(kind, name, options, registry) do
          {:ok, registration} -> {:cont, {:ok, Map.put(registry, name, registration)}}
          error -> {:halt, error}
        end

      entry, _ ->
        {:halt, {:error, "invalid Spark #{label(kind)} registration #{inspect(entry)}"}}
    end)
  end

  defp registration(kind, name, options, registry) do
    {behavior, _builtins} = Map.fetch!(@kinds, kind)
    implementation = options[:implementation]
    arguments = Keyword.get(options, :arguments, [])

    cond do
      !Identifier.name?(name) or name == "implementation" ->
        {:error, "invalid Spark #{label(kind)} name '#{name}'"}

      builtin?(kind, name) ->
        {:error, "Spark #{label(kind)} '#{name}' conflicts with an Ash built-in"}

      Map.has_key?(registry, name) ->
        {:error, "duplicate Spark #{label(kind)} '#{name}'"}

      is_nil(implementation) or !is_atom(implementation) or
          (Code.ensure_loaded?(implementation) and
             !Spark.implements_behaviour?(implementation, behavior)) ->
        {:error,
         "Spark #{label(kind)} '#{name}' requires a module implementing #{inspect(behavior)}"}

      true ->
        # A project can generate Spark resources before compiling its own implementation modules.
        schema = Spark.Options.new!(arguments)
        {:ok, %{implementation: implementation, arguments: arguments, schema: schema}}
    end
  rescue
    error in [ArgumentError, Spark.Options.ValidationError] ->
      {:error,
       "invalid arguments for Spark #{label(kind)} '#{name}': #{Exception.message(error)}"}
  end

  def builtin?(kind, "expr") when kind in [:policy_check, :calculation], do: true

  def builtin?(kind, name) do
    {_, module} = Map.fetch!(@kinds, kind)
    function = String.replace_prefix(name, inspect(module) <> ".", "")
    function in builtin_names(module)
  end

  def qualified_builtin_namespace?(kind, name) do
    {_, module} = Map.fetch!(@kinds, kind)
    not is_nil(module) && String.starts_with?(name, inspect(module) <> ".")
  end

  def resolve(registry, kind, name), do: get_in(registry, [kind, name])

  def names(registry, kind) do
    {_, module} = Map.fetch!(@kinds, kind)
    extra = if kind in [:policy_check, :calculation], do: ["expr"], else: []
    Enum.sort(Enum.uniq(builtin_names(module) ++ extra ++ Map.keys(Map.get(registry, kind, %{}))))
  end

  defp builtin_names(nil), do: []

  defp builtin_names(module) do
    for {name, _arity} <- module.__info__(:functions) ++ module.__info__(:macros),
        do: Atom.to_string(name)
  end

  def bind(registration, positional, named) do
    keys = Keyword.keys(registration.arguments)
    positional_options = Enum.zip(keys, positional)
    options = positional_options ++ named

    cond do
      length(positional) > length(keys) ->
        {:error,
         "expected at most #{length(keys)} positional arguments, got #{length(positional)}"}

      length(options) != length(Enum.uniq(Keyword.keys(options))) ->
        {:error, "an argument was supplied more than once"}

      true ->
        case Spark.Options.validate(options, registration.schema) do
          {:ok, options} -> {:ok, {registration.implementation, options}}
          {:error, error} -> {:error, Exception.message(error)}
        end
    end
  end
end
