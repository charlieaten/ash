# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Resource.Change.DestroyRelated do
  @moduledoc false
  use Ash.Resource.Change

  alias Ash.Actions.Read.Relationships
  alias Ash.Resource.Info

  @options [
    relationship: [type: :atom, required: true, hide: true],
    by: [
      type: :keyword_list,
      default: [],
      doc:
        "Destination attributes and values identifying the related record. Supports actor, argument and context templates."
    ],
    on_no_match: [
      type: {:one_of, [:ignore, :error]},
      default: :error,
      doc: "Use :ignore to allow a source to have no matching destination records."
    ],
    action: [
      type: :atom,
      doc: "The destination destroy action. Defaults to the primary destroy action."
    ],
    read_action: [
      type: :atom,
      doc:
        "The read action used to find related records. Defaults to the relationship's read action or the primary read."
    ],
    after_action?: [
      type: :boolean,
      default: true,
      doc: "Run after the source write. Set to false to use the original record before the write."
    ],
    return_notifications?: [
      type: :boolean,
      default: false,
      doc: "Return notifications from the destination destroy action."
    ]
  ]

  @doc false
  def opt_schema, do: @options

  @impl true
  def init(opts), do: Spark.Options.validate(opts, @options)

  @doc false
  def validate_relationship(nil, name), do: {:error, "No such relationship #{inspect(name)}."}

  def validate_relationship(%{type: :many_to_many} = rel, name) do
    {:error,
     "Cannot destroy the many-to-many destination of #{inspect(name)}. Use #{inspect(rel.join_relationship)} to destroy join records."}
  end

  def validate_relationship(rel, name) do
    if rel.type in [:has_one, :has_many] and is_nil(rel.manual) and is_nil(rel.through) and
         not rel.no_attributes? and not Map.get(rel, :from_many?, false) and
         is_nil(Map.get(rel, :limit)) and rel.offset in [nil, 0] do
      :ok
    else
      {:error,
       "Expected a direct, attribute-backed has_one or has_many relationship without a limit or offset, got #{inspect(name)}."}
    end
  end

  @doc false
  def actions(destination, rel, opts) do
    with {:ok, destroy} <- action(destination, opts[:action], :destroy),
         {:ok, read} <- action(destination, opts[:read_action] || rel.read_action, :read) do
      required =
        for arg <- destroy.arguments, not arg.allow_nil?, is_nil(arg.default), do: arg.name

      if required == [] do
        {:ok, read.name, destroy.name}
      else
        {:error,
         "The destroy action #{inspect(rel.destination)}.#{destroy.name} requires arguments #{inspect(required)}. destroy_related supplies no inputs."}
      end
    end
  end

  defp action(destination, name, type) do
    action =
      if name, do: Info.action(destination, name), else: Info.primary_action(destination, type)

    case action do
      %{type: ^type} ->
        {:ok, action}

      _ ->
        {:error,
         "Expected #{if name, do: inspect(name), else: "a primary action"} of type :#{type} on the destination."}
    end
  end

  @doc false
  def validate_by(destination, rel, by) do
    fields = Keyword.keys(by)
    available = [rel.destination_attribute | fields]
    identities = for %{where: nil, keys: keys} <- Info.identities(destination), do: keys
    keys = [Info.primary_key(destination) | identities]
    unknown_fields = Enum.reject(fields, &Info.attribute(destination, &1))

    cond do
      fields != Enum.uniq(fields) ->
        {:error, "Duplicate attribute in destroy_related :by."}

      unknown_fields != [] ->
        {:error,
         "Unknown destination attribute #{inspect(hd(unknown_fields))} in destroy_related :by."}

      Enum.any?(keys, fn key -> key != [] and Enum.all?(key, &(&1 in available)) end) ->
        :ok

      true ->
        {:error,
         "The relationship key #{inspect(rel.destination_attribute)} and :by fields #{inspect(fields)} must cover a primary key or unconditional identity on #{inspect(rel.destination)}."}
    end
  end

  defp validate_values(records, rel, by) do
    cond do
      Enum.any?(records, &missing?(Map.fetch!(&1, rel.source_attribute))) ->
        missing_value(rel.source_attribute)

      pair = Enum.find(by, fn {_, value} -> missing?(value) end) ->
        missing_value(elem(pair, 0))

      true ->
        :ok
    end
  end

  defp missing?(value),
    do: is_nil(value) or is_struct(value, Ash.NotLoaded) or is_struct(value, Ash.ForbiddenField)

  defp missing_value(field) do
    {:error,
     Ash.Error.Changes.InvalidAttribute.exception(
       field: field,
       message: "must be present for destroy_related"
     )}
  end

  @impl true
  def atomic(_changeset, opts, _context) do
    if opts[:after_action?],
      do: :ok,
      else: {:not_atomic, "destroy_related must run before the source write"}
  end

  @impl true
  def batch_change(changesets, _opts, _context), do: changesets

  @impl true
  def before_batch(changesets, opts, context) do
    if opts[:after_action?] do
      changesets
    else
      case destroy(Enum.map(changesets, & &1.data), opts, context) do
        {:ok, notifications} -> changesets ++ notifications
        {:error, error} -> Enum.map(changesets, &Ash.Changeset.add_error(&1, error))
      end
    end
  end

  @impl true
  def after_batch(results, opts, context) do
    if opts[:after_action?] do
      records = Enum.map(results, &elem(&1, 1))

      case destroy(records, opts, context) do
        {:ok, notifications} -> Enum.map(records, &{:ok, &1}) ++ notifications
        {:error, error} -> Enum.map(records, fn _ -> {:error, error} end)
      end
    else
      :ok
    end
  end

  defp destroy([], _, _), do: {:ok, []}

  defp destroy([%resource{} | _] = records, opts, context) do
    rel = Info.relationship(resource, opts[:relationship])

    with :ok <- validate_relationship(rel, opts[:relationship]),
         {:ok, read, action} <- actions(rel.destination, rel, opts),
         :ok <- validate_by(rel.destination, rel, opts[:by]),
         :ok <- validate_values(records, rel, opts[:by]),
         {:ok, query} <-
           related_query(records, rel, read, opts[:by], opts[:on_no_match], context) do
      query
      |> Ash.bulk_destroy(action, %{},
        scope: context,
        domain: query.domain,
        context: %{accessing_from: %{source: resource, name: rel.name}},
        strategy: [:atomic, :atomic_batches, :stream],
        return_errors?: true,
        return_records?: opts[:on_no_match] == :error,
        return_notifications?: opts[:return_notifications?]
      )
      |> case do
        %Ash.BulkResult{status: :success} = result ->
          if opts[:on_no_match] == :error and missing_match?(records, result.records, rel) do
            {:error, Ash.Error.Query.NotFound.exception(resource: rel.destination)}
          else
            {:ok, result.notifications || []}
          end

        %Ash.BulkResult{errors: errors} ->
          {:error, Ash.Error.to_error_class(errors || [])}
      end
    end
  end

  defp missing_match?(sources, destroyed, rel) do
    matched = MapSet.new(destroyed, &Map.fetch!(&1, rel.destination_attribute))
    Enum.any?(sources, &(not MapSet.member?(matched, Map.fetch!(&1, rel.source_attribute))))
  end

  defp related_query(records, rel, read, by, on_no_match, context) do
    source =
      rel.source
      |> Ash.Query.new()
      |> Ash.Query.set_context(%{
        private: %{actor: context.actor, authorize?: context.authorize?, tracer: context.tracer}
      })
      |> Ash.Query.set_tenant(context.tenant)

    destination =
      Ash.Query.for_read(rel.destination, read, rel.read_action_arguments || %{},
        scope: context,
        domain: rel.domain || Info.domain(rel.destination)
      )

    {_, query} = Relationships.related_query(rel.name, records, destination, source)
    query = Ash.CodeInterface.apply_get_by_filter(query, rel.destination, by)

    cond do
      not query.valid? ->
        {:error, Ash.Error.to_error_class(query.errors)}

      query.limit != nil or query.offset not in [nil, 0] or query.distinct not in [nil, []] ->
        {:error, "destroy_related cannot safely scope a limited, offset or distinct read"}

      Relationships.has_parent_expr?(rel, query.context, query.domain) or
          Ash.Filter.has_parent_expr?(query.filter) ->
        # A returned foreign key cannot identify which parent filter matched.
        if on_no_match == :error and
             length(Enum.uniq_by(records, &Map.fetch!(&1, rel.source_attribute))) !=
               length(records) do
          {:error,
           "destroy_related cannot verify parent filters for sources sharing #{inspect(rel.source_attribute)} in one batch"}
        else
          Relationships.filter_by_parents(query, rel, records)
        end

      true ->
        values = Enum.map(records, &Map.fetch!(&1, rel.source_attribute))

        Ash.Query.do_filter(query, [{rel.destination_attribute, [in: values]}])
        |> then(&{:ok, &1})
    end
  end
end
