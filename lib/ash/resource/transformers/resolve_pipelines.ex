# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Transformers.ResolvePipelines do
  @moduledoc "Resolves `pipe_through` on actions by replacing PipeThrough entities with pipeline contents in-place."
  use Spark.Dsl.Transformer

  alias Ash.Resource.Actions.PipeThrough
  alias Spark.Dsl.{Entity, Transformer}
  alias Spark.Error.DslError

  def before?(Ash.Resource.Transformers.RequireUniqueActionNames), do: true
  def before?(Ash.Resource.Transformers.SetPrimaryActions), do: true
  def before?(Ash.Resource.Transformers.DefaultAccept), do: true
  def before?(Ash.Resource.Transformers.GetByReadActions), do: true
  def before?(_), do: false

  def transform(dsl_state) do
    pipelines =
      dsl_state
      |> Transformer.get_entities([:pipelines])
      |> Map.new(&{&1.name, &1})

    {references, dsl_state} =
      dsl_state
      |> Transformer.get_entities([:actions])
      |> Enum.flat_map_reduce(dsl_state, fn action, dsl_state ->
        field = entity_field(action.type)
        entities = Map.get(action, field, [])

        case Enum.filter(entities, &match?(%PipeThrough{}, &1)) do
          [] ->
            {[], dsl_state}

          references ->
            expanded = resolve_action(action, entities, pipelines, dsl_state)

            new_state =
              Transformer.replace_entity(
                dsl_state,
                [:actions],
                Map.put(action, field, expanded),
                &(&1.name == action.name && &1.type == action.type)
              )

            {references, new_state}
        end
      end)

    # Expanded steps retain the pipeline body's annotations. Keep annotated
    # guards at the invocation too so tooling can locate them in the caller.
    guarded = Enum.filter(references, &(&1.where != [] && Entity.anno(&1)))

    dsl_state =
      if guarded == [],
        do: dsl_state,
        else: Transformer.persist(dsl_state, :pipe_through_guards, guarded)

    {:ok, dsl_state}
  end

  defp resolve_action(action, entities, pipelines, dsl_state) do
    Enum.flat_map(entities, fn
      %PipeThrough{} = reference ->
        expand_pipe_through(reference, action, pipelines, dsl_state)

      entity ->
        [entity]
    end)
  end

  defp expand_pipe_through(
         %PipeThrough{names: names, where: where} = reference,
         action,
         pipelines,
         dsl_state
       ) do
    location = Entity.property_anno(reference, :names) || Entity.anno(reference)

    Enum.flat_map(names, fn name ->
      case Map.fetch(pipelines, name) do
        {:ok, pipeline} ->
          collect_entities(action.type, pipeline, where, dsl_state, location)

        :error ->
          raise DslError,
            module: Transformer.get_persisted(dsl_state, :module),
            path: [:actions, action.type, action.name, :pipe_through, name],
            location: location,
            message:
              "Action `#{action.name}` references pipeline `#{name}` via `pipe_through`, but no pipeline named `#{name}` exists."
      end
    end)
  end

  defp collect_entities(type, pipeline, where, dsl_state, location) do
    subject = subject_for_type(type)

    source_entities(pipeline, type)
    |> Enum.map(fn entity ->
      validate_supports!(entity, subject, pipeline, dsl_state, location)
      Map.update!(entity, :where, &(where ++ &1))
    end)
  end

  defp validate_supports!(entity, subject, pipeline, dsl_state, location) do
    case entity_module_and_opts(entity) do
      {module, opts} ->
        supported = module.supports(opts)

        if subject not in supported do
          label = entity.__struct__ |> Module.split() |> List.last()

          raise DslError,
            module: Transformer.get_persisted(dsl_state, :module),
            path: [:pipelines, pipeline.name],
            location: location,
            message:
              "#{label} `#{inspect(module)}` in pipeline `#{pipeline.name}` does not support `#{inspect(subject)}` (supported: #{inspect(supported)})"
        end

      nil ->
        :ok
    end
  end

  defp entity_module_and_opts(%Ash.Resource.Validation{module: module, opts: opts}),
    do: {module, opts}

  defp entity_module_and_opts(%Ash.Resource.Preparation{preparation: {module, opts}}),
    do: {module, opts}

  defp entity_module_and_opts(_), do: nil

  defp source_entities(pipeline, type) when type in [:create, :update, :destroy],
    do: pipeline.changes ++ pipeline.validations

  defp source_entities(pipeline, type) when type in [:read, :action],
    do: pipeline.preparations ++ pipeline.validations

  defp entity_field(type) when type in [:create, :update, :destroy], do: :changes
  defp entity_field(type) when type in [:read, :action], do: :preparations

  defp subject_for_type(type) when type in [:create, :update, :destroy], do: Ash.Changeset
  defp subject_for_type(:read), do: Ash.Query
  defp subject_for_type(:action), do: Ash.ActionInput
end
