# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Behaviors do
  @moduledoc false

  alias Ash.Resource.Validation
  alias Ash.SparkFile.{Declarations, Identifier}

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

  def entity_schema_types(entities) do
    positions =
      for entity <- entities,
          {argument, index} <- Enum.with_index(Spark.Dsl.Entity.arg_names(entity)),
          do: {{:argument, index}, definition_type(entity.schema[argument])}

    positions
    |> Kernel.++(
      for entity <- entities, {key, definition} <- entity.schema do
        {{:option, Atom.to_string(key)}, definition_type(definition)}
      end
    )
    |> collect_types()
  end

  def setter_schema_types(schemas, name) do
    positions =
      for schema <- schemas,
          {key, definition} <- schema,
          Atom.to_string(key) == name,
          do: {{:argument, 0}, definition_type(definition)}

    collect_types(positions)
  end

  def definition_type(definition) do
    case {definition[:type], definition[:keys]} do
      {type, keys}
      when type in [:keyword_list, :non_empty_keyword_list, :map] and is_list(keys) ->
        {type, keys}

      {type, _keys} ->
        type
    end
  end

  defp collect_types(positions),
    do: Enum.group_by(positions, &elem(&1, 0), &elem(&1, 1))

  def kind_for_types(types) do
    case types |> Enum.map(&schema_kind/1) |> Enum.uniq() do
      [kind] -> kind
      _ -> nil
    end
  end

  def slot_kind(types, registry) do
    kinds =
      types
      |> Enum.flat_map(&slot_kinds/1)
      |> Enum.uniq()
      |> Enum.filter(&active_kind(&1, registry))

    case kinds do
      [] -> nil
      [kind] -> kind
      _ -> {:alternatives, kinds}
    end
  end

  defp slot_kinds({:or, types}), do: Enum.flat_map(types, &slot_kinds/1)
  defp slot_kinds({wrapper, type}) when wrapper in [:list, :wrap_list], do: slot_kinds(type)
  defp slot_kinds(type), do: List.wrap(schema_kind(type))

  def matching_kinds(kinds, registry, name) do
    name = String.replace_prefix(name, "Elixir.", "")

    Enum.flat_map(kinds, fn kind ->
      cond do
        resolve(registry, kind, name) -> [{{:registered, registry_key(kind)}, kind}]
        builtin?(kind, name) -> [{{:builtin, builtins_module(kind)}, kind}]
        true -> []
      end
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  def qualified_helper(registry, kind, name) do
    case resolve(registry, kind, name) do
      %{qualifier: nil} ->
        nil

      %{qualifier: qualifier} ->
        inspect(qualifier) <> "." <> name

      nil ->
        module = builtins_module(kind)
        if name in builtin_names(module), do: inspect(module) <> "." <> name
    end
  end

  def list_binding_types(types), do: Enum.flat_map(types, &list_binding_type/1)

  defp list_binding_type({wrapper, type}) when wrapper in [:list, :wrap_list], do: [type]
  defp list_binding_type({:or, types}), do: list_binding_types(types)

  defp list_binding_type({:custom, Ash.Policy.Authorizer, :validate_condition, []}),
    do: [{:spark_behaviour, Ash.Policy.Check}]

  defp list_binding_type(:any), do: [:any]
  defp list_binding_type(_type), do: []

  def tuple_types(types, arity, role) do
    Enum.flat_map(types, &tuple_type(&1, arity, role))
  end

  defp tuple_type({:or, types}, arity, role), do: tuple_types(types, arity, role)
  defp tuple_type({:wrap_list, type}, arity, role), do: tuple_type(type, arity, role)

  defp tuple_type({:tuple, members} = type, arity, _role) when length(members) == arity,
    do: [type]

  defp tuple_type({:tagged_tuple, _, _} = type, 2, role) do
    if structured_binding_type(type, role) != [], do: [type], else: []
  end

  defp tuple_type(_type, _arity, _role), do: []

  def required_tuple_tags(types) do
    requirements = Enum.flat_map(types, &tuple_tag_requirement/1)

    if :unrestricted in requirements,
      do: [],
      else: requirements |> Enum.map(&elem(&1, 1)) |> Enum.uniq()
  end

  defp tuple_tag_requirement({:or, types}), do: Enum.flat_map(types, &tuple_tag_requirement/1)
  defp tuple_tag_requirement({:wrap_list, type}), do: tuple_tag_requirement(type)
  defp tuple_tag_requirement({:tagged_tuple, tag, _type}), do: [{:tag, tag}]
  defp tuple_tag_requirement(_type), do: [:unrestricted]

  def structured_binding_types(type, path) do
    Enum.reduce(path, [type], fn step, types ->
      Enum.flat_map(types, &structured_binding_type(&1, step))
    end)
  end

  defp structured_binding_type({:or, types}, step),
    do: Enum.flat_map(types, &structured_binding_type(&1, step))

  defp structured_binding_type(type, :list), do: list_binding_type(type)

  defp structured_binding_type({:wrap_list, type}, role),
    do: structured_binding_type(type, role)

  defp structured_binding_type({:tagged_tuple, tag, _type}, {:tuple, 0}),
    do: [{:tuple_tag, tag}]

  defp structured_binding_type({:tagged_tuple, tag, type}, {:tagged_tuple_payload, spelling}) do
    if Atom.to_string(tag) == spelling, do: [type], else: []
  end

  defp structured_binding_type(type, {:tagged_tuple_payload, _tag}),
    do: structured_binding_type(type, {:tuple, 1})

  defp structured_binding_type({:tuple, types}, {:tuple, index}),
    do: Enum.slice(types, index, 1)

  defp structured_binding_type({kind, schema}, {step, key})
       when (kind == :map and step == :map_value) or
              (kind in [:keyword_list, :non_empty_keyword_list] and step == :keyword_value) do
    definitions = if match?(%Spark.Options{}, schema), do: schema.schema, else: schema

    case Enum.find(definitions, fn {name, _} -> Atom.to_string(name) == key end) do
      {_, definition} -> [definition_type(definition)]
      nil -> if definition = definitions[:*], do: [definition_type(definition)], else: []
    end
  end

  defp structured_binding_type(type, {:map_value, _key}),
    do: structured_binding_type(type, :map_value)

  defp structured_binding_type(type, {:keyword_value, _key})
       when type in [:keyword_list, :non_empty_keyword_list, :any],
       do: [:any]

  defp structured_binding_type({:map, _schema}, :map_key), do: [:atom]

  defp structured_binding_type({:map, key, _value}, :map_key), do: [key]
  defp structured_binding_type({:map, _key, value}, :map_value), do: [value]
  defp structured_binding_type(:map, :map_key), do: [:atom]
  defp structured_binding_type(:map, :map_value), do: [:any]
  defp structured_binding_type(:tuple, {:tuple, _index}), do: [:any]
  defp structured_binding_type(:any, _step), do: [:any]
  defp structured_binding_type(_type, _step), do: []

  def host_binding_type?({tag, _, _}) when tag in [:spark_behaviour, :spark_function_behaviour],
    do: true

  def host_binding_type?({:spark_behaviour, _}), do: true
  def host_binding_type?({:spark_function_behaviour, _, _, _}), do: true
  def host_binding_type?({tag, _}) when tag in [:behaviour, :fun, :mfa_or_fun], do: true
  def host_binding_type?(:mfa), do: true
  def host_binding_type?({:or, types}), do: Enum.any?(types, &host_binding_type?/1)
  def host_binding_type?({:wrap_list, type}), do: host_binding_type?(type)
  def host_binding_type?({:custom, Ash.Policy.Authorizer, :validate_condition, []}), do: true
  def host_binding_type?(_type), do: false

  def callback_expectation(types) do
    descriptions = types |> Enum.flat_map(&callback_descriptions/1) |> Enum.uniq()

    if descriptions == [] or :unknown in descriptions do
      "the expected callback type"
    else
      Enum.join(descriptions, " or ")
    end
  end

  defp callback_descriptions({:or, types}),
    do: Enum.flat_map(types, &callback_descriptions/1)

  defp callback_descriptions({:wrap_list, type}), do: callback_descriptions(type)

  defp callback_descriptions({:fun, arity}) when is_integer(arity),
    do: ["a function of arity #{arity}"]

  defp callback_descriptions({:fun, args}) when is_list(args),
    do: callback_descriptions({:fun, length(args)})

  defp callback_descriptions({:fun, args, _return}) when is_list(args),
    do: callback_descriptions({:fun, args})

  defp callback_descriptions({:mfa_or_fun, arity}),
    do: callback_descriptions(:mfa) ++ callback_descriptions({:fun, arity})

  defp callback_descriptions(:mfa), do: ["an MFA tuple"]
  defp callback_descriptions(_type), do: [:unknown]

  def binding_compatible?(value, {:or, types}),
    do: Enum.any?(types, &binding_compatible?(value, &1))

  def binding_compatible?(value, {wrapper, type})
      when wrapper in [:wrap_list, :list] and is_list(value),
      do: Enum.all?(value, &binding_compatible?(&1, type))

  def binding_compatible?(value, {:wrap_list, type}), do: binding_compatible?(value, type)

  def binding_compatible?(value, {:custom, Ash.Policy.Authorizer, :validate_condition, []}),
    do: binding_compatible?(value, {:wrap_list, {:spark_behaviour, Ash.Policy.Check}})

  def binding_compatible?(value, type) do
    case {schema_kind(type), binding_module(value)} do
      {kind, module} when not is_nil(kind) and not is_nil(module) ->
        behavior = behavior_module(kind)

        if Code.ensure_loaded?(module) do
          Spark.implements_behaviour?(module, behavior)
        else
          String.starts_with?(Atom.to_string(module), "Elixir.")
        end

      _ ->
        schema = Spark.Options.new!(binding: [type: type])
        match?({:ok, _}, Spark.Options.validate([binding: value], schema))
    end
  end

  defp binding_module({module, opts}) when is_atom(module) and is_list(opts),
    do: binding_module(module)

  defp binding_module(module) when is_atom(module) and module not in [nil, true, false],
    do: module

  defp binding_module(_value), do: nil

  def behavior_type?({tag, types}) when tag in [:or, :tuple] and is_list(types),
    do: Enum.any?(types, &behavior_type?/1)

  def behavior_type?({tag, type}) when tag in [:list, :wrap_list],
    do: behavior_type?(type)

  def behavior_type?({tag, %Spark.Options{schema: keys}}),
    do: behavior_type?({tag, keys})

  def behavior_type?({tag, keys})
      when tag in [:map, :keyword_list, :non_empty_keyword_list] and is_list(keys),
      do:
        Enum.any?(keys, fn {_key, definition} -> behavior_type?(definition_type(definition)) end)

  def behavior_type?({:tagged_tuple, _tag, type}), do: behavior_type?(type)
  def behavior_type?({:map, key, value}), do: behavior_type?(key) or behavior_type?(value)
  def behavior_type?(type), do: not is_nil(schema_kind(type))

  defp schema_kind({wrapper, type}) when wrapper in [:wrap_list, :list],
    do: schema_kind(type)

  defp schema_kind({:or, types}) do
    case types |> Enum.map(&schema_kind/1) |> Enum.reject(&is_nil/1) |> Enum.uniq() do
      [kind] -> kind
      _ -> nil
    end
  end

  defp schema_kind({:custom, Ash.Policy.Authorizer, :validate_condition, []}), do: :policy_check

  defp schema_kind({:spark_behaviour, module}), do: schema_kind(module, nil)
  defp schema_kind({:spark_behaviour, module, builtins}), do: schema_kind(module, builtins)
  defp schema_kind({:spark_function_behaviour, module, _function}), do: schema_kind(module, nil)

  defp schema_kind({:spark_function_behaviour, module, builtins, _function}),
    do: schema_kind(module, builtins)

  defp schema_kind(_type), do: nil

  defp schema_kind(module, builtins),
    do: Map.get(@schema_kinds, module, {:extension, module, builtins})

  def validation_combiner?(:validation, name) do
    function =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Validation.Builtins.", "")

    function in ~w(any all negate)
  end

  def validation_combiner?(_kind, _name), do: false

  def label({:extension, module, _builtins}), do: "#{inspect(module)} behavior"
  def label(:action_implementation), do: "generic action implementation"
  def label(kind), do: kind |> Atom.to_string() |> String.replace("_", " ")

  def new(registrations) when is_list(registrations) do
    Enum.reduce_while(registrations, {:ok, %{}}, fn
      {group, entries} = entry, {:ok, registry} when is_atom(group) and is_list(entries) ->
        case registration_kind(group) do
          nil ->
            {:halt, {:error, "invalid Spark behavior group #{inspect(entry)}"}}

          kind ->
            key = registry_key(kind)

            case register(entries, kind, Map.get(registry, key, %{})) do
              {:ok, entries} -> {:cont, {:ok, Map.put(registry, key, entries)}}
              error -> {:halt, error}
            end
        end

      entry, _ ->
        {:halt, {:error, "invalid Spark behavior group #{inspect(entry)}"}}
    end)
  end

  def new(_registrations), do: {:error, "Spark behavior registrations must be a keyword list"}

  def with_extensions(registry, extensions) do
    {errors, registry} =
      Enum.flat_map_reduce(extensions, registry, fn extension, registry ->
        case new(extension_registrations(extension)) do
          {:ok, entries} ->
            conflicts =
              for {kind, offered} <- Enum.sort(entries),
                  name <- Enum.sort(Map.keys(offered)),
                  Map.has_key?(Map.get(registry, kind, %{}), name) do
                "#{inspect(extension)}: Spark behavior '#{name}' conflicts with an existing registration"
              end

            registry =
              Map.merge(registry, entries, fn _kind, current, offered ->
                Map.merge(offered, current)
              end)

            {conflicts, registry}

          {:error, message} ->
            {["#{inspect(extension)}: #{message}"], registry}
        end
      end)

    {registry, builtins} = check_extension_builtins(registry, extensions)

    builtin_errors =
      Enum.map(builtins, fn {kind, name} ->
        "Spark #{label(kind)} '#{name}' conflicts with a built-in from #{inspect(builtins_module(kind))}"
      end)

    {registry, errors ++ builtin_errors}
  end

  defp extension_registrations(extension) do
    if function_exported?(extension, :spark_file_behaviors, 0),
      do: extension.spark_file_behaviors(),
      else: []
  end

  defp registration_kind(kind) when is_map_key(@kinds, kind), do: kind

  defp registration_kind(module) do
    if Code.ensure_loaded?(module) && function_exported?(module, :behaviour_info, 1) do
      schema_kind(module, nil)
    end
  end

  defp registry_key({:extension, module, _builtins}), do: module
  defp registry_key(kind), do: kind

  defp behavior_module({:extension, module, _builtins}), do: module
  defp behavior_module(kind), do: @kinds[kind] |> elem(0)

  def builtins_module({:extension, _module, builtins}), do: builtins
  def builtins_module(kind), do: @kinds[kind] |> elem(1)

  def active_kind({:extension, module, builtins} = kind, registry) do
    if builtins || Map.has_key?(registry, module), do: kind
  end

  def active_kind(kind, _registry), do: kind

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
    behavior = behavior_module(kind)
    implementation = options[:implementation]
    arguments = Keyword.get(options, :arguments, [])
    qualifier = options[:qualifier]
    editor = options[:editor]

    cond do
      !Identifier.name?(name) or name == "implementation" ->
        {:error, "invalid Spark #{label(kind)} name '#{name}'"}

      builtin?(kind, name) ->
        {:error, "Spark #{label(kind)} '#{name}' conflicts with an Ash built-in"}

      Map.has_key?(registry, name) ->
        {:error, "duplicate Spark #{label(kind)} '#{name}'"}

      not is_nil(qualifier) and not is_atom(qualifier) ->
        {:error, "invalid qualifier for Spark #{label(kind)} '#{name}'"}

      not is_nil(editor) and not is_atom(editor) ->
        {:error, "invalid editor module for Spark #{label(kind)} '#{name}'"}

      is_nil(implementation) or !is_atom(implementation) or
          (Code.ensure_loaded?(implementation) and
             !Spark.implements_behaviour?(implementation, behavior)) ->
        {:error,
         "Spark #{label(kind)} '#{name}' requires a module implementing #{inspect(behavior)}"}

      true ->
        # A project can generate Spark resources before compiling its own implementation modules.
        schema = Spark.Options.new!(arguments)

        {:ok,
         %{
           implementation: implementation,
           arguments: arguments,
           schema: schema,
           qualifier: qualifier,
           editor: editor
         }}
    end
  rescue
    error in [ArgumentError, Spark.Options.ValidationError] ->
      {:error,
       "invalid arguments for Spark #{label(kind)} '#{name}': #{Exception.message(error)}"}
  end

  def builtin?(kind, "expr") when kind in [:policy_check, :calculation], do: true

  def builtin?(kind, name) do
    module = builtins_module(kind)

    function =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix(inspect(module) <> ".", "")

    function in builtin_names(module)
  end

  def qualified_builtin_namespace?(:change, "Ash.Resource.Change.Builtins.previous"), do: false

  def qualified_builtin_namespace?(kind, name) do
    module = builtins_module(kind)
    not is_nil(module) && String.starts_with?(name, inspect(module) <> ".")
  end

  @validation_fields %{
    "present" => {Validation.Present, attributes: {[:action_inputs], :list}},
    "absent" => {Validation.Present, attributes: {[:action_inputs], :list}},
    "attributes_present" => {Validation.AttributesPresent, attributes: {[:attributes], :list}},
    "attributes_absent" => {Validation.AttributesPresent, attributes: {[:attributes], :list}},
    "confirm" =>
      {Validation.Confirm,
       field: {[:action_inputs], :single}, confirmation: {[:action_inputs], :single}},
    "changing" => {Validation.Changing, field: {[:attributes, :relationships], :single}},
    "one_of" => {Validation.OneOf, attribute: {[:action_inputs], :single}},
    "string_length" => {Validation.StringLength, attribute: {[:action_inputs], :single}},
    "byte_size" => {Validation.ByteSize, attribute: {[:action_inputs], :single}},
    "match" => {Validation.Match, attribute: {[:action_inputs], :single}},
    "argument_equals" => {Validation.ArgumentEquals, argument: {[:arguments], :single}},
    "argument_does_not_equal" =>
      {Validation.ArgumentDoesNotEqual, argument: {[:arguments], :single}},
    "argument_in" => {Validation.ArgumentIn, argument: {[:arguments], :single}}
  }

  @validation_fields_by_module Map.new(@validation_fields, fn {_name, {module, fields}} ->
                                 {module, fields}
                               end)

  def validation_field_spec(name), do: Map.get(@validation_fields, name)
  def validation_field_options(module), do: Map.get(@validation_fields_by_module, module, [])

  def builtin_field_argument(kind, name, index) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix(inspect(builtins_module(kind)) <> ".", "")

    kind |> builtin_field_arguments(name) |> Enum.at(index)
  end

  def action_inputs(type) when type in [:read, :action, "read", "action"], do: [:arguments]
  def action_inputs(_type), do: [:attributes, :arguments]

  defp builtin_field_arguments(:validation, name) when is_map_key(@validation_fields, name) do
    {_module, fields} = validation_field_spec(name)
    Keyword.values(fields)
  end

  defp builtin_field_arguments(:validation, name) when name in ~w(numericality compare),
    do: [{[:action_inputs], :single}]

  defp builtin_field_arguments(:validation, name)
       when name in ~w(attribute_equals attribute_does_not_equal attribute_in data_one_of),
       do: [{[:attributes], :single}]

  defp builtin_field_arguments(:change, "manage_relationship"),
    do: [{[:arguments], :single}, {[:relationships], :single}]

  defp builtin_field_arguments(:change, "relate_actor"),
    do: [{[:to_one_relationships], :single}]

  defp builtin_field_arguments(:change, name)
       when name in ~w(cascade_update cascade_destroy),
       do: [{[:relationships], :single}]

  defp builtin_field_arguments(:change, name) when name in ~w(increment optimistic_lock),
    do: [{[:arithmetic_attributes], :single}]

  defp builtin_field_arguments(:change, name)
       when name in ~w(set_attribute set_new_attribute update_change atomic_set atomic_update prevent_change),
       do: [{[:attributes], :single}]

  defp builtin_field_arguments(:policy_check, "relating_to_actor"),
    do: [{[:belongs_to], :single}]

  defp builtin_field_arguments(:policy_check, "changing_relationship"),
    do: [{[:relationships], :single}]

  defp builtin_field_arguments(:policy_check, "changing_relationships"),
    do: [{[:relationships], :list}]

  defp builtin_field_arguments(_kind, _name), do: []

  def builtin_binding_type(kind, name, index) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix(inspect(builtins_module(kind)) <> ".", "")

    case {kind, name, index} do
      {kind, "set_context", 0} when kind in [:change, :preparation] ->
        {:custom, __MODULE__, :validate_context_binding, []}

      {:change, name, 1} when name in ["set_attribute", "set_new_attribute"] ->
        {:custom, Ash.Resource.Change.SetAttribute, :validate_value, []}

      _ ->
        nil
    end
  end

  def validate_context_binding(context) when is_map(context), do: {:ok, context}

  def validate_context_binding({module, function, args} = value)
      when is_atom(module) and is_atom(function) and is_list(args) do
    arity = length(args) + 1

    if Code.ensure_loaded?(module) and not function_exported?(module, function, arity) do
      {:error,
       "expected #{inspect(module)}.#{function}/#{arity} to accept the subject followed by the bound arguments"}
    else
      {:ok, value}
    end
  end

  def validate_context_binding(_value),
    do: {:error, "expected a context map or a {module, function, arguments} tuple"}

  def comparison_operand?(:validation, name, option) do
    name = String.replace_prefix(name, "Ash.Resource.Validation.Builtins.", "")

    name in ["compare", "numericality"] &&
      Enum.any?(
        Ash.Resource.Validation.Compare.comparison_options(),
        &(Atom.to_string(&1) == option)
      )
  end

  def comparison_operand?(_kind, _name, _option), do: false

  def builtin_options(kind, name, purpose \\ :completion) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix(inspect(builtins_module(kind)) <> ".", "")

    case builtin_option_source(kind, name) do
      {_, Ash.Changeset, :manage_relationship_schema, _} when purpose == :diagnostics ->
        # Ash verifies these options with the caller's action and destination resource.
        nil

      {positional, module, function, internal_keys} ->
        schema =
          for {key, options} <- apply(module, function, []),
              key not in internal_keys,
              purpose == :diagnostics || (!options[:hide] and !options[:private?]) do
            options =
              if name in ~w(absent attributes_absent),
                do: Keyword.update(options, :doc, nil, &String.replace(&1, "present", "absent")),
                else: options

            {key, options}
          end

        {positional, schema}

      nil ->
        nil
    end
  end

  defp builtin_option_source(:validation, name) when name in ~w(present absent),
    do: {1, Ash.Resource.Validation.Present, :opt_schema, [:attributes]}

  defp builtin_option_source(:validation, name)
       when name in ~w(attributes_present attributes_absent),
       do: {1, Ash.Resource.Validation.AttributesPresent, :opt_schema, [:attributes]}

  defp builtin_option_source(:validation, "changing"),
    do: {1, Ash.Resource.Validation.Changing.Opts, :schema, [:field]}

  defp builtin_option_source(:validation, "string_length"),
    do: {1, Ash.Resource.Validation.StringLength, :opt_schema, [:attribute]}

  defp builtin_option_source(:validation, "byte_size"),
    do: {1, Ash.Resource.Validation.ByteSize, :opt_schema, [:attribute]}

  defp builtin_option_source(:validation, name) when name in ~w(compare numericality),
    do: {1, Ash.Resource.Validation.Compare, :opt_schema, [:attribute]}

  defp builtin_option_source(:change, "relate_actor"),
    do: {1, Ash.Resource.Change.RelateActor, :opt_schema, [:relationship]}

  defp builtin_option_source(:change, "set_attribute"),
    do: {2, Ash.Resource.Change.SetAttribute, :opt_schema, [:attribute, :value]}

  defp builtin_option_source(:change, "increment"),
    do: {1, Ash.Resource.Change.Increment, :opt_schema, []}

  defp builtin_option_source(:change, "get_and_lock_for_update"),
    do: {0, Ash.Resource.Change.GetAndLock, :opt_schema, []}

  defp builtin_option_source(:change, "get_and_lock"),
    do: {1, Ash.Resource.Change.GetAndLock, :opt_schema, []}

  defp builtin_option_source(:change, name) when name in ~w(atomic_set atomic_update),
    do: {2, Ash.Resource.Change.Atomic, :opt_schema, []}

  defp builtin_option_source(:change, name)
       when name in ~w(before_action after_action before_transaction after_transaction),
       do: {1, Ash.Resource.Change.BeforeAction, :opt_schema, []}

  defp builtin_option_source(:change, "manage_relationship"),
    do: {1..2, Ash.Changeset, :manage_relationship_schema, []}

  defp builtin_option_source(:change, "cascade_update"),
    do: {1, Ash.Resource.Change.CascadeUpdate, :opt_schema, [:relationship]}

  defp builtin_option_source(:change, "cascade_destroy"),
    do: {1, Ash.Resource.Change.CascadeDestroy, :opt_schema, [:relationship, :resource]}

  defp builtin_option_source(:preparation, "build"),
    do: {0, Ash.Query, :build_opts, []}

  defp builtin_option_source(_kind, _name), do: nil

  def changing_attributes_options do
    [
      from: [doc: "The attribute's previous value."],
      to: [doc: "The attribute's new value."]
    ]
  end

  def resolve(registry, kind, name) do
    entries = Map.get(registry, registry_key(kind), %{})

    case name |> String.replace_prefix("Elixir.", "") |> String.split(".") |> Enum.split(-1) do
      {[], [function]} ->
        Map.get(entries, function)

      {qualifier, [function]} ->
        case Map.get(entries, function) do
          %{qualifier: module} = registration when not is_nil(module) ->
            if Enum.join(qualifier, ".") == inspect(module), do: registration

          _ ->
            nil
        end
    end
  end

  def names(registry, kind) do
    module = builtins_module(kind)
    extra = if kind in [:policy_check, :calculation], do: ["expr"], else: []

    Enum.sort(
      Enum.uniq(
        builtin_names(module) ++ extra ++ Map.keys(Map.get(registry, registry_key(kind), %{}))
      )
    )
  end

  defp check_extension_builtins(registry, extensions) do
    if Enum.any?(Map.keys(registry), &(not is_map_key(@kinds, &1))) do
      collisions =
        for extension <- extensions,
            section <- extension.sections(),
            schema <- section_schemas(section, [section.name], extensions),
            {_key, definition} <- schema,
            {:extension, module, builtins} = kind <- extension_kinds(definition_type(definition)),
            not is_nil(builtins),
            name <- Map.keys(Map.get(registry, module, %{})),
            builtin?(kind, name),
            uniq: true,
            do: {kind, name}

      registry =
        Enum.reduce(collisions, registry, fn {{:extension, module, _builtins}, name}, registry ->
          Map.update!(registry, module, &Map.delete(&1, name))
        end)

      {registry, Enum.sort(collisions)}
    else
      {registry, []}
    end
  end

  defp section_schemas(section, path, extensions) do
    sections =
      Enum.flat_map(section.sections, &section_schemas(&1, path ++ [&1.name], extensions))

    entities =
      Enum.flat_map(Declarations.section_entities(section, path, extensions), &entity_schemas/1)

    [section.schema | sections ++ entities]
  end

  defp entity_schemas(entity) do
    [
      entity.schema
      | Enum.flat_map(entity.entities, fn {_key, children} ->
          Enum.flat_map(children, &entity_schemas/1)
        end)
    ]
  end

  defp extension_kinds({tag, types}) when tag in [:or, :tuple] and is_list(types),
    do: Enum.flat_map(types, &extension_kinds/1)

  defp extension_kinds({tag, type}) when tag in [:list, :wrap_list], do: extension_kinds(type)

  defp extension_kinds({tag, %Spark.Options{schema: keys}}), do: extension_kinds({tag, keys})

  defp extension_kinds({tag, keys})
       when tag in [:map, :keyword_list, :non_empty_keyword_list] and is_list(keys),
       do:
         Enum.flat_map(keys, fn {_key, definition} ->
           extension_kinds(definition_type(definition))
         end)

  defp extension_kinds({:map, key, value}), do: extension_kinds(key) ++ extension_kinds(value)
  defp extension_kinds(type), do: List.wrap(schema_kind(type))

  def zero_arity_builtins(kind) do
    for {name, 0} <- builtin_exports(builtins_module(kind)),
        into: MapSet.new(),
        do: Atom.to_string(name)
  end

  defp builtin_names(module) do
    for {name, _arity} <- builtin_exports(module), do: Atom.to_string(name)
  end

  defp builtin_exports(nil), do: []

  defp builtin_exports(Ash.Resource.Change.Builtins = module) do
    # previous/1 builds a signal payload value, rather than an Ash change.
    (module.__info__(:functions) ++ module.__info__(:macros)) -- [previous: 1]
  end

  defp builtin_exports(module), do: module.__info__(:functions) ++ module.__info__(:macros)

  def bind!(implementation, schema, options, file, position, label) do
    case Spark.Options.validate(options, schema) do
      {:ok, options} ->
        {implementation, options}

      {:error, error} ->
        Ash.SparkFile.Parser.error!(
          file,
          argument_error_position(error, position),
          "invalid #{label}: #{Exception.message(error)}"
        )
    end
  end

  defp argument_error_position(error, %{call: call, arguments: arguments}) do
    case error do
      %{keys_path: [key | _]} -> Map.get(arguments, {:value, key}, call)
      %{key: [key]} -> Map.get(arguments, {:key, key}, call)
      %{key: key} -> Map.get(arguments, {:value, key}, call)
    end
  end

  defp argument_error_position(_error, position), do: position

  def arguments(registration, positional, named) do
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
        {:ok, options}
    end
  end
end
