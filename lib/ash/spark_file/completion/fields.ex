# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Completion.Fields do
  @moduledoc false

  alias Ash.SparkFile.{Declarations, Parser, Parser.Node, ResourceSyntax}

  @field_sections ["attributes", "relationships", "calculations", "aggregates"]
  @field_name ~r/\A[a-z_][A-Za-z_0-9]*[?!]?\z/
  @reserved ~w(actor arg context true false nil if cond not in and or do else end)

  def items(root, path, segments, sources, registered_extensions) do
    with {:ok, module} <- resource_name(root),
         {:ok, segments} <- expression_scope(path, segments) do
      modules =
        for node <- Parser.project_declarations(sources.()),
            {:ok, name} <- [resource_name(node)],
            into: %{module => root},
            do: {name, node}

      extensions = Declarations.completion_extensions(:resource, registered_extensions)
      fields = fields_at([module], segments, modules, field_schemas(extensions))

      for name <- fields |> Map.keys() |> Enum.sort(),
          Regex.match?(@field_name, name) and name not in @reserved,
          do: %{label: name, kind: 5, insertText: name}
    else
      _ -> []
    end
  end

  defp field_schemas(extensions) do
    for extension <- extensions,
        section <- extension.sections(),
        name = Atom.to_string(section.name),
        name in @field_sections,
        reduce: %{} do
      schemas ->
        entities =
          section
          |> Declarations.section_entities([section.name], extensions)
          |> MapSet.new(&Atom.to_string(&1.name))

        Map.update(schemas, name, entities, &MapSet.union(&1, entities))
    end
  end

  defp resource_name(%Node{name: "resource", arguments: [name]}), do: {:ok, name}

  defp resource_name(%Node{name: "fragment", arguments: [name, "for", "resource"]}),
    do: {:ok, name}

  defp resource_name(_), do: :error

  defp expression_scope([%Node{name: "dsl"} | rest], segments),
    do: expression_scope(rest, segments)

  defp expression_scope(
         [%Node{name: "relationships"}, %Node{arguments: [name, _target | _]} | _],
         segments
       ) do
    case field_name(name) do
      nil -> :error
      name -> {:ok, [{:enter, {:path, [name]}} | segments]}
    end
  end

  defp expression_scope(
         [%Node{name: "aggregates"}, %Node{arguments: [_, target | _]} | path],
         segments
       ) do
    case Enum.find(path, &(&1.name == "join_filter")) do
      %Node{arguments: [join_path | _]} ->
        case Parser.expression_target(join_path) do
          {:path, relationships} ->
            # Each join filter hop contributes its own parent resource.
            scopes = Enum.map(relationships, &{:enter, {:path, [&1]}})
            {:ok, scopes ++ segments}

          _ ->
            :error
        end

      nil ->
        case Parser.expression_target(target) do
          nil -> :error
          target -> {:ok, [{:enter, target} | segments]}
        end
    end
  end

  defp expression_scope([%Node{name: section} | _], _segments)
       when section in ["relationships", "aggregates"],
       do: :error

  defp expression_scope(_, segments), do: {:ok, segments}

  defp fields_at([_current, parent | ancestors], [:parent | rest], modules, schemas),
    do: fields_at([parent | ancestors], rest, modules, schemas)

  defp fields_at([_current | _], [:parent | _], _modules, _schemas), do: %{}

  defp fields_at(stack, [{:enter, {:module, target}} | rest], modules, schemas),
    do: fields_at([target | stack], rest, modules, schemas)

  defp fields_at([current | _] = stack, [{:enter, {:path, path}} | rest], modules, schemas) do
    case related_module(current, path, modules, schemas) do
      nil -> %{}
      destination -> fields_at([destination | stack], rest, modules, schemas)
    end
  end

  defp fields_at([current | _], path, modules, schemas) do
    case related_module(current, path, modules, schemas) do
      nil -> %{}
      destination -> fields_for(destination, modules, schemas, MapSet.new())
    end
  end

  defp related_module(module, [segment | rest], modules, schemas) do
    case Map.get(fields_for(module, modules, schemas, MapSet.new()), segment) do
      nil -> nil
      destination -> related_module(destination, rest, modules, schemas)
    end
  end

  defp related_module(module, [], _modules, _schemas), do: module

  defp fields_for(module, modules, schemas, visited) do
    with false <- MapSet.member?(visited, module),
         {:ok, %Node{children: children} = node} when is_list(children) <-
           Map.fetch(modules, module) do
      visited = MapSet.put(visited, module)

      inherited =
        Enum.reduce(Parser.resource_fragments(node), %{}, fn fragment, fields ->
          Map.merge(fields, fields_for(fragment, modules, schemas, visited))
        end)

      Map.merge(inherited, fields_in(children, module, schemas))
    else
      _ -> %{}
    end
  end

  defp fields_in(nodes, module, schemas) do
    Enum.reduce(nodes, %{}, fn
      %Node{name: "dsl", children: children}, fields when is_list(children) ->
        Map.merge(fields, fields_in(children, module, schemas))

      %Node{name: section, children: children} = node, fields
      when section in @field_sections and is_list(children) ->
        schema = Map.fetch!(schemas, section)
        node = ResourceSyntax.normalize(node, MapSet.put(schema, "timestamps"))

        Enum.reduce(node.children, fields, fn
          %Node{name: "timestamps"}, fields when section == "attributes" ->
            Map.merge(fields, %{"inserted_at" => nil, "updated_at" => nil})

          %Node{name: entity, arguments: [name | args]}, fields ->
            name = field_name(name)

            if name && MapSet.member?(schema, entity),
              do: Map.put(fields, name, destination(section, args, module)),
              else: fields

          _, fields ->
            fields
        end)

      _, fields ->
        fields
    end)
  end

  defp field_name({:symbol, name}), do: name
  defp field_name(name) when is_binary(name), do: name
  defp field_name(_), do: nil

  defp destination("relationships", ["__MODULE__" | _], module), do: module

  defp destination("relationships", [<<first, _::binary>> = module | _], _) when first in ?A..?Z,
    do: module

  defp destination(_, _, _), do: nil
end
