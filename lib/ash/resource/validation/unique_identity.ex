# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Validation.UniqueIdentity do
  @moduledoc false
  use Ash.Resource.Validation

  alias Ash.Error.Changes.{InvalidAttribute, InvalidChanges}
  alias Ash.Resource.Info

  @impl true
  def temporal_safe?(_opts), do: true

  @impl true
  def validate(changeset, opts, _context) do
    identity =
      Info.identity(changeset.resource, opts[:identity]) ||
        raise ArgumentError,
              "Unknown identity #{inspect(opts[:identity])} on #{inspect(changeset.resource)}"

    check(changeset, identity, changeset.domain, :validation)
  end

  @doc false
  def check(changeset, identity, domain, mode \\ :identity) do
    cond do
      changeset.context[:private][:upsert_identity] == identity.name ->
        :ok

      changeset.action_type == :create ->
        check_values(changeset, identity, domain, mode)

      changeset.action_type == :update or Map.get(changeset.action, :soft?, false) ->
        # A partial identity can become applicable even when the keys stay the same.
        if identity.where ||
             Enum.any?(identity.keys, &Ash.Changeset.changing_attribute?(changeset, &1)) do
          check_values(changeset, identity, domain, mode)
        else
          :ok
        end

      true ->
        :ok
    end
  end

  defp check_values(changeset, identity, domain, mode) do
    if Enum.any?(identity.keys, &Info.calculation(changeset.resource, &1)) do
      raise ArgumentError, "Cannot pre or eager check an identity based on calculated fields."
    end

    values = Enum.map(identity.keys, &{&1, Ash.Changeset.get_attribute(changeset, &1)})

    if identity.nils_distinct? and Enum.any?(values, &is_nil(elem(&1, 1))) do
      :ok
    else
      with {:ok, true} <- applies?(changeset, identity, domain),
           {:ok, record} <- lookup(changeset, identity, domain, values) do
        if record, do: {:error, conflict(identity, mode)}, else: :ok
      else
        {:ok, false} -> :ok
        {:error, error} -> {:error, error}
      end
    end
  end

  defp applies?(_, %{where: nil}, _), do: {:ok, true}

  defp applies?(changeset, identity, domain) do
    candidate = Map.merge(changeset.data, changeset.attributes)
    filter = Ash.Query.do_filter(changeset.resource, identity.where).filter

    with {:ok, matches} <-
           Ash.Filter.Runtime.filter_matches(domain, [candidate], filter,
             tenant: changeset.tenant
           ) do
      {:ok, matches != []}
    end
  end

  defp lookup(changeset, identity, domain, values) do
    tenant =
      if identity.all_tenants? do
        if !Info.multitenancy_global?(changeset.resource) do
          raise ArgumentError,
                "Cannot pre or eager check an identity that has `all_tenants?: true` unless the resource supports global multitenancy."
        end

        nil
      else
        changeset.tenant
      end

    filter =
      Enum.map(values, fn
        {key, nil} -> {key, is_nil: true}
        pair -> pair
      end)

    changeset.resource
    |> Ash.Query.for_read(Info.primary_action!(changeset.resource, :read).name, %{},
      tenant: tenant,
      actor: changeset.context[:private][:actor],
      authorize?: changeset.context[:private][:authorize?],
      tracer: changeset.context[:private][:tracer],
      # Compare temporal records at the instant of the write.
      as_of: changeset.as_of,
      domain: domain
    )
    |> Ash.Query.do_filter(filter)
    |> Ash.Query.do_filter(identity.where)
    |> exclude_current(changeset)
    |> Ash.Query.limit(1)
    |> Ash.Query.set_context(%{private: %{internal?: true}})
    |> Ash.read_one(authorize?: false)
  end

  defp exclude_current(query, %{action_type: :create}), do: query

  defp exclude_current(query, changeset) do
    case Info.primary_key(changeset.resource) do
      [] -> query
      keys -> Ash.Query.do_filter(query, not: Map.to_list(Map.take(changeset.data, keys)))
    end
  end

  defp conflict(identity, mode) do
    fields = identity.field_names || identity.keys

    message = identity.message || "has already been taken"

    case {mode, identity.keys, fields} do
      {:validation, [_], [field]} ->
        InvalidAttribute.exception(field: field, message: message)

      _ ->
        InvalidChanges.exception(fields: fields, message: message)
    end
  end
end
