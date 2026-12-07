# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Hover do
  @moduledoc false

  alias Ash.SparkFile.{Completion, Literal, Parser, Pipelines, Signals}

  alias Ash.SparkFile.Completion.Fields

  @modules ~w(resource domain enum new_type typed_struct signals reactor fragment)

  def item(document, label, sources \\ fn -> [] end, config \\ [])

  def item({source, cursor_end, _cursor}, label, sources, config),
    do: item({source, cursor_end}, label, sources, config)

  def item({source, cursor_end}, label, sources, config)
      when is_integer(cursor_end) and cursor_end > 0 and cursor_end <= byte_size(source) do
    lines = source |> binary_part(0, cursor_end) |> String.split(~r/\r\n|\n|\r/)
    position = {length(lines), Parser.utf16_length(List.last(lines))}

    nodes = Parser.project_declarations([source])
    project = fn -> Parser.project_declarations(sources.()) ++ nodes end
    extensions = Keyword.get(config, :extensions, [])
    bindings = Keyword.get(config, :bindings, %{})

    Enum.find_value(nodes, &find(&1, &1, [], position, label, {project, extensions, bindings}))
  end

  def item(_document, _label, _sources, _config), do: nil

  defp find(node, root, path, position, label, {project, _, _} = context) do
    module_declaration(node, position, label) ||
      pipeline_reference(node, root, position, label, project) ||
      signal_reference(root, path, position, label, context) ||
      entity_declaration(node, root, path, position, label, context) ||
      Enum.find_value(List.wrap(node.children), fn child ->
        find(child, root, [child | path], position, label, context)
      end)
  end

  defp module_declaration(
         %{name: kind, arguments: [module | _], argument_tokens: [token | _]} = node,
         position,
         label
       )
       when kind in @modules and is_binary(module) do
    if at_token?(token, position, label) and Parser.module_name?(module),
      do: suggestion(node, label, "#{kind} #{module}")
  end

  defp module_declaration(_node, _position, _label), do: nil

  defp entity_declaration(
         node,
         root,
         [_ | _] = path,
         position,
         label,
         {project, extensions, bindings}
       ) do
    if Enum.any?(node.argument_tokens, &at_token?(&1, position, label)) do
      project = if Parser.resource_fragments(root) == [], do: [], else: project.()

      root
      |> Completion.declaration_entities(Enum.reverse(path), project, extensions, bindings)
      |> Enum.find_value(fn entity ->
        arguments = entity_arguments(node, entity)

        Enum.find_value(arguments, fn
          {key, {{:symbol, _} = name, token}} ->
            if at_token?(token, position, label) do
              entity_symbol_hover(node, entity, arguments, key, name, label)
            end

          _ ->
            nil
        end)
      end)
    end
  end

  defp entity_declaration(_node, _root, _path, _position, _label, _context), do: nil

  defp entity_symbol_hover(node, entity, arguments, key, name, label) do
    argument_doc = entity.schema[key][:doc]

    if key == :name or key == Map.get(entity, :identifier) do
      detail = "#{node.name} #{Literal.text(name)}#{type_suffix(entity_type(arguments, entity))}"
      hover_item(label, detail, description(node) || schema_description(entity) || argument_doc)
    else
      if is_binary(argument_doc) do
        hover_item(label, "#{node.name} #{key}: #{Literal.text(name)}", argument_doc)
      end
    end
  end

  defp entity_arguments(node, entity) do
    supplied =
      node.arguments
      |> Enum.zip(node.argument_tokens)
      |> Enum.reject(&match?({{:option, _, _}, _}, &1))

    count = length(supplied)
    required = Enum.count(entity.args, &is_atom/1)

    if count in required..length(entity.args) do
      Enum.zip(argument_keys(entity.args, length(entity.args) - count), supplied)
    else
      []
    end
  end

  defp argument_keys(args, omitted) do
    {keys, _omitted} =
      args
      |> Enum.reverse()
      |> Enum.reduce({[], omitted}, fn
        optional, {keys, count} when is_tuple(optional) and count > 0 -> {keys, count - 1}
        optional, {keys, count} when is_tuple(optional) -> {[elem(optional, 1) | keys], count}
        key, {keys, count} -> {[key | keys], count}
      end)

    keys
  end

  defp entity_type(arguments, entity) do
    case Keyword.fetch(arguments, :type) do
      {:ok, {type, _token}} ->
        type

      :error ->
        Keyword.get(Map.get(entity, :auto_set_fields) || [], :type) ||
          entity.schema[:type][:default]
    end
  end

  defp schema_description(%{describe: doc}) when is_binary(doc) and doc != "",
    do: String.trim(doc)

  defp schema_description(_entity), do: nil

  defp signal_reference(
         root,
         [
           %{name: "emit", arguments: [module, signal | _], argument_tokens: [_, token | _]} =
             emit,
           %{name: action} = action_node,
           %{name: "actions"} | _
         ],
         position,
         label,
         {project, _, _} = context
       )
       when action in ["create", "update", "destroy", "action"] do
    signal_hover(module, signal, token, position, label, project) ||
      merge_mapping_hovers(
        mapping_field_hover(
          emit,
          ["fields", "values"],
          :key,
          module,
          signal,
          position,
          label,
          project
        ),
        emitter_field_hover(root, action_node, emit, position, label, context)
      )
  end

  defp signal_reference(
         root,
         [
           %{name: "on", arguments: [signal | _], argument_tokens: [token | _]} = listener,
           %{name: "from", arguments: [module | _]},
           %{name: "signals_in"} | _
         ],
         position,
         label,
         {project, _, _} = context
       ) do
    signal_hover(module, signal, token, position, label, project) ||
      merge_mapping_hovers(
        mapping_field_hover(
          listener,
          ["inputs", "args", "get_by"],
          :value,
          module,
          signal,
          position,
          label,
          project
        ),
        listener_field_hover(root, listener, position, label, context)
      )
  end

  defp signal_reference(_root, _path, _position, _label, _context), do: nil

  defp signal_hover(module, {:symbol, _} = signal, token, position, label, project)
       when is_binary(module) do
    with true <- at_token?(token, position, label),
         %{phase: phase} = reference <-
           Signals.reference(module, signal, Signals.catalog(project.())) do
      detail = "signal #{String.replace_prefix(module, "Elixir.", "")}, #{Literal.text(signal)}"
      {description, arguments} = signal_hover_details(reference)
      phase_doc = if phase, do: "Phase `:" <> phase <> "`"
      payload = if arguments != [], do: Enum.map_join(arguments, "\n", &("- `" <> &1 <> "`"))
      doc = Enum.reject([description, phase_doc, payload], &is_nil/1) |> Enum.join("\n\n")
      hover_item(label, detail, doc)
    else
      _ -> nil
    end
  end

  defp signal_hover(_module, _signal, _token, _position, _label, _project), do: nil

  defp mapping_field_hover(node, options, side, module, signal, position, label, project) do
    with option when is_binary(option) <- mapping_option(node, options, side, position, label),
         reference when not is_nil(reference) <-
           Signals.reference(module, signal, Signals.catalog(project.())),
         name = mapped_field_name(label, node.file, position),
         %{type: type} = field <- signal_field(reference, name, side) do
      detail = "signal field #{Literal.text({:symbol, name})}#{type_suffix(type)}"
      hover_item(label, detail, field_description(field))
    else
      _ -> nil
    end
  end

  defp emitter_field_hover(root, action, emit, position, label, {project, extensions, bindings}) do
    kind =
      cond do
        mapping_option(emit, ["values"], :action_argument, position, label) ->
          :argument

        action.name in ["update", "destroy"] &&
            mapping_option(emit, ["values"], :previous_argument, position, label) ->
          :attribute

        mapping_option(emit, ["fields"], :value, position, label) ->
          if action.name == "action", do: :result_field, else: :attribute

        true ->
          nil
      end

    if kind do
      name = mapped_field_name(label, emit.file, position)

      references =
        Fields.emitter_mapping_references(
          root,
          action,
          kind,
          name,
          project.(),
          extensions,
          bindings
        )

      resource_field_hover(references, name, label)
    end
  end

  defp listener_field_hover(root, listener, position, label, {project, extensions, bindings}) do
    if option = mapping_option(listener, ["inputs", "args", "get_by"], :key, position, label) do
      name = mapped_field_name(label, listener.file, position)

      references =
        Fields.listener_mapping_references(
          root,
          listener,
          option,
          name,
          project.(),
          extensions,
          bindings
        )

      resource_field_hover(references, name, label)
    end
  end

  defp mapping_option(node, options, side, position, label) do
    Enum.find(options, fn option ->
      Enum.any?(Map.get(node.signal_mapping_tokens, option, %{}), fn {_index, entry} ->
        at_token?(Map.get(entry, side), position, label)
      end)
    end)
  end

  defp resource_field_hover([], _name, _label), do: nil

  defp resource_field_hover(references, name, label) do
    symbol = Literal.text({:symbol, name})

    references =
      Enum.map(references, fn {resource, kind, field} ->
        detail = "#{kind} #{symbol}#{type_suffix(Map.get(field, :type))}"
        {resource, detail, field_description(field)}
      end)

    case Enum.uniq(Enum.map(references, fn {_, detail, doc} -> {detail, doc} end)) do
      [{detail, doc}] ->
        hover_item(label, detail, doc)

      _ ->
        details = references |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join("\n")

        doc =
          Enum.map_join(references, "\n\n", fn {resource, detail, doc} ->
            ["**#{resource}**", "`#{detail}`", doc] |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")
          end)

        hover_item(label, details, doc)
    end
  end

  defp merge_mapping_hovers(nil, resource), do: resource
  defp merge_mapping_hovers(signal, nil), do: signal

  defp merge_mapping_hovers(signal, resource) do
    doc = [signal[:documentation], resource[:documentation]] |> Enum.reject(&is_nil/1)
    hover_item(signal.label, signal.detail <> "\n" <> resource.detail, Enum.join(doc, "\n\n"))
  end

  defp mapped_field_name(":" <> _ = token, file, position) do
    {:symbol, name} = Parser.symbol!(token, file, position)
    name
  end

  defp mapped_field_name("'" <> _ = token, file, position),
    do: mapped_field_name(":" <> token, file, position)

  defp mapped_field_name(<<34, _::binary>> = token, file, position) do
    {:string, name} = Parser.quoted_key!(token, file, position)
    name
  end

  defp mapped_field_name(name, _file, _position), do: String.normalize(name, :nfc)

  defp signal_field(_reference, "signal_id", :value),
    do: %{
      type: :uuid_v7,
      description: "Identifies the signal. Generated when the signal is emitted."
    }

  defp signal_field(reference, name, _side), do: Signals.argument_field(reference, name)

  defp field_description(%{node: node}), do: description(node)
  defp field_description(%{description: doc}), do: doc
  defp field_description(_field), do: nil

  defp signal_hover_details(%{node: node}) do
    arguments =
      for %{name: "argument", arguments: [{:symbol, _} = name, type | _]} <- node.children || [] do
        "argument #{Literal.text(name)}#{type_suffix(type)}"
      end

    {description(node), arguments}
  end

  defp signal_hover_details(%{compiled: signal}) do
    arguments =
      for argument <- signal.arguments do
        "argument #{Literal.text(argument.name)}#{type_suffix(argument.type)}"
      end

    {signal.description, arguments}
  end

  defp pipeline_reference(
         %{name: "pipe_through"} = node,
         root,
         position,
         ":" <> name = label,
         project
       ) do
    if Enum.any?(Pipelines.invocation_tokens(node), fn {_, token} ->
         at_token?(token, position, label)
       end) do
      project =
        if root.name == "resource" && Parser.resource_fragments(root) == [],
          do: [],
          else: project.()

      references = Pipelines.references(root, name, project)

      case Enum.uniq_by(references, &elem(&1, 1)) do
        [{_, %Parser.Node{} = pipeline}] ->
          suggestion(pipeline, label, "pipeline #{label}")

        [{_, %Ash.Resource.Pipeline{description: description}}] ->
          hover_item(label, "pipeline #{label}", description)

        _ ->
          if Enum.any?(references, fn {_, pipeline} -> is_struct(pipeline) end) do
            doc =
              Enum.map_join(references, "\n\n", fn {host, pipeline} ->
                "**#{host}**\n\n#{pipeline_description(pipeline)}"
              end)

            hover_item(label, "pipeline #{label}", doc)
          end
      end
    end
  end

  defp pipeline_reference(_node, _root, _position, _label, _project), do: nil

  defp pipeline_description(%Parser.Node{} = node),
    do: description(node) || "No description provided."

  defp pipeline_description(%Ash.Resource.Pipeline{description: description}),
    do: description || "No description provided."

  defp pipeline_description(:unknown), do: "Pipeline could not be resolved."
  defp pipeline_description(nil), do: "No pipeline declaration in this resource."

  defp at_token?({label, {line, column}}, {line, end_column}, label),
    do: column + Parser.utf16_length(label) == end_column

  defp at_token?(_token, _position, _label), do: false

  defp suggestion(node, label, detail), do: hover_item(label, detail, description(node))

  defp hover_item(label, detail, doc) do
    item = %{label: label, detail: detail, insertText: label}
    if is_binary(doc), do: Map.put(item, :documentation, doc), else: item
  end

  defp description(node) do
    Enum.find_value(node.arguments, fn
      {:option, key, {:string, text}}
      when key in ["description", {:symbol, "description"}, {:string, "description"}] ->
        text

      _ ->
        nil
    end) ||
      Enum.find_value(List.wrap(node.children), fn
        %{name: "description", arguments: [{:string, text}]} -> text
        %{name: name} = child when name in ["dsl", "resource", "domain"] -> description(child)
        _ -> nil
      end)
  end

  defp type_suffix({:tuple, [array, item]}) when array in ["array", {:symbol, "array"}],
    do: ", {:array#{type_suffix(item)}}"

  defp type_suffix(type) when is_binary(type) do
    if Parser.module_name?(type), do: ", #{type}", else: ""
  end

  defp type_suffix({:array, item}), do: ", {:array#{type_suffix(item)}}"
  defp type_suffix({:symbol, _} = type), do: ", #{Literal.text(type)}"
  defp type_suffix(type) when is_atom(type) and not is_nil(type), do: ", #{inspect(type)}"
  defp type_suffix(_type), do: ""
end
