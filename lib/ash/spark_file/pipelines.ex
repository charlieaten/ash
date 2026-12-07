# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT
defmodule Ash.SparkFile.Pipelines do
  @moduledoc false

  alias Ash.Resource.{Info, Pipeline}
  alias Ash.SparkFile.{Declarations, Parser, Parser.Node}
  alias Ash.SparkFile.Completion.Compiled

  def invocation_tokens(%Node{
        name: "pipe_through",
        arguments: [names | _],
        pipeline_reference_tokens: locations
      }) do
    names = List.wrap(names)

    tokens =
      case locations do
        {:list, tokens} -> tokens
        {:value, token} -> List.duplicate(token, length(names))
        nil -> []
      end

    for {{:symbol, name}, token} <- Enum.zip(names, tokens), do: {name, token}
  end

  def invocation_tokens(_node), do: []

  def names(%Node{arguments: [_ | _]} = root, project) do
    root
    |> scopes(project)
    |> Enum.map(fn {_, pipelines} ->
      pipelines |> Enum.map(&pipeline_name/1) |> Enum.reject(&is_nil/1) |> MapSet.new()
    end)
    |> Enum.reduce(&MapSet.intersection/2)
    |> Enum.sort()
  end

  def names(_root, _project), do: []

  def references(%Node{arguments: [_ | _]} = root, name, project) do
    for {host, pipelines} <- scopes(root, project) do
      case effective_definition(pipelines, name) do
        {_owner, pipeline} -> {host, pipeline}
        other -> {host, other}
      end
    end
  end

  def references(_root, _name, _project), do: []

  def definition_hosts(
        %Node{arguments: [module | _]} = root,
        %Node{arguments: [{:symbol, name}], line: line, column: column},
        project
      ) do
    owner = module_name(module)
    scopes = scopes(root, project)

    if Enum.any?(scopes, fn {_host, pipelines} -> :unknown in pipelines end) do
      []
    else
      for {host, pipelines} <- scopes,
          {^owner, %Node{line: ^line, column: ^column}} <- [effective_definition(pipelines, name)],
          do: host
    end
  end

  def definition_hosts(_root, _definition, _project), do: []

  defp effective_definition(pipelines, name),
    do: Enum.find(Enum.reverse(pipelines), &(&1 == :unknown or pipeline_name(&1) == name))

  defp scopes(%Node{arguments: [module | _]} = root, project) do
    fragments =
      for %Node{name: "fragment", arguments: [name, "for", _]} = fragment <- project,
          into: %{},
          do: {module_name(name), fragment}

    resources =
      for %Node{name: "resource", arguments: [name]} = resource <- project,
          into: %{},
          do: {module_name(name), resource}

    name = module_name(module)

    hosts =
      if root.name == "fragment" do
        for {host, resource} <- Enum.sort(resources),
            attachments = fragment_order(resource, fragments),
            name in attachments,
            do: {host, resource, attachments}
      else
        resource = Map.get(resources, name, root)
        [{name, resource, fragment_order(resource, fragments)}]
      end

    hosts =
      case hosts do
        [] ->
          fragment = Map.get(fragments, name, root)
          [{name, fragment, fragment_order(fragment, fragments)}]

        hosts ->
          hosts
      end

    for {host, declaration, attachments} <- hosts do
      inherited =
        Enum.flat_map(attachments, fn fragment ->
          case fragment_inventory(fragment, fragments) do
            {:ok, pipelines, _attachments} -> Enum.map(pipelines, &{fragment, &1})
            :error -> [:unknown]
          end
        end)

      {host, Enum.map(pipeline_nodes(declaration.children), &{host, &1}) ++ inherited}
    end
  end

  defp fragment_order(node, fragments) do
    node
    |> Parser.resource_fragments()
    |> Enum.map(&module_name/1)
    |> Declarations.fragment_order(fn name ->
      case fragment_inventory(name, fragments) do
        {:ok, _pipelines, attachments} -> Enum.map(attachments, &module_name/1)
        :error -> []
      end
    end)
  end

  defp fragment_inventory(name, fragments) do
    case Map.fetch(fragments, name) do
      {:ok, %Node{arguments: [_, "for", "resource"]} = node} ->
        {:ok, pipeline_nodes(node.children), Parser.resource_fragments(node)}

      {:ok, _other_scope} ->
        :error

      :error ->
        case Compiled.fragment(name) do
          {:ok, config, attachments} -> {:ok, Info.pipelines(config), attachments}
          :error -> :error
        end
    end
  end

  defp module_name("Elixir." <> name), do: name
  defp module_name(name) when is_atom(name), do: name |> Atom.to_string() |> module_name()
  defp module_name(name), do: name

  defp pipeline_nodes(nodes) do
    Enum.flat_map(nodes || [], fn
      %Node{name: "dsl", children: children} ->
        pipeline_nodes(children)

      %Node{name: "pipelines", children: declarations} ->
        for %Node{name: "pipeline"} = node <- declarations || [], do: node

      _ ->
        []
    end)
  end

  defp pipeline_name({_owner, pipeline}), do: pipeline_name(pipeline)
  defp pipeline_name(%Node{arguments: [{:symbol, name} | _]}), do: name
  defp pipeline_name(%Pipeline{name: name}), do: Atom.to_string(name)
  defp pipeline_name(_pipeline), do: nil
end
