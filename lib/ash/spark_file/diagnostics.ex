# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Diagnostics do
  @moduledoc false

  alias Ash.Resource.Validation.Compare
  alias Ash.SparkFile.{Behaviors, Declarations, ExpressionDiagnostics}
  alias Ash.SparkFile.Parser
  alias Reactor.Error.Internal.{ComposeError, PlanError}
  alias Spark.Dsl.Entity

  @module_diagnostics [
    ~r/\A\*\* \(Spark\.Error\.DslError\) \[([^\]\r\n]+)\]/,
    ~r/\A(?:Domain|Resource) ([^\r\n]+?) is not present in\b/,
    ~r/\AException while verifying `([^:`\r\n]+):?`/,
    ~r/\APrimary read action `([^`\r\n]+)\.[^.`\r\n]+` has\b/
  ]

  # Run in a short-lived compiler process. Compiling a project can load its
  # modules and run Ash and Spark compile-time hooks.
  def check(sources, opts \\ []) do
    {diagnostics, _catalog} = check_sources(sources, opts, false)
    diagnostics
  end

  def check_with_expression_catalog(sources, opts) do
    check_sources(sources, opts, true)
  end

  defp check_sources(sources, opts, catalog?) do
    opts = Keyword.merge(opts, check_resource_references?: true, recover_native_checks?: true)

    check_sources(sources, opts, catalog?, MapSet.new(), [])
  rescue
    error in [Ash.SparkFile.Parser.Error, CompileError] ->
      {[Ash.SparkFile.compile_error_diagnostic(error)], nil}
  end

  defp check_sources(sources, opts, catalog?, failed_modules, previous_errors) do
    opts = Keyword.put(opts, :failed_native_modules, failed_modules)

    case Ash.SparkFile.compile_with_locations!(sources, opts) do
      {:invalid, diagnostics} ->
        {merge_diagnostics(previous_errors, diagnostics), nil}

      {:partial, source, locations, early_diagnostics} ->
        check_native(
          {source, locations},
          sources,
          opts,
          catalog?,
          previous_errors,
          early_diagnostics
        )

      {source, locations} ->
        check_native({source, locations}, sources, opts, catalog?, previous_errors, [])
    end
  end

  defp check_native(
         {source, locations},
         sources,
         opts,
         catalog?,
         previous_errors,
         early_diagnostics
       ) do
    failed_modules = opts[:failed_native_modules]
    {diagnostics, catalog, failed_module} = compile(source, locations, catalog?)

    if failed_module && !MapSet.member?(failed_modules, failed_module) do
      # The native compiler stops at a failing module. Retry independent modules
      # with the same dependency filtering used for parser and schema failures.
      errors = Enum.filter(diagnostics, &(&1.severity == :error))

      check_sources(
        sources,
        opts,
        catalog?,
        MapSet.put(failed_modules, failed_module),
        merge_diagnostics(previous_errors, errors)
      )
    else
      {merge_diagnostics(previous_errors ++ early_diagnostics, diagnostics), catalog}
    end
  end

  defp merge_diagnostics([], diagnostics), do: diagnostics

  defp merge_diagnostics(previous, diagnostics) do
    (previous ++ diagnostics)
    |> Enum.uniq()
    |> Enum.sort_by(&{&1.file, &1.line, Map.get(&1, :column, 0)})
  end

  defp compile(source, locations, catalog?) do
    generated = Path.expand("ash_spark_diagnostics.ex")

    # Spark builds nested entities using process-local state. A failed
    # expansion can leave that state behind, so retries need a fresh process.
    {{result, messages}, constraint_errors} =
      Task.async(fn ->
        Ash.Type.ConstraintDiagnostics.collect(fn ->
          Code.with_diagnostics(fn ->
            try do
              {:ok, compile_with_annotations(source, generated)}
            rescue
              error -> {:error, error, __STACKTRACE__}
            end
          end)
        end)
      end)
      |> Task.await(:infinity)

    diagnostics =
      messages
      |> Enum.flat_map(&expand_verifier_warning(&1, generated))
      |> Enum.flat_map(fn message ->
        case reported_location(message, generated, locations) do
          nil -> []
          location -> [diagnostic(location, message.severity, message.message)]
        end
      end)
      |> Enum.uniq()

    case result do
      {:ok, modules} ->
        catalog =
          if catalog?, do: Ash.SparkFile.Completion.Compiled.expression_catalog(modules)

        reactor_diagnostics = reactor_scope_diagnostics(modules, locations)

        {argument_warnings, calculation_warnings} =
          Ash.SparkFile.ExpressionDiagnostics.argument_warnings(locations, generated)

        superseded = argument_warnings |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new()
        diagnostics = Enum.reject(diagnostics, &superseded_argument_warning?(&1, superseded))

        diagnostics =
          translate_map_warnings(diagnostics, reactor_diagnostics) ++
            Enum.map(argument_warnings, &elem(&1, 0)) ++
            calculation_warnings ++
            Ash.SparkFile.PolicyDiagnostics.check(Enum.map(locations, & &1.policy_scope)) ++
            Ash.SparkFile.PolicyDiagnostics.expression_errors(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.check(Enum.map(locations, & &1.expression_scope)) ++
            Ash.SparkFile.ExpressionDiagnostics.behavior_errors(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.validation_action_warnings(locations, generated) ++
            validation_field_warnings(locations, generated, diagnostics) ++
            Ash.SparkFile.ResourceReferences.compiled_diagnostics(locations, generated) ++
            Ash.SparkFile.ResourceReferences.publication_diagnostics(locations, generated) ++
            relationship_read_warnings(locations, generated) ++
            aggregate_multitenancy_errors(locations, generated) ++
            Ash.SparkFile.Signals.payload_diagnostics(locations, generated) ++
            extension_diagnostics(locations, generated) ++
            unavailable_domain_warnings(locations, modules) ++
            Ash.SparkFile.ExpressionDiagnostics.interface_query_errors(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.concat_errors(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.sort_errors(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.selection_diagnostics(locations, generated) ++
            Ash.SparkFile.ExpressionDiagnostics.load_errors(locations, generated) ++
            reactor_diagnostics

        {diagnostics, catalog, nil}

      {:error, %Ash.SparkFile.Parser.Error{} = error, stacktrace} ->
        module = module_at_line(locations, stack_line(stacktrace, generated))
        {diagnostics ++ [Ash.SparkFile.compile_error_diagnostic(error)], nil, module}

      {:error, error, stacktrace} ->
        error_line = exception_line(error, generated) || stack_line(stacktrace, generated)
        reactors = reactor_locations(locations)
        {plan_owner, plan_ranges} = reactor_plan_ranges(error, error_line, reactors)
        failed_module = plan_owner || failed_module(error, error_line, locations)

        if Enum.any?(diagnostics, &(&1.severity == :error)) do
          {diagnostics, nil, failed_module}
        else
          owner = Enum.find(locations, &(&1.module == failed_module))
          reactor_owner = Enum.find(reactors, &(&1.module == failed_module))

          ranges =
            case plan_ranges ++ field_policy_error_ranges(error, owner, locations) do
              [] ->
                location =
                  reactor_return_range(error, reactor_owner, error_line) ||
                    relationship_compile_range(error, owner) ||
                    reactor_compile_range(error, owner, generated) ||
                    location_at(locations, error_line) ||
                    (owner && owner.location) ||
                    List.first(locations).location

                [
                  native_constraint_error_range(error, location, constraint_errors) ||
                    native_list_error_range(error, location, owner) ||
                    exception_range(error, location)
                ]

              ranges ->
                ranges
            end

          message = compiler_error_message(error)
          {diagnostics ++ Enum.map(ranges, &diagnostic(&1, :error, message)), nil, failed_module}
        end
    end
  end

  defp compiler_error_message(%ComposeError{message: message, outer_reactor: %{id: module}})
       when is_binary(message) and is_atom(module),
       do: String.trim(message)

  defp compiler_error_message(%PlanError{message: message}) when is_binary(message),
    do: String.trim(message)

  defp compiler_error_message(%Spark.Error.DslError{
         path: [:reactor, :transaction, _, :return, _],
         message: message
       }),
       do: message

  defp compiler_error_message(error), do: Exception.message(error)

  defp field_policy_error_ranges(
         %Spark.Error.DslError{
           path: [:field_policies],
           message: "Invalid field reference(s) in field policy: " <> details
         },
         %{entries: _, fragments: _} = owner,
         locations
       ) do
    [fields | _] = String.split(details, "\n\n", parts: 2)

    with {:ok, fields} when is_list(fields) <-
           Code.string_to_quoted(fields, existing_atoms_only: true) do
      authored =
        for %{name: kind} = entry <- field_policy_source_entries(owner, locations),
            kind in ["field_policy", "field_policy_bypass"],
            field when is_atom(field) <- fields,
            tokens = positional_reference_tokens(entry, 0),
            range = reference_token_range(tokens, [Atom.to_string(field)], entry),
            range != entry,
            uniq: true,
            do: range

      authored ++ compiled_field_policy_attachments(owner, locations, fields)
    else
      _ -> []
    end
  end

  defp field_policy_error_ranges(
         %Spark.Error.DslError{
           path: [:field_policies],
           message: "Missing field reference(s) in field policies: " <> _
         },
         %{entries: _, fragments: _} = owner,
         locations
       ) do
    authored =
      Enum.find(field_policy_source_entries(owner, locations), &(&1.name == "field_policies"))

    List.wrap(authored || List.last(compiled_field_policy_attachments(owner, locations, :any)))
  end

  defp field_policy_error_ranges(_error, _owner, _locations), do: []

  defp field_policy_source_entries(%{entries: local, fragments: fragments}, locations) do
    inherited =
      for module <- Enum.reverse(fragments), %{module: ^module, entries: entries} <- locations do
        entries
      end

    Enum.concat([local | inherited])
  end

  defp compiled_field_policy_attachments(owner, locations, fields) do
    authored_modules = MapSet.new(locations, & &1.module)

    for {module, range} <- owner.fragment_attachments,
        not MapSet.member?(authored_modules, inspect(module)),
        Declarations.loaded_fragment?(module, Ash.Resource),
        policy <- Spark.Dsl.Extension.get_entities(module.spark_dsl_config(), [:field_policies]),
        fields == :any or Enum.any?(policy.fields, &(&1 in fields)),
        uniq: true,
        do: range
  end

  defp failed_module(%ComposeError{outer_reactor: %{id: module}}, line, locations) do
    name = inspect(module)
    if Enum.any?(locations, &(&1.module == name)), do: name, else: module_at_line(locations, line)
  end

  defp failed_module(%Spark.Error.DslError{module: module}, line, locations)
       when is_atom(module) and not is_nil(module) do
    name = inspect(module)

    if Enum.any?(locations, &(&1.module == name)),
      do: name,
      else: module_at_line(locations, line)
  end

  defp failed_module(_error, line, locations), do: module_at_line(locations, line)

  defp module_at_line(_locations, nil), do: nil

  defp module_at_line(locations, line) do
    Enum.find_value(locations, fn entry ->
      if contains_line?(entry.location, line), do: entry.module
    end)
  end

  defp compile_with_annotations(source, generated) do
    # Spark uses this compiler option to attach entity and option locations.
    # The diagnostic Mix task runs in its own VM.
    # A buffer can also replace a generated module already loaded from disk.
    previous = Code.compiler_options(debug_info: true, ignore_module_conflict: true)

    try do
      Code.compile_string(source, generated)
    after
      Code.compiler_options(Map.take(previous, [:debug_info, :ignore_module_conflict]))
    end
  end

  defp superseded_argument_warning?(%{severity: :warning, message: message}, superseded) do
    with [resource] <-
           Regex.run(~r/^(?:\*\* \(Spark.Error.DslError\) )?\[([^\]]+)\]/, message,
             capture: :all_but_first
           ),
         ["actions", action, "filter"] <- verifier_path(message),
         [argument] <-
           Regex.run(~r/Filter expression references undefined argument `([^`]+)`/, message,
             capture: :all_but_first
           ) do
      MapSet.member?(superseded, {resource, action, argument})
    else
      _ -> false
    end
  end

  defp superseded_argument_warning?(_diagnostic, _superseded), do: false

  defp expand_verifier_warning(
         %{message: "** (Spark.Error.DslError) Multiple Errors Occurred\n\n" <> details} = warning,
         generated
       ) do
    location =
      Regex.compile!("defined in " <> Regex.escape(Path.basename(generated)) <> ":(\\d+):")

    for message <- String.split(details, "\n---\n") do
      position =
        case String.split(message, "\n", parts: 3) do
          [_, header | _] ->
            case Regex.run(location, header, capture: :all_but_first) do
              [line] -> String.to_integer(line)
              nil -> nil
            end

          _ ->
            nil
        end

      if position do
        %{warning | file: generated, position: position, message: message}
      else
        %{warning | message: message}
      end
    end
  end

  defp expand_verifier_warning(warning, _generated), do: [warning]

  defp reported_location(
         %{file: generated, position: position, message: message},
         generated,
         locations
       ) do
    path = verifier_path(message)

    locations
    |> location_at(line(position))
    |> managed_relationship_range(message)
    |> signal_mapping_range(signal_path(path))
    |> comparison_range(path)
    |> validation_reference_range(message)
    |> publication_range(path)
    |> calculation_option_range(path)
    |> relationship_option_range(path)
    |> omitted_temporal_keys_range(path, message)
    |> aggregate_reference_range(path)
    |> identity_key_range(path)
    |> interface_argument_range(path)
    |> action_input_range(path)
    |> atomic_action_range(path, message)
    |> reactor_run_range(path)
    |> section_option_range(path)
    |> domain_warning_location(locations, path, message)
  end

  defp reported_location(%{file: file} = warning, generated, locations) when is_binary(file) do
    if Path.expand(file) == generated do
      reported_location(%{warning | file: generated}, generated, locations)
    else
      domain_relationship_location(
        warning_module(warning.message),
        verifier_path(warning.message),
        locations
      )
    end
  end

  defp reported_location(
         %{file: nil, message: "resource.base_filter is being overwritten from " <> details},
         _generated,
         locations
       ) do
    with [fragment] <- Regex.run(~r/ by fragment: (?:Elixir\.)?(\S+)\z/, details, capture: [1]),
         %{location: location, expression_scope: {:fragment, _, nodes}} <-
           Enum.find(locations, &(&1.module == fragment)) do
      Enum.find(Enum.reverse(nodes), location, &(&1.name == "base_filter"))
    else
      _ -> nil
    end
  end

  # Some Ash and Spark warnings identify the module without a source position.
  defp reported_location(%{file: nil, message: message}, _generated, locations) do
    module = warning_module(message)

    case Enum.find(locations, &(&1.module == module)) do
      %{location: location} = owner ->
        path = verifier_path(message)

        domain_warning_location(nil, [owner], path, message) ||
          domain_relationship_location(module, path, [owner]) ||
          signal_location(message, owner, locations) ||
          reactor_warning_range(owner.entries, path) ||
          location

      nil ->
        nil
    end
  end

  defp reported_location(_, _, _), do: nil

  defp warning_module(message) do
    Enum.find_value(@module_diagnostics, fn pattern ->
      case Regex.run(pattern, message, capture: :all_but_first) do
        [module] -> module
        _ -> nil
      end
    end)
  end

  defp domain_warning_location(fallback, locations, ["domain"], message) do
    module = warning_module(message)

    with %{domain_range: range, location: location} when not is_nil(range) <-
           Enum.find(locations, &(&1.module == module)) do
      token_range(location, range)
    else
      _ -> fallback
    end
  end

  defp domain_warning_location(fallback, _locations, _path, _message), do: fallback

  defp domain_relationship_location(
         module,
         ["resources", resource, "relationships" | _],
         locations
       ) do
    with %{definition: "domain", location: location, entries: entries} <-
           Enum.find(locations, &(&1.module == module)) do
      Enum.find_value(entries, location, fn
        %{name: "resource", argument_tokens: [token | _], declaration_name: name} = entry ->
          if inspect(name) == String.replace_prefix(resource, "Elixir.", ""),
            do: token_range(entry, token)

        _ ->
          nil
      end)
    end
  end

  defp domain_relationship_location(_module, _path, _locations), do: nil

  defp unavailable_domain_warnings(locations, modules) do
    generated = Map.new(modules, fn {module, _bytecode} -> {inspect(module), module} end)

    for %{definition: "resource", domain_range: range, location: location, module: name} <-
          locations,
        not is_nil(range),
        resource = generated[name],
        domain = Ash.Resource.Info.domain(resource),
        not Code.ensure_loaded?(domain) do
      location
      |> token_range(range)
      |> diagnostic(:warning, "Could not load Ash domain #{inspect(domain)}.")
    end
  end

  defp signal_location(message, owner, locations) do
    with {path, _mapping} = warning_path <- message |> verifier_path() |> signal_path() do
      scopes = [owner | Enum.filter(locations, &(&1.module in owner.fragments))]

      case for(
             scope <- scopes,
             {key, location} <- scope.signal_locations,
             key == path,
             do: location
           ) do
        [location] -> signal_mapping_range(location, warning_path)
        _ -> nil
      end
    else
      _ -> nil
    end
  end

  defp signal_path(path) do
    case path do
      ["actions", type, action, "emit", signal | mapping] ->
        {["actions", type, action, "emit", signal], mapping}

      ["signals_in", "from", module, "on", name | mapping] ->
        {["signals_in", "from", String.replace_prefix(module, "Elixir.", ""), "on", name],
         mapping}

      _ ->
        nil
    end
  end

  defp verifier_path(message) do
    with [module, header | _] <- String.split(message, "\n", parts: 3),
         true <- String.starts_with?(module, ["** (Spark.Error.DslError) [", "["]),
         [path | _] <- String.split(header, " defined in ", parts: 2) do
      path
      |> String.trim_trailing()
      |> String.trim_trailing(":")
      |> String.trim_trailing()
      |> String.split(" -> ")
    else
      _ -> []
    end
  end

  defp comparison_range(%{expression_reference_tokens: tokens} = location, path) do
    case Enum.take(path, -3) do
      ["compare", option, field] ->
        case validation_operand_locations(location, Compare, field, option) do
          [range] -> Map.merge(location, range)
          _ -> comparison_token_range(location, tokens, option, field)
        end

      _ ->
        location
    end
  end

  defp comparison_range(location, _path), do: location

  defp validation_operand_locations(location, module, field, option \\ nil) do
    for {_, ^module, key, ^field, {line, column, end_column}} <-
          Map.get(location, :validation_field_ranges, []),
        is_nil(option) or Atom.to_string(key) == option,
        uniq: true,
        do: %{line: line, column: column, end_column: end_column}
  end

  defp comparison_token_range(location, tokens, option, field) do
    tokens =
      if option == "attribute",
        do: tokens,
        else: tokens |> Enum.drop_while(&(elem(&1, 0) != option)) |> Enum.drop(1)

    Enum.find_value(tokens, location, fn
      {":" <> _ = spelling, position} = token ->
        if Parser.symbol!(spelling, location.file, position) == {:symbol, field},
          do: token_range(location, token)

      {^field, _position} = token ->
        token_range(location, token)

      _ ->
        nil
    end)
  end

  defp validation_field_warnings(locations, generated, native_diagnostics) do
    ranges =
      for %{message: message} = diagnostic <- native_diagnostics,
          native_validation_warning?(message),
          into: MapSet.new(),
          do: Map.take(diagnostic, [:file, :line, :column, :end_column])

    locations
    |> Ash.SparkFile.ExpressionDiagnostics.validation_field_warnings(generated)
    |> Enum.reject(&MapSet.member?(ranges, Map.take(&1, [:file, :line, :column, :end_column])))
  end

  defp native_validation_warning?(message) do
    String.contains?(message, "Ash.Resource.Verifiers.ValidateAttributeArgumentValidations.")
  end

  defp validation_reference_range(%{expression_call_tokens: calls} = location, message) do
    with true <- native_validation_warning?(message),
         [helper, spelling] <-
           Regex.run(~r/^[ \t]+`([a-z_?!]+)` refers to `(:[^`]+)`, but/m, message,
             capture: :all_but_first
           ),
         false <- helper == "compare",
         {:symbol, name} <-
           Parser.symbol!(spelling, location.file, {location.line, location.column}) do
      ranges =
        case Behaviors.validation_field_spec(helper) do
          {module, _fields} -> validation_operand_locations(location, module, name)
          nil -> []
        end

      case ranges do
        [range] -> Map.merge(location, range)
        _ -> validation_reference_token_range(location, calls, helper, name)
      end
    else
      _ -> location
    end
  end

  defp validation_reference_range(location, _message), do: location

  defp validation_reference_token_range(location, calls, helper, name) do
    matches =
      calls
      |> Enum.chunk_every(2, 1, [nil])
      |> Enum.flat_map(fn [{call, position}, next] ->
        if call == helper or String.ends_with?(call, "." <> helper) do
          location.expression_reference_tokens
          |> positions_between(position, next && elem(next, 1))
          |> Enum.filter(fn
            {":" <> _ = token, position} ->
              Parser.symbol!(token, location.file, position) == {:symbol, name}

            _ ->
              false
          end)
        else
          []
        end
      end)

    case matches do
      [token] -> token_range(location, token)
      _ -> location
    end
  end

  defp publication_range(%{publication_action_token: {_, _} = token} = location, [
         "pub_sub",
         "publish",
         "action",
         _name
       ]),
       do: token_range(location, token)

  defp publication_range(%{expression_reference_tokens: tokens} = location, [
         "pub_sub",
         "publish",
         "transform",
         name
       ]) do
    # An inline option includes its key in this location's header. A setter
    # block gets its own location with only its argument tokens.
    arguments =
      case Enum.split_while(tokens, &(elem(&1, 0) != "transform")) do
        {_, [_key, first | rest]} -> [first | rest]
        _ -> tokens
      end

    Enum.find_value(arguments, location, fn
      {":" <> _ = spelling, position} = token ->
        if Parser.symbol!(spelling, location.file, position) == {:symbol, name},
          do: token_range(location, token)

      {^name, _position} = token ->
        token_range(location, token)

      _ ->
        nil
    end)
  end

  defp publication_range(location, _path), do: location

  defp calculation_option_range(%{option_locations: options} = location, [
         "calculations",
         _name,
         "load"
       ]) do
    Enum.find_value(options, location, fn
      {key, line, column, end_column}
      when key in ["load", {:symbol, "load"}, {:string, "load"}] ->
        %{location | line: line, column: column, end_column: end_column}

      _ ->
        nil
    end)
  end

  defp calculation_option_range(location, _path), do: location

  @relationship_options ~w(source_attribute destination_attribute source_attribute_on_join_resource destination_attribute_on_join_resource through)

  defp relationship_option_range(
         %{name: "resource", argument_tokens: [token | _]} = location,
         ["resources", _resource, "relationships" | _]
       ),
       do: token_range(location, token)

  defp relationship_option_range(location, [
         "resources",
         _resource,
         "relationships",
         _name,
         option
       ])
       when option in ~w(domain through),
       do: option_reference_range(location, option, :first_reference) || location

  defp relationship_option_range(location, [
         "resources",
         _resource,
         "relationships",
         name,
         "destination"
       ]),
       do: relationship_option_range(location, ["relationships", name, "destination", nil])

  defp relationship_option_range(%{argument_tokens: [_, {_, _} = destination | _]} = location, [
         "relationships",
         _name,
         "destination",
         _module
       ]),
       do: token_range(location, destination)

  defp relationship_option_range(location, ["relationships", _name, "through", hop, index]) do
    option_reference_range(location, "through", ["indexed_hop", hop, index]) || location
  end

  defp relationship_option_range(location, ["relationships", _name, option | reference])
       when option in @relationship_options,
       do: option_reference_range(location, option, reference) || location

  defp relationship_option_range(location, ["relationships", _name, "temporal_keys", index]) do
    option_reference_range(location, "temporal_keys", ["tuple_index", index]) || location
  end

  defp relationship_option_range(location, _path), do: location

  defp omitted_temporal_keys_range(
         %{argument_tokens: [{_, _} = name | _]} = location,
         ["relationships", _name],
         message
       ) do
    if String.contains?(message, "involves a temporal resource and must set `temporal_keys"),
      do: token_range(location, name),
      else: location
  end

  defp omitted_temporal_keys_range(location, _path, _message), do: location

  defp aggregate_reference_range(location, ["aggregates", _name, option, reference]) do
    option_reference_range(location, option, [reference]) ||
      aggregate_argument_range(location, option, reference) ||
      location
  end

  defp aggregate_reference_range(location, ["aggregates", _name, option, hop, index])
       when option in ["relationship_path", "join_filter"] do
    with {index, ""} <- Integer.parse(index) do
      argument = if option == "join_filter", do: 0, else: 1

      location
      |> positional_reference_tokens(argument)
      |> Enum.slice(index, 1)
      |> reference_token_range([hop], location)
    else
      _ -> location
    end
  end

  defp aggregate_reference_range(location, _path), do: location

  defp aggregate_argument_range(
         %{argument_tokens: [_, target | _]} = location,
         "relationship_path",
         _reference
       ),
       do: token_range(location, target)

  defp aggregate_argument_range(%{name: kind} = location, "field", field)
       when kind in ~w(first sum list max min avg),
       do: reference_token_range(positional_reference_tokens(location, 2), [field], location)

  defp aggregate_argument_range(_location, _option, _reference), do: nil

  defp identity_key_range(location, ["identities", _name, "keys", key, index]) do
    with {index, ""} <- Integer.parse(index),
         {_, _} = token <- location |> positional_reference_tokens(1) |> Enum.at(index) do
      reference_token_range([token], [key], location)
    else
      _ -> location
    end
  end

  defp identity_key_range(location, _path), do: location

  defp interface_argument_range(%{interface_argument_tokens: tokens} = location, [
         "code_interface",
         _name,
         "args",
         index
       ]) do
    with {index, ""} <- Integer.parse(index),
         {_, _} = token <- Map.get(tokens, index) do
      token_range(location, token)
    else
      _ -> location
    end
  end

  defp interface_argument_range(
         %{constraint_locations: locations, constraint_value_ranges: ranges} = location,
         ["code_interface", _name, "default_options" | keys]
       )
       when keys != [] do
    {key, parents, value?} =
      case Enum.reverse(keys) do
        ["value", key, "private_arguments" | ancestors] ->
          {key, Enum.reverse(["private_arguments" | ancestors]), true}

        [key | ancestors] ->
          {key, Enum.reverse(ancestors), false}
      end

    parents = ["default_options" | parents]

    Enum.find_value(locations, location, fn
      {^key, path, line, column, end_column} ->
        if Enum.map(path, &elem(&1, 0)) == parents do
          range = {line, column, end_column}

          {line, column, end_column} =
            if value? do
              case Map.get(ranges, {line, column}) do
                {value_range, _members} -> value_range
                nil -> range
              end
            else
              range
            end

          %{location | line: line, column: column, end_column: end_column}
        end

      _ ->
        nil
    end)
  end

  defp interface_argument_range(location, ["code_interface", _name, "get_by", field]),
    do: option_reference_range(location, "get_by", [field]) || location

  defp interface_argument_range(location, [
         "code_interface",
         _name,
         "custom_input",
         _input,
         "transform",
         "to",
         target
       ]),
       do: option_reference_range(location, "to", [target]) || location

  defp interface_argument_range(location, _path), do: location

  defp action_input_range(%{name: "defaults"} = location, ["actions", type, "defaults", field]) do
    tokens = Map.get(location.default_action_tokens, type, location.expression_reference_tokens)
    reference_token_range(tokens, [field], location)
  end

  defp action_input_range(location, ["actions", _action, option, field])
       when option in ~w(accept default_accept require_attributes allow_nil_input action_select upsert_identity upsert_fields) do
    option_reference_range(location, option, [field]) || location
  end

  defp action_input_range(location, ["actions", "read", _action, "get_by", field]),
    do: option_reference_range(location, "get_by", [field]) || location

  defp action_input_range(location, ["actions", _action, "upsert_fields", mode, field])
       when mode in ["replace", "replace_all_except"] do
    option_reference_range(location, "upsert_fields", [mode, field]) || location
  end

  defp action_input_range(location, _path), do: location

  defp atomic_action_range(%{name: kind} = location, ["actions", name], message) do
    if String.contains?(message, "` cannot be done atomically, because ") do
      tokens =
        if kind == "defaults" do
          location.expression_reference_tokens
        else
          positional_reference_tokens(location, 0)
        end

      reference_token_range(tokens, [name], location)
    else
      location
    end
  end

  defp atomic_action_range(location, _path, _message), do: location

  defp reactor_run_range(location, ["actions", "action", _name, "run"]),
    do: option_reference_range(location, "run", :first_reference) || location

  defp reactor_run_range(location, _path), do: location

  defp section_option_range(
         %{name: declaration, argument_tokens: [{_, _} = token]} = location,
         ["multitenancy", option]
       )
       when declaration in ["attribute", "strategy"] and option in ["attribute", "strategy"],
       do: token_range(location, token)

  defp section_option_range(
         %{name: "strategy", argument_tokens: [{_, _} = token]} = location,
         ["temporal", "strategy"]
       ),
       do: token_range(location, token)

  defp section_option_range(location, _path), do: location

  defp positional_reference_tokens(%{argument_tokens: arguments} = location, index) do
    case Enum.at(arguments, index) do
      {_, start} ->
        after_argument =
          case Enum.at(arguments, index + 1) do
            {_, position} -> position
            nil -> nil
          end

        positions_between(location.expression_reference_tokens, start, after_argument)

      nil ->
        []
    end
  end

  defp positional_reference_tokens(_location, _index), do: []

  defp aggregate_multitenancy_errors(locations, generated) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        %{multitenancy: :bypass} = aggregate <- Ash.Resource.Info.aggregates(resource),
        annotation = Entity.property_anno(aggregate, :multitenancy) || Entity.anno(aggregate),
        source = ExpressionDiagnostics.expression_source(annotation, entries, generated),
        {:error, error} <-
          [
            Ash.Query.Aggregate.validate_multitenancy(%{
              aggregate
              | resource: aggregate.resource || resource
            })
          ],
        uniq: true do
      range = option_reference_range(source, "multitenancy", ["bypass"]) || source
      diagnostic(range, :error, Exception.message(error))
    end
  end

  defp relationship_read_warnings(locations, generated) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        relationship <- Ash.Resource.Info.relationships(resource),
        relationship.read_action != nil or
          Map.get(relationship, :read_action_arguments, %{}) != %{},
        Ash.Resource.Info.resource?(relationship.destination),
        diagnostic <- relationship_read_warnings(relationship, entries, generated),
        uniq: true,
        do: diagnostic
  end

  defp relationship_read_warnings(relationship, entries, generated) do
    %{destination: destination} = relationship

    case Ash.Actions.Read.Relationships.read_action_for_load(relationship) do
      {:ok, action} ->
        read =
          if action do
            Ash.Resource.Info.action(destination, action)
          else
            Ash.Resource.Info.primary_action(destination, :read)
          end

        case read do
          %{type: :read} = read ->
            relationship_read_input_warnings(relationship, read, entries, generated)

          _ when not is_nil(relationship.read_action) ->
            invalid_relationship_read_action(relationship, entries, generated)

          _ ->
            []
        end

      :error ->
        []
    end
  end

  defp invalid_relationship_read_action(relationship, entries, generated) do
    %{name: name, read_action: action, destination: destination} = relationship
    annotation = Entity.property_anno(relationship, :read_action) || Entity.anno(relationship)
    source = ExpressionDiagnostics.expression_source(annotation, entries, generated)

    if range = option_reference_range(source, "read_action", [Atom.to_string(action)]) do
      [
        diagnostic(
          range,
          :warning,
          "Relationship #{inspect(name)} has no read action #{inspect(action)} on #{inspect(destination)}."
        )
      ]
    else
      []
    end
  end

  defp relationship_read_input_warnings(relationship, read, entries, generated) do
    annotation =
      Entity.property_anno(relationship, :read_action_arguments) || Entity.anno(relationship)

    source = Ash.SparkFile.ExpressionDiagnostics.expression_source(annotation, entries, generated)

    with %{relationship_read_inputs: locations} when map_size(locations) > 0 <- source do
      arguments =
        Map.new(for argument <- read.arguments, argument.public?, do: {argument.name, argument})

      skip = List.wrap(read.skip_unknown_inputs)
      query = %Ash.Query{resource: relationship.destination, action: read}

      for {key, value} <- Map.get(relationship, :read_action_arguments, %{}),
          is_atom(key),
          {range, message} <-
            read_input_warnings(key, value, Map.get(arguments, key), locations, skip, query) do
        diagnostic(token_range(source, range), :warning, message)
      end
    else
      _ -> []
    end
  end

  defp read_input_warnings(key, _value, nil, locations, skip, query) do
    token = Map.get(locations, Atom.to_string(key), locations[:constant])

    if token && :* not in skip && key not in skip do
      [
        {token,
         "Unknown argument #{inspect(key)} for read action #{inspect(query.action.name)} on #{inspect(query.resource)}."}
      ]
    else
      []
    end
  end

  defp read_input_warnings(key, value, argument, locations, _skip, query) do
    token = Map.get(locations, {:value, Atom.to_string(key)}, locations[:constant])

    if token && Ash.Type.Helpers.static_input?(argument.type, argument.constraints) do
      checked = Ash.Query.set_argument(query, key, value)

      reasons =
        case checked.errors do
          [] ->
            if !argument.allow_nil? && is_nil(Ash.Query.get_argument(checked, key)) do
              error =
                Ash.Error.Query.Required.exception(
                  resource: query.resource,
                  field: key,
                  type: :argument
                )

              [Exception.message(error)]
            else
              []
            end

          errors ->
            Enum.map(errors, &Exception.message/1)
        end

      for reason <- reasons do
        {token,
         "Invalid value for argument #{inspect(key)} of read action #{inspect(query.action.name)} on #{inspect(query.resource)}. #{reason}"}
      end
    else
      []
    end
  end

  defp option_reference_range(
         %{name: declaration, option_locations: options} = location,
         option,
         reference
       ) do
    tokens = location.expression_reference_tokens

    case Enum.split_while(options, &(elem(&1, 0) != option)) do
      {_, [{_option, line, column, end_column} | rest]} ->
        before =
          case rest do
            [{_, line, column, _} | _] -> {line, column}
            [] -> nil
          end

        value_tokens = positions_between(tokens, {line, end_column}, before)
        fallback = %{location | line: line, column: column, end_column: end_column}
        reference_token_range(value_tokens, reference, fallback)

      {_, []} when declaration == option ->
        reference_token_range(tokens, reference, location)

      _ ->
        nil
    end
  end

  defp option_reference_range(_location, _option, _reference), do: nil

  defp positions_between(tokens, start, before) do
    Enum.filter(tokens, fn token ->
      position = elem(token, 1)
      position >= start and (is_nil(before) or position < before)
    end)
  end

  defp reference_token_range(tokens, [name], location) do
    Enum.find_value(tokens, location, fn
      {":" <> _ = spelling, position} = token ->
        if Parser.symbol!(spelling, location.file, position) == {:symbol, name},
          do: token_range(location, token)

      {^name, _} = token ->
        token_range(location, token)

      _ ->
        nil
    end)
  end

  # The first reference in a tagged upsert tuple is the mode, which can share
  # its spelling with the misspelled field.
  defp reference_token_range([_mode | tokens], [mode, field], location)
       when mode in ["replace", "replace_all_except"],
       do: reference_token_range(tokens, [field], location)

  defp reference_token_range(tokens, ["indexed_hop", hop, index], location) do
    case Integer.parse(index) do
      {index, ""} ->
        reference_token_range(Enum.slice(tokens, index, 1), [hop], location)

      _ ->
        location
    end
  end

  defp reference_token_range(tokens, ["tuple_index", index], location) do
    with {index, ""} <- Integer.parse(index),
         {_, _} = token <- Enum.at(tokens, index) do
      token_range(location, token)
    else
      _ -> location
    end
  end

  defp reference_token_range([{_, _} = token | _], :first_reference, location),
    do: token_range(location, token)

  defp reference_token_range(_tokens, _reference, location), do: location

  defp signal_mapping_range(
         %{signal_mapping_tokens: tokens} = location,
         {_, [option, index, side]}
       ) do
    with {index, ""} <- Integer.parse(index),
         side when not is_nil(side) <- mapping_side(side),
         {_, _} = token <- get_in(tokens, [option, index, side]) do
      token_range(location, token)
    else
      _ -> location
    end
  end

  defp signal_mapping_range(location, {["actions", _, _, "emit", _], [option]})
       when option in ["fields", "values", "where"],
       do: signal_option_range(location, option)

  defp signal_mapping_range(location, {["signals_in", "from", _, "on", _], [option]}),
    do: signal_option_range(listener_option_location(location, option), option)

  defp signal_mapping_range(location, {["signals_in", "from", _, "on", _], [option, "value"]}) do
    option_location = listener_option_location(location, option)

    option_reference_range(option_location, option, :first_reference) ||
      listener_implicit_range(location, option)
  end

  defp signal_mapping_range(location, _path), do: location

  defp listener_implicit_range(
         %{name: "on", argument_tokens: [_, token | _]} = location,
         option
       )
       when option in ["action", "argument", "name"],
       do: token_range(location, token)

  defp listener_implicit_range(location, _option), do: location

  defp listener_option_location(location, option),
    do: get_in(location || %{}, [:signal_option_setters, option]) || location

  defp signal_option_range(%{option_locations: options} = location, option) do
    case List.keyfind(options, option, 0) do
      {^option, line, column, end_column} ->
        token_range(location, {line, column, end_column})

      nil ->
        location
    end
  end

  defp signal_option_range(location, _option), do: location

  defp mapping_side("key"), do: :key
  defp mapping_side("value"), do: :value
  defp mapping_side("previous_argument"), do: :previous_argument
  defp mapping_side(_side), do: nil

  defp location_at(locations, line) do
    with %{location: location, entries: entries} <-
           Enum.find(locations, &contains_line?(&1.location, line)) do
      Enum.find(entries, &contains_line?(&1, line)) || location
    end
  end

  defp managed_relationship_range(
         %{managed_relationship_tokens: %{call: call} = tokens} = location,
         message
       ) do
    case String.split(message, "\n", parts: 3) do
      ["** (Spark.Error.DslError) [" <> _, path | _] ->
        # Spark renders the verifier path in warnings. The generated line
        # identifies the originating change, even when a pipeline supplied it.
        case Regex.run(
               ~r/ -> change -> manage_relationship(?: -> (argument|relationship|option)(?: -> (.+?))?)? +defined in /,
               path,
               capture: :all_but_first
             ) do
          ["argument"] -> token_range(location, tokens.argument)
          ["relationship"] -> token_range(location, tokens.relationship)
          ["option", key] -> token_range(location, Map.get(tokens, {:option, key}, call))
          [] -> token_range(location, call)
          nil -> location
        end

      _ ->
        location
    end
  end

  defp managed_relationship_range(location, _message), do: location

  defp token_range(location, {line, column, end_column}),
    do: %{location | line: line, column: column, end_column: end_column}

  defp token_range(location, {token, {line, column}}) do
    %{location | line: line, column: column, end_column: column + Parser.utf16_length(token)}
  end

  defp contains_line?(location, line), do: line >= location.first && line <= location.last

  defp diagnostic(location, severity, message) do
    location
    |> Map.take([:file, :line, :column, :end_column])
    |> Map.merge(%{severity: severity, message: message})
  end

  defp line({line, _column}), do: line
  defp line(line), do: line || 1

  defp reactor_return_range(
         %Spark.Error.DslError{path: [:reactor], message: "Return value " <> _},
         %{definition: "reactor", entries: entries},
         _line
       ) do
    entries
    |> Enum.find(&match?(%{name: "return", parent: {:defmodule, _}}, &1))
    |> first_argument_range()
  end

  defp reactor_return_range(
         %Spark.Error.DslError{path: [:reactor, :transaction, name, :return, target]},
         %{definition: "reactor", entries: entries},
         line
       ) do
    entries
    |> Enum.filter(&(&1.name == "transaction" and &1.declaration_name == name))
    |> matching_reactor_declaration(line)
    |> case do
      nil ->
        nil

      declaration ->
        context = %{entries: Enum.group_by(entries, & &1.parent)}
        nested_return_range(declaration, context, target) || first_argument_range(declaration)
    end
  end

  defp reactor_return_range(_error, _owner, _line), do: nil

  defp matching_reactor_declaration([entry], _line), do: entry
  defp matching_reactor_declaration(_entries, nil), do: nil

  defp matching_reactor_declaration(entries, line) do
    entries
    |> Enum.filter(&contains_line?(&1, line))
    |> Enum.max_by(& &1.first, fn -> nil end)
  end

  defp reactor_plan_ranges(
         %PlanError{step: %Reactor.Step{name: step, arguments: arguments}, message: message},
         line,
         locations
       ) do
    missing =
      Enum.find_value(arguments, fn
        %{source: %Reactor.Template.Result{name: name}} when is_atom(name) ->
          if String.contains?(message, "step named `#{inspect(name)}` which cannot be found"),
            do: Atom.to_string(name)

        _ ->
          nil
      end)

    candidates =
      for name <- List.wrap(missing),
          %{definition: "reactor", entries: entries} = owner <- locations,
          range <- reactor_reference_ranges(entries, step, "result", name),
          do: {owner, range}

    case Enum.filter(candidates, fn {owner, _} -> contains_line?(owner.location, line) end) do
      [{owner, range}] ->
        {owner.module, [range]}

      _ ->
        case candidates do
          [{owner, range}] -> {owner.module, [range]}
          _ -> {nil, []}
        end
    end
  end

  defp reactor_plan_ranges(
         %PlanError{
           message: "Reactor contains cyclic dependencies.",
           reactor: %{id: id},
           graph: graph
         },
         line,
         locations
       ) do
    with %{module: module, entries: entries} <- reactor_plan_owner(id, line, locations),
         scope when not is_nil(scope) <- reactor_plan_scope(id, entries, line) do
      ranges =
        for [_, _ | _] = component <- Multigraph.strong_components(graph),
            members = MapSet.new(component, & &1.ref),
            from <- component,
            edge <- Multigraph.out_edges(graph, from),
            MapSet.member?(members, edge.v2.ref),
            range <- reactor_cycle_ranges(edge, entries, scope),
            uniq: true,
            do: range

      {module, ranges}
    else
      _ -> {nil, []}
    end
  end

  defp reactor_plan_ranges(_error, _line, _locations), do: {nil, []}

  defp reactor_plan_owner(id, _line, locations) when is_atom(id),
    do: Enum.find(locations, &(&1.definition == "reactor" and &1.module == inspect(id)))

  defp reactor_plan_owner({Ash.Reactor.TransactionStep, _name}, line, locations)
       when is_integer(line) do
    Enum.find(locations, &(&1.definition == "reactor" and contains_line?(&1.location, line)))
  end

  defp reactor_plan_owner(_id, _line, _locations), do: nil

  defp reactor_plan_scope(id, entries, _line) when is_atom(id), do: reactor_root_scope(entries)

  defp reactor_plan_scope({Ash.Reactor.TransactionStep, name}, entries, line) do
    entries
    |> Enum.filter(&(&1.name == "transaction" and &1.declaration_name == name))
    |> matching_reactor_declaration(line)
    |> case do
      nil -> nil
      declaration -> declaration.scope
    end
  end

  defp reactor_cycle_ranges(
         %{v1: %{name: source}, v2: %{name: target}, label: label},
         entries,
         scope
       )
       when is_atom(source) do
    declarations = Enum.filter(entries, &(&1.parent == scope))

    case label do
      {:argument, _, :for, ^target} ->
        reactor_step_declarations(declarations, target)
        |> reactor_ranges_in(entries, "result", Atom.to_string(source))

      {:nested_dependency, step, _, :for, ^target} ->
        nested_cycle_ranges(declarations, entries, target, step, "result", source)

      {:nested_element_dependency, step, _, ^source, :for, ^target} ->
        nested_cycle_ranges(declarations, entries, target, step, "element", source)

      _ ->
        []
    end
  end

  defp reactor_cycle_ranges(_edge, _entries, _scope), do: []

  defp nested_cycle_ranges(declarations, entries, container, step, kind, source) do
    for parent <- reactor_step_declarations(declarations, container),
        candidate <- reactor_step_declarations(entries, step),
        parent.first < candidate.first and contains_line?(parent, candidate.first),
        range <- reactor_ranges_in([candidate], entries, kind, Atom.to_string(source)),
        do: range
  end

  # Reactor 1.0 can wrap a map verifier's bare DslError in a CaseClauseError.
  # Keep the mapped diagnostic when the wrapper contains the same warning.
  defp translate_map_warnings(diagnostics, reactor_diagnostics) do
    Enum.reject(diagnostics, fn diagnostic ->
      String.starts_with?(diagnostic.message, "Exception while verifying `") and
        String.contains?(diagnostic.message, "** (CaseClauseError)") and
        Enum.any?(reactor_diagnostics, fn located ->
          located.file == diagnostic.file and
            String.contains?(diagnostic.message, located.message)
        end)
    end)
  end

  defp reactor_locations(locations) do
    owners = Map.new(locations, &{&1.module, &1})

    for %{definition: "reactor"} = reactor <- locations do
      root = {:defmodule, reactor.location.first}

      inherited =
        for name <- reactor.reactor_fragments,
            %{definition: "fragment", entries: entries} <- List.wrap(owners[name]),
            entry <- entries do
          case entry do
            %{parent: {:defmodule, _}} -> %{entry | parent: root}
            _ -> entry
          end
        end

      %{reactor | entries: reactor.entries ++ inherited}
    end
  end

  defp extension_diagnostics(locations, generated_file) do
    entries = Map.new(Enum.flat_map(locations, & &1.entries), &{&1.first, &1})

    for %{expression_scope: {:resource, resource, _, _}} <- locations,
        extension <- Spark.Dsl.Extension.get_persisted(resource, :spark_extensions, []),
        function_exported?(extension, :spark_file_diagnostics, 3),
        diagnostic <- extension.spark_file_diagnostics(resource, entries, generated_file),
        uniq: true,
        do: diagnostic
  end

  defp reactor_scope_diagnostics(modules, locations) do
    reactors = Map.new(modules, fn {module, _binary} -> {inspect(module), module} end)

    for %{entries: entries, module: name} <- reactor_locations(locations),
        module = Map.get(reactors, name),
        function_exported?(module, :reactor, 0),
        reactor = module.reactor(),
        diagnostic <- reactor_step_diagnostics(reactor, entries),
        uniq: true,
        do: diagnostic
  end

  defp reactor_step_diagnostics(reactor, entries) do
    context = %{
      entries: Enum.group_by(entries, & &1.parent),
      inputs: MapSet.new(reactor.inputs, & &1.name),
      dynamic_inputs?: false,
      results: MapSet.new(Map.keys(reactor.intermediate_results)),
      maps: MapSet.new()
    }

    reactor_step_diagnostics(
      Multigraph.vertices(reactor.plan),
      reactor_root_scope(entries),
      context,
      :root
    )
  end

  defp reactor_root_scope(entries) do
    Enum.find_value(entries, fn
      %{parent: {:defmodule, _} = scope} -> scope
      _ -> nil
    end)
  end

  defp reactor_step_diagnostics(steps, scope, context, level) do
    results = for %Reactor.Step{name: name} <- steps, into: context.results, do: name

    maps =
      for %Reactor.Step{name: name, impl: {Reactor.Step.Map, _}} <- steps,
          into: context.maps,
          do: name

    context = %{context | results: results, maps: maps}
    declarations = Map.get(context.entries, scope, [])

    for %Reactor.Step{} = step <- steps,
        [declaration] <- [reactor_step_declarations(declarations, step.name)],
        diagnostic <-
          step_reference_diagnostics(step, declaration, context, level) ++
            nested_reactor_diagnostics(step, declaration, context),
        do: diagnostic
  end

  # Ash action builders resolve each inputs map with a generated Reactor step.
  defp reactor_step_declarations(entries, {:__input__, action, keys}) when is_list(keys),
    do: reactor_step_declarations(entries, action)

  defp reactor_step_declarations(entries, name) do
    Enum.filter(entries, &(&1.declaration_name == name and &1.name not in ["input", "return"]))
  end

  defp nested_reactor_diagnostics(
         %{name: name, impl: {Reactor.Step.Map, options}},
         declaration,
         context
       ) do
    map_return_diagnostics(name, options, declaration, context) ++
      reactor_step_diagnostics(options[:steps], declaration.scope, context, :nested)
  end

  defp nested_reactor_diagnostics(
         %{name: name, impl: {Reactor.Step.Switch, options}},
         declaration,
         context
       ) do
    branches = Map.get(context.entries, declaration.scope, [])
    matches = branches |> Enum.filter(&(&1.name == "matches?")) |> Enum.sort_by(& &1.first)
    default = Enum.find(branches, &(&1.name == "default"))

    matched_diagnostics =
      if length(matches) == length(options[:matches]) do
        Enum.zip_with(matches, options[:matches], fn branch, {_predicate, steps} ->
          branch_return_diagnostics(name, steps, branch, context) ++
            reactor_step_diagnostics(steps, branch.scope, context, :nested)
        end)
        |> Enum.concat()
      else
        []
      end

    if default,
      do:
        matched_diagnostics ++
          branch_return_diagnostics(name, options[:default], default, context) ++
          reactor_step_diagnostics(options[:default], default.scope, context, :nested),
      else: matched_diagnostics
  end

  defp nested_reactor_diagnostics(
         %{impl: {module, options}, arguments: arguments},
         declaration,
         context
       )
       when module in [Reactor.Step.Group, Reactor.Step.Around] do
    context = %{
      context
      | inputs: MapSet.new(arguments, & &1.name),
        dynamic_inputs?: true,
        results: MapSet.new(),
        maps: MapSet.new()
    }

    reactor_step_diagnostics(options[:steps], declaration.scope, context, :nested)
  end

  defp nested_reactor_diagnostics(
         %{impl: {Ash.Reactor.TransactionStep, options}},
         declaration,
         context
       ) do
    steps = Multigraph.vertices(options[:sub_reactor].plan)
    reactor_step_diagnostics(steps, declaration.scope, context, :nested)
  end

  defp nested_reactor_diagnostics(_step, _declaration, _context), do: []

  defp map_return_diagnostics(name, options, declaration, context) do
    steps = options[:steps]
    target = options[:return]
    range = nested_return_range(declaration, context, target)

    cond do
      not is_nil(range) and not Enum.any?(steps, &(&1.name == target)) ->
        [
          diagnostic(
            range,
            :warning,
            "The name `#{inspect(target)}` does not refer to a direct descendant of the `#{inspect(name)}` step."
          )
        ]

      is_nil(range) and length(steps) > 1 ->
        [
          diagnostic(
            first_argument_range(declaration),
            :warning,
            "You must specify which step to use as the return value when more than one nested step is present in a map."
          )
        ]

      true ->
        []
    end
  end

  defp branch_return_diagnostics(name, steps, declaration, context) do
    with %{arguments: [%{source: %Reactor.Template.Result{name: target}}]} <-
           Enum.find(steps, &match?(%{name: ^name, impl: {Reactor.Step.ReturnArgument, _}}, &1)),
         false <-
           target != name and
             (target in context.results or Enum.any?(steps, &(&1.name == target))),
         range when not is_nil(range) <- nested_return_range(declaration, context, target) do
      [
        diagnostic(
          range,
          :warning,
          "Switch branch returns #{inspect(target)}, which is not declared in this Reactor scope."
        )
      ]
    else
      _ -> []
    end
  end

  defp nested_return_range(declaration, context, target) when is_atom(target) do
    children = Map.get(context.entries, declaration.scope, [])

    case Enum.find(children, &(&1.name == "return")) do
      nil ->
        range = option_reference_range(declaration, "return", [Atom.to_string(target)])
        if range != option_reference_range(declaration, "return", []), do: range

      %{declaration_name: nil} ->
        nil

      child ->
        first_argument_range(child)
    end
  end

  defp nested_return_range(_declaration, _context, _target), do: nil

  defp step_reference_diagnostics(step, declaration, context, level) do
    sources = [declaration | Map.get(context.entries, declaration.scope, [])]

    for argument <- step.arguments,
        {kind, reference, severity, message} <-
          List.wrap(unknown_reactor_reference(argument, context, level)),
        source <- sources,
        {^kind, token} <- source.reactor_reference_tokens,
        range = reference_token_range([token], [reference], source),
        range != source,
        do:
          diagnostic(range, severity, "Step #{inspect(declaration.declaration_name)} #{message}")
  end

  defp unknown_reactor_reference(
         %{name: argument, source: %Reactor.Template.Input{name: input}},
         context,
         _level
       )
       when argument != :_ and is_atom(input) do
    if input not in context.inputs do
      if context.dynamic_inputs? do
        {"input", Atom.to_string(input), :warning,
         "references input #{inspect(input)}, which is not declared as an argument of the enclosing Reactor step."}
      else
        {"input", Atom.to_string(input), :error,
         "references unknown Reactor input #{inspect(input)}."}
      end
    end
  end

  defp unknown_reactor_reference(
         %{source: %Reactor.Template.Result{name: result}},
         context,
         :nested
       )
       when is_atom(result) do
    if result not in context.results do
      {"result", Atom.to_string(result), :warning,
       "references the result of #{inspect(result)}, which is not declared in this Reactor scope."}
    end
  end

  defp unknown_reactor_reference(
         %{name: argument, source: %Reactor.Template.Element{name: map}},
         context,
         :nested
       )
       when argument != :_ and is_atom(map) do
    if map not in context.maps do
      {"element", Atom.to_string(map), :warning,
       "references an element of #{inspect(map)}, which is not a map in this Reactor scope."}
    end
  end

  defp unknown_reactor_reference(_argument, _context, _level), do: nil

  defp reactor_reference_ranges(entries, step, kind, name) do
    declarations = Enum.filter(entries, &match?({:defmodule, _}, &1.parent))
    reactor_ranges_in(reactor_step_declarations(declarations, step), entries, kind, name)
  end

  defp reactor_ranges_in(declarations, entries, kind, name) do
    for declaration <- declarations,
        entry <- entries,
        entry.reactor_reference_tokens != [],
        contains_line?(declaration, entry.first),
        tokens = for({^kind, token} <- entry.reactor_reference_tokens, do: token),
        range = reference_token_range(tokens, [name], entry),
        range != entry,
        uniq: true,
        do: range
  end

  defp reactor_warning_range(entries, ["reactor", kind, name]) when kind in ["step", "recurse"] do
    kind = if kind == "step", do: :compose, else: :recurse

    case for %{reactor_step: %{name: step_name, kind: ^kind}} = step <- entries,
             is_atom(step_name) and Atom.to_string(step_name) == name,
             do: step do
      [step] -> first_argument_range(step)
      _ -> nil
    end
  end

  defp reactor_warning_range(_entries, _path), do: nil

  defp reactor_compile_range(
         %ComposeError{inner_reactor: target, arguments: arguments} = error,
         %{entries: entries},
         generated
       )
       when is_list(arguments) do
    case Reactor.Builder.Compose.verify_arguments(target, arguments) do
      {:error, {:extra_args, _inputs, extra}} ->
        Enum.find_value(arguments, fn
          %{name: name} = argument ->
            if name in extra do
              entries
              |> reactor_argument_location(argument, generated)
              |> first_argument_range()
            end

          _ ->
            nil
        end) || reactor_step_range(entries, error, generated)

      {:error, {:missing_args, _inputs, _missing}} ->
        reactor_step_range(entries, error, generated)

      _ ->
        nil
    end
  end

  defp reactor_compile_range(_error, _owner, _generated), do: nil

  defp reactor_step_range(entries, error, generated) do
    targets =
      for %{reactor_step: %{target: target, kind: kind}} = step <- entries,
          target == error.inner_reactor,
          kind == reactor_step_kind(error.message),
          do: step

    argument =
      Enum.find_value(error.arguments, &reactor_argument_location(entries, &1, generated))

    annotated_step =
      if argument,
        do: Enum.find(targets, &contains_line?(&1, argument.first))

    step = annotated_step || reactor_step_from_build(targets, error)
    first_argument_range(step)
  end

  defp reactor_step_kind("Composition contains " <> _), do: :compose
  defp reactor_step_kind("Recursion contains " <> _), do: :recurse
  defp reactor_step_kind(_), do: nil

  defp reactor_step_from_build([step], _error), do: step

  defp reactor_step_from_build(steps, %{arguments: [], outer_reactor: %{steps: built_steps}}) do
    candidates = Enum.reject(steps, & &1.reactor_step.has_arguments?)

    # Native Reactor builds siblings in declaration order. A partial nested
    # Reactor can reuse names from other containers, so compare one scope only.
    case Enum.uniq_by(candidates, & &1.reactor_step.parent) do
      [_scope] ->
        built_names = MapSet.new(built_steps, & &1.name)

        candidates
        |> Enum.reject(&MapSet.member?(built_names, &1.reactor_step.name))
        |> Enum.min_by(& &1.first, fn -> nil end)

      _ ->
        nil
    end
  end

  defp reactor_step_from_build(_steps, _error), do: nil

  defp reactor_argument_location(entries, %Reactor.Dsl.Argument{} = argument, generated) do
    with annotation when not is_nil(annotation) <- Entity.anno(argument),
         line when not is_nil(line) <- annotation_line(annotation, generated) do
      Enum.find(entries, &(&1.name == "argument" and contains_line?(&1, line)))
    end
  end

  defp reactor_argument_location(_entries, _argument, _generated), do: nil

  defp first_argument_range(%{argument_tokens: [{_, _} = token | _]} = location),
    do: token_range(location, token)

  defp first_argument_range(location), do: location

  defp relationship_compile_range(
         %Spark.Error.DslError{
           path: [:relationships, kind, name],
           message:
             "invalid map in :read_action_arguments option: invalid value for map key: expected atom, got: " <>
               key
         },
         %{entries: entries}
       ) do
    with %{scope: scope} = relationship <-
           Enum.find(entries, &(&1.name == Atom.to_string(kind) and &1.declaration_name == name)) do
      setter = Enum.find(entries, &(&1.name == "read_action_arguments" and &1.parent == scope))
      entry = setter || relationship

      invalid_key = {:invalid_key, String.trim(key)}

      case entry.relationship_read_inputs do
        %{^invalid_key => {line, column, end_column}} ->
          %{entry | line: line, column: column, end_column: end_column}

        %{constant: token} ->
          token_range(entry, token)

        _ ->
          nil
      end
    end
  end

  defp relationship_compile_range(%ArgumentError{message: message}, %{entries: entries}) do
    with [source, association] <-
           Regex.run(
             ~r/\Aschema does not have the field (:\S+) used by association (:\S+), please set the :references option accordingly\z/,
             message,
             capture: :all_but_first
           ),
         relationship when not is_nil(relationship) <-
           Enum.find(entries, &association_declaration?(&1, association)) do
      {:symbol, name} =
        Parser.symbol!(source, relationship.file, {relationship.line, relationship.column})

      location =
        Enum.find(entries, relationship, fn entry ->
          entry.name == "source_attribute" && contains_line?(relationship, entry.first)
        end)

      relationship_option_range(location, ["relationships", association, "source_attribute", name])
    end
  end

  defp relationship_compile_range(_error, _owner), do: nil

  defp association_declaration?(
         %{name: kind, argument_tokens: [{token, position} | _], file: file},
         association
       )
       when kind in ~w(belongs_to has_one has_many many_to_many) do
    {:symbol, expected} = Parser.symbol!(association, file, position)

    case token do
      ":" <> _ -> Parser.symbol!(token, file, position) == {:symbol, expected}
      ^expected -> true
      _ -> false
    end
  end

  defp association_declaration?(_entry, _association), do: false

  defp native_constraint_error_range(
         %Spark.Error.DslError{message: message},
         %{
           constraint_locations: locations,
           constraint_value_ranges: ranges,
           constraint_values: values
         } = location,
         constraint_errors
       )
       when is_binary(message) do
    paths =
      constraint_errors
      |> Enum.filter(fn {_, _, reported} -> wrapped_constraint_error?(message, reported) end)
      |> Enum.map(fn {path, value, _} -> {Enum.map(path, &Atom.to_string/1), value} end)
      |> Enum.uniq()

    matches =
      for {key, parents, line, column, _} = entry <- locations,
          path = Enum.map(parents, &elem(&1, 0)) ++ [key],
          {:ok, value} <- [Map.fetch(values, entry)],
          Enum.any?(paths, fn {keys, actual} ->
            value === actual and path == keys
          end),
          {range, members} <- List.wrap(ranges[{line, column}]),
          do: native_constraint_member_range(message, value, range, members)

    case Enum.uniq(matches) do
      [{line, column, end_column}] ->
        %{location | line: line, column: column, end_column: end_column}

      _ ->
        nil
    end
  end

  defp native_constraint_error_range(_error, _location, _constraint_errors), do: nil

  defp native_constraint_member_range(message, values, range, members)
       when is_list(values) and members != [] do
    # Spark.Options retains the parent option in ValidationError.key and
    # includes the failing list index in its explanation.
    case Regex.scan(~r/invalid (?:value for )?list element at position ([0-9]+)/, message,
           capture: :all_but_first
         )
         |> Enum.uniq() do
      [[index]] -> Enum.at(members, String.to_integer(index), range)
      _ -> range
    end
  end

  defp native_constraint_member_range(_message, _values, range, _members), do: range

  defp wrapped_constraint_error?(message, message), do: true

  # Ash.Type.init/2 formats errors as they cross each NewType boundary.
  defp wrapped_constraint_error?(message, reported)
       when is_binary(reported) and byte_size(reported) < byte_size(message),
       do: wrapped_constraint_error?(message, Exception.format(:error, reported))

  defp wrapped_constraint_error?(_message, _reported), do: false

  defp native_list_error_range(%Spark.Error.DslError{message: message}, location, owner) do
    with [key, ":" <> _ = spelling] <-
           Regex.run(
             ~r/invalid list in :([\w!?]+) option: invalid value for list element at position \d+: expected one of .*?, got: (:[^\r\n]+)/,
             message,
             capture: :all_but_first
           ),
         {:symbol, name} <-
           Parser.symbol!(spelling, location.file, {location.line, location.column}) do
      entries = if owner, do: owner.entries, else: []
      setter = Enum.find(entries, &(&1.name == key and &1.parent == location.scope))

      constrained =
        Enum.find(entries, location, &(&1.name == "constraints" and &1.parent == location.scope))

      constraint_list_error_range(constrained, key, name) ||
        option_reference_range(setter || location, key, [name])
    end
  rescue
    Ash.SparkFile.Parser.Error -> nil
  end

  defp native_list_error_range(_error, _location, _owner), do: nil

  defp constraint_list_error_range(location, key, name) do
    options = location.constraint_locations

    options
    |> Enum.sort_by(fn {_, _, line, column, _} -> {line, column} end)
    |> Enum.find_value(fn
      {^key, path, line, column, end_column} ->
        boundary =
          options
          |> Enum.filter(fn {_, parents, next_line, next_column, _} ->
            {next_line, next_column} > {line, column} and length(parents) <= length(path)
          end)
          |> Enum.map(fn {_, _, next_line, next_column, _} -> {next_line, next_column} end)
          |> Enum.min(fn -> nil end)

        value_tokens =
          positions_between(location.expression_reference_tokens, {line, end_column}, boundary)

        case reference_token_range(value_tokens, [name], location) do
          ^location -> nil
          range -> range
        end

      _ ->
        nil
    end)
  end

  defp exception_range(
         %Spark.Error.DslError{path: [:actions, :pagination], message: message},
         %{name: "pagination", pagination_option_ranges: ranges} = location
       )
       when is_binary(message) do
    with [key] <-
           Regex.run(~r/invalid value for :([\w!?]+) option:/, message, capture: :all_but_first),
         {:ok, range} <- Map.fetch(ranges, key) do
      token_range(location, range)
    else
      _ -> location
    end
  end

  defp exception_range(
         %Spark.Error.DslError{path: [:actions, _, _, :pipe_through, name]},
         %{pipeline_reference_tokens: tokens} = location
       ) do
    case List.keyfind(tokens, Atom.to_string(name), 0) do
      {_name, token} -> token_range(location, token)
      nil -> location
    end
  end

  defp exception_range(%Spark.Error.DslError{path: [:interfaces | _], message: message}, location)
       when is_binary(message) do
    case Regex.run(
           ~r/refers to a non-existent (action|calculation|identity) ([^\r\n]+)\z/,
           message,
           capture: :all_but_first
         ) do
      ["identity", name] ->
        option_reference_range(location, "get_by_identity", [name]) || location

      [option, name] ->
        option_reference_range(location, option, [name]) ||
          reference_token_range(positional_reference_tokens(location, 0), [name], location)

      nil ->
        location
    end
  end

  defp exception_range(%Spark.Error.DslError{path: path}, location) do
    location
    |> action_input_range(Enum.map(path, &to_string/1))
    |> period_attribute_range(path)
  end

  defp exception_range(_error, location), do: location

  defp period_attribute_range(%{argument_tokens: [_, {_, _} = type | _]} = location, [
         :attributes,
         _name,
         :type
       ]),
       do: token_range(location, type)

  defp period_attribute_range(location, [:attributes, _name, :allow_nil?]),
    do: option_reference_range(location, "allow_nil?", ["true"]) || location

  defp period_attribute_range(%{constraint_locations: locations} = location, [
         :attributes,
         _name,
         :constraints | path
       ]) do
    path = Enum.map(path, &Atom.to_string/1)

    Enum.find_value(locations, fn {key, parents, line, column, end_column} ->
      if Enum.map(parents, &elem(&1, 0)) ++ [key] == path,
        do: %{location | line: line, column: column, end_column: end_column}
    end) || option_reference_range(location, "constraints", []) || location
  end

  defp period_attribute_range(location, _path), do: location

  defp exception_line(%Spark.Error.DslError{location: annotation}, generated)
       when not is_nil(annotation) do
    annotation_line(annotation, generated)
  end

  defp exception_line(%{file: file, line: line}, generated) when not is_nil(file) do
    if Path.expand(to_string(file)) == generated, do: line
  end

  defp exception_line(_error, _generated), do: nil

  defp annotation_line(annotation, generated) do
    case :erl_anno.file(annotation) do
      :undefined -> nil
      file -> if Path.expand(to_string(file)) == generated, do: :erl_anno.line(annotation)
    end
  end

  defp stack_line(stacktrace, generated) do
    Enum.find_value(stacktrace, fn {_, _, _, location} ->
      file = location[:file]
      if file && Path.expand(to_string(file)) == generated, do: location[:line]
    end)
  end
end
