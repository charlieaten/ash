# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Signals do
  @moduledoc false

  alias Ash.SparkFile.{Aliases, Declarations, Parser}

  @phase_schema Ash.Signals.Signal.schema()[:phase]
  @default_phase @phase_schema[:default]
  @phases Enum.map(elem(@phase_schema[:type], 1), &Atom.to_string/1)

  def catalog(declarations) do
    Enum.reduce(declarations, %{}, fn
      %{name: "signals", arguments: [name]} = node, catalog when is_binary(name) ->
        Map.put(catalog, {:module, canonical_name(name)}, node)

      %{name: "fragment", arguments: [name, "for", "signals"]} = node, catalog
      when is_binary(name) ->
        Map.put(catalog, {:fragment, canonical_name(name)}, node)

      _, catalog ->
        catalog
    end)
  end

  def module_names(catalog) do
    source = for {{:module, name}, _} <- catalog, do: name
    compiled = Enum.map(Ash.Signals.Registry.signal_modules(), &inspect/1)
    Enum.sort(Enum.uniq(source ++ compiled))
  end

  def names(reference, catalog) do
    {signals, _complete?} = lookup(reference, :module, catalog, MapSet.new())
    signals |> Map.keys() |> Enum.sort()
  end

  def argument_names(reference, signal, catalog) do
    {signals, _complete?} = lookup(reference, :module, catalog, MapSet.new())
    signals |> get_in([reference_name(signal), :arguments]) |> List.wrap() |> Enum.sort()
  end

  def listener_field_names(reference, signal, catalog) do
    {signals, _complete?} = lookup(reference, :module, catalog, MapSet.new())

    case Map.fetch(signals, reference_name(signal)) do
      {:ok, %{arguments: fields}} -> Enum.sort(Enum.uniq(["signal_id" | fields]))
      :error -> []
    end
  end

  def phases(reference, signal, catalog) do
    {signals, _complete?} = lookup(reference, :module, catalog, MapSet.new())

    case get_in(signals, [reference_name(signal), :phase]) do
      nil -> @phases
      phase -> [phase]
    end
  end

  def generated_type_owners(declarations) do
    Map.new(generated_types(declarations), fn {type, module, _signal, _node} -> {type, module} end)
  end

  def generated_types(declarations) do
    catalog = catalog(declarations)

    for {{:module, module}, _} <- catalog,
        {signals, _complete?} = lookup(module, :module, catalog, MapSet.new()),
        {signal, metadata} <- signals,
        type = module <> "." <> Macro.camelize(signal),
        Parser.module_name?(type) do
      {type, module, signal, metadata[:node]}
    end
  end

  def source_locations(%{children: nodes}), do: section_locations(nodes || [])

  defp section_locations(nodes) do
    Enum.flat_map(nodes, fn
      %{name: "dsl", children: children} ->
        section_locations(children || [])

      %{name: "actions", children: actions} ->
        for %{name: type, arguments: [action | _], children: children} <- actions || [],
            action = reference_name(action),
            %{name: "emit", arguments: [_, signal | _]} = emit <- children || [],
            signal = reference_name(signal) do
          {["actions", type, action, "emit", signal], mapping_source_location(emit)}
        end

      %{name: "signals_in", children: sources} ->
        for %{name: "from", arguments: [module | _], children: listeners} <- sources || [],
            module = canonical_name(reference_name(module)),
            %{name: "on", arguments: [_, name | _]} = listener <- listeners || [],
            name = reference_name(name) do
          {["signals_in", "from", module, "on", name], mapping_source_location(listener)}
        end

      _ ->
        []
    end)
  end

  defp source_location(node), do: Map.take(node, [:file, :line, :column, :end_column])

  defp mapping_source_location(node),
    do: Map.put(source_location(node), :signal_mapping_tokens, node.signal_mapping_tokens)

  def diagnostics(node, entities, catalog) do
    case Enum.uniq_by(entities, & &1.target) do
      [%{target: Ash.Resource.Actions.Emit}] ->
        case node.arguments do
          [module, signal | _] -> reference_diagnostics(module, signal, node, 1, catalog, true)
          _ -> []
        end

      [%{target: Ash.Resource.SignalSource}] ->
        case node.arguments do
          [module | _] ->
            Enum.flat_map(node.children || [], fn
              %{name: "on", arguments: [signal | _]} = listener ->
                reference_diagnostics(module, signal, listener, 0, catalog, false)

              _ ->
                []
            end)

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp reference_diagnostics(module, signal, node, index, catalog, emit?) do
    with module when is_binary(module) <- reference_name(module),
         signal when is_binary(signal) <- reference_name(signal),
         {signals, true} <- lookup(module, :module, catalog, MapSet.new()) do
      case Map.fetch(signals, signal) do
        {:ok, %{phase: expected}} when emit? and is_binary(expected) ->
          check_phase(node, signal, expected)

        {:ok, _} ->
          []

        :error ->
          location = Enum.at(node.argument_tokens, index)
          message = "Unknown signal '#{signal}' in '#{canonical_name(module)}'"
          [diagnostic(node, location, message)]
      end
    else
      _ -> []
    end
  end

  defp check_phase(node, signal, expected) do
    case phase_option(node) do
      {phase, location} when is_binary(phase) and phase != expected ->
        [
          diagnostic(
            node,
            location,
            "Signal :#{signal} requires phase: :#{expected}, got: :#{phase}."
          )
        ]

      _ ->
        []
    end
  end

  defp phase_option(node) do
    case Enum.find(node.children || [], &(&1.name == "phase")) do
      %{arguments: [phase], argument_tokens: [token]} ->
        {valid_phase(phase), token}

      nil ->
        inline_phase(node)

      _ ->
        {nil, nil}
    end
  end

  defp inline_phase(node) do
    options =
      case List.last(node.arguments) do
        list when is_list(list) -> list
        _ -> node.arguments
      end

    case Enum.find(
           options,
           &match?(
             {:option, key, _} when key in ["phase", {:symbol, "phase"}, {:string, "phase"}],
             &1
           )
         ) do
      {:option, _, value} ->
        phase = valid_phase(value)

        token =
          with {_, line, column, _} <- Enum.find(node.option_locations, &(elem(&1, 0) == "phase")) do
            Enum.find(node.expression_reference_tokens, fn {text, position} ->
              position > {line, column} && text in [phase, ":" <> to_string(phase)]
            end)
          end

        {phase, token}

      nil ->
        {Atom.to_string(@default_phase), nil}
    end
  end

  defp valid_phase(value) do
    phase = reference_name(value)
    if phase in @phases, do: phase
  end

  defp diagnostic(node, {token, {line, column}}, message) do
    %{
      file: node.file,
      line: line,
      column: column,
      end_column: column + Parser.utf16_length(token),
      severity: :error,
      message: message
    }
  end

  defp diagnostic(node, nil, message),
    do: Map.merge(source_location(node), %{severity: :error, message: message})

  defp lookup(reference, kind, catalog, seen) do
    name = reference |> reference_name() |> canonical_name()
    key = {kind, name}

    cond do
      is_nil(name) or MapSet.member?(seen, key) ->
        {%{}, false}

      node = catalog[key] ->
        attachments = Parser.resource_fragments(node)
        source = {source_signals(node.children), source_complete?(node.children)}
        collect(source, attachments, catalog, MapSet.put(seen, key))

      true ->
        compiled(name, kind, catalog, MapSet.put(seen, key))
    end
  end

  defp source_signals(nodes) do
    Enum.reduce(nodes || [], %{}, fn
      %{name: "dsl", children: children}, signals ->
        Map.merge(signals, source_signals(children))

      %{name: "signals", children: nodes}, signals ->
        Enum.reduce(nodes || [], signals, fn
          %{name: "signal", arguments: [name | _], children: arguments} = node, signals ->
            if name = reference_name(name) do
              fields =
                for %{name: "argument", arguments: [argument | _]} <- arguments || [],
                    field = reference_name(argument),
                    do: field

              {phase, _location} = phase_option(node)
              Map.put(signals, name, %{arguments: fields, phase: phase, node: node})
            else
              signals
            end

          _, signals ->
            signals
        end)

      _, signals ->
        signals
    end)
  end

  # Extensions can add signals during compilation. Partial inventories can
  # offer names, but only a complete inventory can rule out an explicit name.
  defp source_complete?(nodes) do
    Enum.all?(nodes || [], fn
      %{name: "dsl", children: children} ->
        source_complete?(children)

      %{name: "signals", children: signals} when is_list(signals) ->
        Enum.all?(signals, fn
          %{name: "signal", arguments: [name | _]} -> is_binary(reference_name(name))
          _ -> false
        end)

      %{name: "use_options", arguments: arguments, children: children} ->
        Enum.all?(List.flatten(arguments), fn
          {:option, key, value} ->
            key in ["fragments", {:symbol, "fragments"}, {:string, "fragments"}] &&
              fragment_names?(value)

          _ ->
            false
        end) and
          Enum.all?(children || [], fn
            %{name: "fragments", arguments: [value]} -> fragment_names?(value)
            _ -> false
          end)

      _ ->
        false
    end)
  end

  defp fragment_names?(value), do: Enum.all?(List.wrap(value), &Parser.module_name?/1)

  defp collect(initial, attachments, catalog, seen) do
    Enum.reduce(attachments, initial, fn attachment, {signals, complete?} ->
      {inherited, inherited_complete?} = lookup(attachment, :fragment, catalog, seen)
      {Map.merge(signals, inherited), complete? && inherited_complete?}
    end)
  end

  defp compiled(name, :module, _catalog, _seen) do
    with module when not is_nil(module) <- Aliases.compiled_module(name),
         true <- Code.ensure_loaded?(module) && Spark.Dsl.is?(module, Ash.Signals) do
      {compiled_signals(module), true}
    else
      _ -> {%{}, false}
    end
  end

  defp compiled(name, :fragment, catalog, seen) do
    with module when not is_nil(module) <- Aliases.compiled_module(name),
         true <- Declarations.loaded_fragment?(module, Ash.Signals) do
      attachments = Declarations.loaded_fragment_attachments(module, Ash.Signals)
      collect({compiled_signals(module.spark_dsl_config()), true}, attachments, catalog, seen)
    else
      _ -> {%{}, false}
    end
  end

  defp compiled_signals(module) do
    Map.new(Ash.Signals.Info.signals(module), fn signal ->
      {Atom.to_string(signal.name),
       %{
         arguments: Enum.map(signal.arguments, &Atom.to_string(&1.name)),
         phase: Atom.to_string(signal.phase)
       }}
    end)
  end

  defp reference_name({:symbol, name}), do: name
  defp reference_name({:reference, parts}), do: Enum.join(parts, ".")
  defp reference_name(name) when is_binary(name), do: name
  defp reference_name(name) when is_atom(name) and not is_nil(name), do: Atom.to_string(name)
  defp reference_name(_), do: nil

  defp canonical_name("Elixir." <> name), do: name
  defp canonical_name(name), do: name
end
