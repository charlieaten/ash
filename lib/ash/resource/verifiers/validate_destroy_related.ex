# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Verifiers.ValidateDestroyRelated do
  @moduledoc false
  use Spark.Dsl.Verifier

  alias Ash.Resource.Change.DestroyRelated
  alias Ash.Resource.Info
  alias Spark.Dsl.{Entity, Verifier}

  @impl true
  def verify(state) do
    module = Verifier.get_persisted(state, :module)

    for action <- Info.actions(state),
        action.type in [:create, :update, :destroy],
        %{change: {DestroyRelated, opts}} = change <- Info.action_changes(state, action) do
      name = opts[:relationship]
      rel = Info.relationship(state, name)

      with {:ok, opts} <- DestroyRelated.init(opts),
           :ok <- DestroyRelated.validate_relationship(rel, name),
           :ok <- validate_arguments(action, opts[:by]),
           :ok <- check_actions(module, state, rel, opts) do
        :ok
      else
        {:error, message} ->
          raise Spark.Error.DslError,
            module: module,
            path: [:actions, action.name, :change, :destroy_related],
            location: Entity.anno(change),
            message: if(is_exception(message), do: Exception.message(message), else: message)
      end
    end

    :ok
  end

  defp validate_arguments(action, by) do
    if Ash.Expr.template_references?(by, fn
         {:_arg, name} -> not Enum.any?(action.arguments, &(&1.name == name))
         _ -> false
       end) do
      {:error, "Unknown argument in destroy_related :by for #{inspect(action.name)}."}
    else
      :ok
    end
  end

  # The runtime check also covers destinations still compiling in a dependency cycle.
  defp check_actions(module, state, rel, opts) do
    if rel.destination == module or Code.ensure_loaded?(rel.destination) do
      destination = if rel.destination == module, do: state, else: rel.destination

      case DestroyRelated.actions(destination, rel, opts) do
        {:ok, _, _} -> DestroyRelated.validate_by(destination, rel, opts[:by])
        error -> error
      end
    else
      :ok
    end
  end
end
