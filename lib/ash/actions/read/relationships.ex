# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Actions.Read.Relationships do
  @moduledoc false
  alias Ash.Actions.Read.RelatedAuthorization
  require Ash.Query
  import Ash.Expr

  require Logger

  def load([], _query, _lazy?, _reuse_values?) do
    {:ok, []}
  end

  def load(record, query, lazy?, reuse_values?) when not is_list(record) do
    case load([record], query, lazy?, reuse_values?) do
      {:ok, [record]} -> {:ok, record}
      {:error, error} -> {:error, error}
    end
  end

  def load(records, %{load: load}, _lazy?, _reuse_values?) when load in [%{}, [], nil] do
    {:ok, records}
  end

  def load(records, query, lazy?, reuse_values?) do
    query.load
    |> with_related_queries(query, records, lazy?)
    |> fetch_related_records(query, records, reuse_values?)
    |> attach_related_records(records)
  end

  defp attach_related_records(relationships_queries_and_related_records, records) do
    Enum.reduce_while(relationships_queries_and_related_records, {:ok, records}, fn
      {relationship, related_query, {:ok, related_records}}, {:ok, records} ->
        {:cont,
         {:ok, do_attach_related_records(records, relationship, related_records, related_query)}}

      {relationship, _related_query, {:error, %Ash.Error.Forbidden{} = error}}, {:ok, records} ->
        if relationship.allow_forbidden_field? do
          {:cont,
           {:ok,
            Enum.map(records, fn record ->
              Map.put(record, relationship.name, %Ash.ForbiddenField{
                type: :relationship,
                field: relationship.name
              })
            end)}}
        else
          {:halt, {:error, Ash.Error.set_path(error, relationship.name)}}
        end

      {relationship, _related_query, {:error, error}}, _ ->
        {:halt, {:error, Ash.Error.set_path(error, relationship.name)}}

      {:__exception__, error, stacktrace}, _ ->
        {:halt, {:error, Ash.Error.to_ash_error(error, stacktrace)}}
    end)
  end

  defp fetch_related_records(batch, query, records, reuse_values?, acc \\ [])

  defp fetch_related_records([], _query, _records, _reuse_values?, acc) do
    Enum.map(acc, fn
      {a, b, %Task{} = task} ->
        {a, b, Task.await(task, :infinity)}

      %Task{} = task ->
        Task.await(task, :infinity)

      other ->
        other
    end)
  end

  defp fetch_related_records([first | rest], query, records, reuse_values?, acc) do
    result =
      case first do
        {relationship, {:lazy, query}} ->
          {relationship, {:lazy, query},
           lazy_related_records(records, relationship, query, Enum.empty?(rest), reuse_values?)}

        {relationship, %{valid?: true} = related_query} ->
          do_fetch_related_records(query, records, relationship, related_query, Enum.empty?(rest))

        {relationship, %{errors: errors} = related_query} ->
          {relationship, related_query, {:error, errors}}
      end

    fetch_related_records(rest, query, records, reuse_values?, [result | acc])
  end

  defp lazy_related_records(records, relationship, related_query, last?, reuse_values?) do
    related_records_with_lazy_join_source =
      if Ash.Resource.Info.primary_key_simple_equality?(relationship.destination) do
        primary_key = Ash.Resource.Info.primary_key(relationship.source)

        records
        |> Enum.reduce(%{}, fn record, acc ->
          record_pkey = Map.take(record, primary_key)

          record
          |> Map.get(relationship.name)
          |> case do
            %Ash.NotLoaded{} ->
              []

            %Ash.ForbiddenField{} ->
              []

            record_or_records ->
              List.wrap(record_or_records)
          end
          |> Stream.with_index()
          |> Stream.map(fn {record, index} ->
            %{record | __order__: index}
          end)
          |> Enum.reduce(acc, fn related_record, acc ->
            related_record_pkey =
              Map.take(related_record, Ash.Resource.Info.primary_key(relationship.destination))

            if Map.has_key?(acc, related_record_pkey) do
              Map.update!(
                acc,
                related_record_pkey,
                fn related_record ->
                  Map.update!(related_record, :__metadata__, fn metadata ->
                    Map.update!(metadata, :__lazy_join_sources__, &MapSet.put(&1, record_pkey))
                  end)
                end
              )
            else
              related_record =
                Ash.Resource.set_metadata(related_record, %{
                  __lazy_join_sources__: MapSet.new([record_pkey])
                })

              Map.put(
                acc,
                related_record_pkey,
                related_record
              )
            end
          end)
        end)
        |> Stream.map(&elem(&1, 1))
        |> Enum.sort_by(& &1.__order__)
      else
        primary_key = Ash.Resource.Info.primary_key(relationship.destination)

        records
        |> Enum.reduce([], fn record, acc ->
          record_pkey = Map.take(record, primary_key)

          record
          |> Map.get(relationship.name)
          |> case do
            %Ash.NotLoaded{} ->
              []

            %Ash.ForbiddenField{} ->
              []

            record_or_records ->
              List.wrap(record_or_records)
          end
          |> Enum.reduce(acc, fn related_record, acc ->
            {acc, updated?} =
              Enum.reduce(acc, {acc, false}, fn existing_record, {acc, updated?} ->
                if relationship.destination.primary_key_matches?(existing_record, related_record) do
                  related_record =
                    Map.update!(related_record, :__metadata__, fn metadata ->
                      Map.update(
                        metadata,
                        :__lazy_join_sources__,
                        [record_pkey],
                        &[record_pkey | &1]
                      )
                    end)

                  {[related_record | acc], true}
                else
                  {acc, updated?}
                end
              end)

            if updated? do
              acc
            else
              related_record =
                Ash.Resource.set_metadata(related_record, %{
                  __lazy_join_sources__: MapSet.new([record_pkey])
                })

              [related_record | acc]
            end
          end)
          |> Enum.reverse()
        end)
      end

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        Ash.load(related_records_with_lazy_join_source, related_query,
          lazy?: true,
          reuse_values?:
            reuse_values? || related_query.context[:private][:reuse_values?] || false,
          domain: related_query.domain,
          actor: related_query.context.private[:actor],
          tenant: related_query.tenant,
          authorize?: related_query.context.private[:authorize?]
        )
      end
    )
  end

  defp with_related_queries(load, query, records, lazy?) do
    Enum.map(load, fn {relationship_name, related_query} ->
      lazy? = lazy? || related_query.context[:private][:lazy?]

      if lazy? && Ash.Resource.loaded?(records, relationship_name, lists: :any) do
        relationship = Ash.Resource.Info.relationship(query.resource, relationship_name)
        {last, wrappers} = through_destination(relationship)
        read_action_relationship = through_read_action_relationship(relationship, last, wrappers)

        related_query =
          case related_query do
            [] -> Ash.Query.new(relationship.destination)
            query -> query
          end

        domain = Ash.Domain.Info.related_domain(related_query, relationship, query.domain)

        {read_action_name, arguments} =
          case related_query do
            %Ash.Query{action: %{name: name}, arguments: arguments} ->
              arguments =
                if uses_relationship_read_action?(read_action_relationship, name) do
                  relationship_read_action_arguments(read_action_relationship, arguments)
                else
                  arguments
                end

              {name, arguments}

            _ ->
              read_action_name = relationship_read_action_name(read_action_relationship)

              {read_action_name,
               relationship_read_action_arguments(
                 read_action_relationship,
                 related_query_arguments(related_query)
               )}
          end

        {relationship,
         {:lazy,
          related_query
          |> Map.put(
            :domain,
            Ash.Domain.Info.related_domain(related_query, relationship, query.domain)
          )
          |> Ash.Query.set_tenant(query.tenant)
          |> Ash.Query.set_context(%{
            private: %{async_limiter: query.context[:private][:async_limiter]},
            shared: query.context[:shared] || %{}
          })
          |> Ash.Query.set_context(Map.take(query.context, [:shared]))
          |> Ash.Query.for_read(
            read_action_name,
            arguments,
            domain: domain,
            authorize?: query.context[:private][:authorize?],
            actor: query.context[:private][:actor],
            tracer: query.context[:private][:tracer]
          )}}
      else
        related_query(relationship_name, records, related_query, query)
      end
    end)
  end

  @doc false
  def related_query(relationship_name, records, related_query, query) do
    relationship = Ash.Resource.Info.relationship(query.resource, relationship_name)
    build_related_query(relationship, records, related_query, query)
  end

  defp build_related_query(relationship, records, related_query, query, join_filters \\ %{}) do
    steps = through_steps(relationship)
    {last_through_relationship, wrappers} = through_destination(steps)

    steps =
      steps
      |> preserve_through_windows(relationship)
      |> add_through_join_filters(relationship, join_filters)

    {arriving, arriving_wrappers} = through_destination(steps)

    read_action_relationship =
      through_read_action_relationship(relationship, last_through_relationship, wrappers)

    sort_relationship =
      Enum.find(
        [relationship | Enum.map(wrappers, &elem(&1, 0))],
        last_through_relationship || relationship,
        &(!is_nil(&1.sort) || !is_nil(&1.default_sort))
      )

    {read_action, arguments} =
      case related_query do
        %Ash.Query{action: read_action, arguments: arguments} when not is_nil(read_action) ->
          arguments =
            if uses_relationship_read_action?(read_action_relationship, read_action.name) do
              relationship_read_action_arguments(read_action_relationship, arguments)
            else
              arguments
            end

          {read_action, arguments}

        _ ->
          read_action =
            if read_action_relationship.read_action do
              Ash.Resource.Info.action(
                relationship.destination,
                read_action_relationship.read_action
              )
            else
              Ash.Resource.Info.primary_action!(relationship.destination, :read)
            end

          {read_action,
           relationship_read_action_arguments(
             read_action_relationship,
             related_query_arguments(related_query)
           )}
      end

    domain = Ash.Domain.Info.related_domain(related_query, relationship, query.domain)

    parent_stack =
      [
        query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
      ]

    related_query =
      related_query
      |> Ash.Query.set_context(%{
        private: %{
          loading_relationships?: true,
          async_limiter: query.context[:private][:async_limiter]
        }
      })
      |> Ash.Query.set_tenant(query.tenant || related_query.tenant)
      |> Ash.Query.set_context(Map.take(query.context, [:shared]))
      # set before `for_read`, so that the destination's preparations can see it
      |> Ash.Query.set_context(%{
        accessing_from: %{source: relationship.source, name: relationship.name}
      })
      |> Ash.Actions.Read.for_read(read_action, nil, arguments,
        domain: domain,
        authorize?: query.context[:private][:authorize?],
        actor: query.context[:private][:actor],
        tracer: query.context[:private][:tracer]
      )
      |> then(fn query ->
        case relationship_limit(relationship) do
          nil -> query
          limit -> Ash.Query.limit(query, min(limit, query.limit || limit))
        end
      end)
      |> apply_relationship_offset(relationship)
      |> Ash.Query.sort(
        RelatedAuthorization.trusted_sort(relationship.destination, sort_relationship.sort)
      )
      |> Ash.Query.default_sort(
        RelatedAuthorization.trusted_sort(
          relationship.destination,
          sort_relationship.default_sort
        )
      )
      |> Ash.Query.do_filter(
        RelatedAuthorization.trusted_filter(
          relationship.destination,
          relationship.filter,
          parent_stack
        ),
        parent_stack: parent_stack
      )
      |> then(fn related_query ->
        # `parent/1` in this filter refers to the record the destination is reached from, not
        # the source record, so such a filter gets a step of its own in the lateral join.
        if arriving &&
             !Ash.Filter.has_parent_expr?(arriving.filter) do
          Ash.Query.do_filter(
            related_query,
            RelatedAuthorization.trusted_filter(
              arriving.destination,
              arriving.filter,
              [arriving.source]
            ),
            parent_stack: [arriving.source]
          )
        else
          related_query
        end
      end)
      |> apply_through_wrapper_filters(
        destination_wrapper_filters(arriving_wrappers),
        parent_stack
      )
      |> Ash.Query.set_context(relationship.context)
      |> hydrate_refs(query.context[:private][:actor], relationship.source, query.arguments)
      |> with_lateral_join_query(query, relationship, records, steps)

    if !related_query.context[:data_layer][:lateral_join_source] &&
         related_query.distinct not in [[], nil] do
      raise ArgumentError, message: "Cannot yet use `distinct` when loading related records"
    end

    {relationship, related_query}
  end

  defp with_lateral_join_query(related_query, source_query, relationship, records, steps) do
    if lateral_join?(related_query, source_query, relationship, records) do
      lateral_join_source_path =
        cond do
          Enum.any?(steps, &match?({%Ash.Resource.Relationships.Through.Window{}, _, _}, &1)) &&
              !Ash.DataLayer.data_layer_can?(
                related_query.resource,
                :through_relationship_windows
              ) ->
            {:error,
             "Cannot apply the limit or offset of a nested through relationship in #{inspect(relationship.source)}.#{relationship.name} with this data layer."}

          is_list(Map.get(relationship, :through)) ->
            {hops, arriving_relationships} =
              steps
              |> Enum.map(fn {hop, arriving, filters} -> {hop, {arriving, filters}} end)
              |> Enum.unzip()

            # Each hop after the first starts from the records the previous hop arrived at,
            # so its query is read the way the relationship arriving at them reads.
            hops
            |> Enum.zip([nil | Enum.drop(arriving_relationships, -1)])
            |> Enum.reduce_while({:ok, []}, fn
              {hop, nil}, {:ok, acc} ->
                entry =
                  {clear_lateral_join_source(source_query), hop.source_attribute,
                   hop.destination_attribute, hop}

                {:cont, {:ok, acc ++ [entry]}}

              {hop, {arriving, wrappers}}, {:ok, acc} ->
                read_action_relationship =
                  through_read_action_relationship(nil, arriving, wrappers)

                arriving
                |> through_step_query(source_query, related_query,
                  read_action_relationship: read_action_relationship
                )
                |> apply_through_step_wrapper_filters(
                  wrappers,
                  [arriving.source],
                  source_query,
                  related_query.resource
                )
                |> authorize_through_step(source_query, arriving.name)
                |> case do
                  {:ok, step_query} ->
                    entry = {step_query, hop.source_attribute, hop.destination_attribute, hop}
                    {:cont, {:ok, acc ++ [entry]}}

                  {:error, error} ->
                    {:halt, {:error, error}}
                end
            end)
            |> case do
              {:ok, path} ->
                case through_destination_steps(
                       relationship,
                       source_query,
                       related_query,
                       List.last(steps)
                     ) do
                  {:ok, steps} -> {:ok, path ++ steps}
                  {:error, error} -> {:error, error}
                end

              {:error, error} ->
                {:error, error}
            end

          relationship.type == :many_to_many ->
            join_relationship =
              Ash.Resource.Info.relationship(
                source_query.resource,
                relationship.join_relationship
              )

            through_query =
              relationship.through
              |> Ash.Query.do_filter(
                RelatedAuthorization.trusted_filter(
                  relationship.through,
                  join_relationship.filter,
                  [relationship.source]
                )
              )
              |> Ash.Query.set_context(%{
                accessing_from: %{
                  source: relationship.source,
                  name: relationship.join_relationship
                },
                shared: source_query.context[:shared] || %{}
              })
              |> Ash.Query.for_read(
                join_relationship.read_action ||
                  Ash.Resource.Info.primary_action!(relationship.through, :read).name,
                relationship_read_action_arguments(join_relationship),
                authorize?: source_query.context[:private][:authorize?],
                actor: source_query.context[:private][:actor],
                tenant: source_query.tenant,
                tracer: source_query.context[:private][:tracer],
                domain: join_relationship.domain || related_query.domain
              )
              |> Ash.Query.select([
                relationship.source_attribute_on_join_resource,
                relationship.destination_attribute_on_join_resource
              ])
              |> hydrate_refs(
                source_query.context[:private][:actor],
                relationship.source,
                source_query.arguments
              )

            if source_query.context[:private][:authorize?] &&
                 Ash.Actions.Helpers.authorizers?(through_query) do
              case Ash.can(
                     through_query,
                     source_query.context[:private][:actor],
                     return_forbidden_error?: true,
                     pre_flight?: false,
                     alter_source?: true,
                     run_queries?: false,
                     base_query: through_query
                   ) do
                {:ok, true} ->
                  {:ok,
                   [
                     {clear_lateral_join_source(source_query), relationship.source_attribute,
                      relationship.source_attribute_on_join_resource, relationship},
                     {clear_lateral_join_source(through_query),
                      relationship.destination_attribute_on_join_resource,
                      relationship.destination_attribute, join_relationship}
                   ]}

                {:ok, true, authorized_through_query} ->
                  authorized_through_query =
                    Ash.Actions.Read.add_calc_context_to_query(
                      authorized_through_query,
                      source_query.context[:private][:actor],
                      source_query.context[:private][:authorize?],
                      authorized_through_query.tenant,
                      source_query.context[:private][:tracer],
                      authorized_through_query.domain,
                      expand?: false,
                      source_context: authorized_through_query.context
                    )

                  {:ok,
                   [
                     {clear_lateral_join_source(source_query), relationship.source_attribute,
                      relationship.source_attribute_on_join_resource, relationship},
                     {clear_lateral_join_source(authorized_through_query),
                      relationship.destination_attribute_on_join_resource,
                      relationship.destination_attribute, join_relationship}
                   ]}

                {:ok, false, error} ->
                  {:error, Ash.Error.set_path(error, join_relationship.name)}

                {:error, error} ->
                  {:error, Ash.Error.set_path(error, join_relationship.name)}
              end
            else
              {:ok,
               [
                 {clear_lateral_join_source(source_query), relationship.source_attribute,
                  relationship.source_attribute_on_join_resource, relationship},
                 {clear_lateral_join_source(through_query),
                  relationship.destination_attribute_on_join_resource,
                  relationship.destination_attribute, join_relationship}
               ]}
            end

          true ->
            {:ok,
             [
               {clear_lateral_join_source(source_query), relationship.source_attribute,
                relationship.destination_attribute, relationship}
             ]}
        end

      case lateral_join_source_path do
        {:ok, lateral_join_source_path} ->
          Ash.Query.set_context(related_query, %{
            data_layer: %{
              lateral_join_source: {records, lateral_join_source_path}
            }
          })

        {:error, error} ->
          Ash.Query.add_error(related_query, error)
      end
    else
      if is_list(Map.get(relationship, :through)) do
        Ash.Query.add_error(
          related_query,
          "Cannot execute the through path for #{inspect(relationship.source)}.#{relationship.name} with this read query."
        )
      else
        related_query
      end
    end
  end

  defp hydrate_refs(query, actor, parent, source_args) do
    query.filter
    |> Ash.Expr.fill_template(
      actor: actor,
      tenant: query.to_tenant,
      args: source_args,
      context: query.context
    )
    |> Ash.Filter.hydrate_refs(%{
      resource: query.resource,
      parent_stack: [parent],
      public?: false
    })
    |> case do
      {:ok, hydrated} ->
        %{query | filter: hydrated}

      {:error, error} ->
        Ash.Query.add_error(query, error)
    end
  end

  defp clear_lateral_join_source(source_query) do
    Ash.Query.unset(source_query, [:load, :select, :sort])
  end

  # A filter using `parent/1` or a limit on the last relationship in a through path applies to
  # each record the destination is reached from, so it gets a step that joins the destination to
  # itself by primary key. That step is authorized the way the destination is, so that a limit
  # keeps records that can be read.
  defp through_destination_steps(relationship, source_query, related_query, {_, last, wrappers}) do
    step_filters =
      Enum.filter(wrappers, fn {wrapper, starts_at_root?, _parent_depth} ->
        !starts_at_root? && Ash.Filter.has_parent_expr?(wrapper.filter)
      end)

    if Ash.Filter.has_parent_expr?(last.filter) || relationship_limit(last) ||
         Map.get(last, :offset) || step_filters != [] do
      case Ash.Resource.Info.primary_key(last.destination) do
        [primary_key] ->
          hop = %Ash.Resource.Relationships.BelongsTo{
            name: last.name,
            source: last.destination,
            destination: last.destination,
            source_attribute: primary_key,
            destination_attribute: primary_key,
            domain: last.domain
          }

          last
          |> through_step_query(source_query, related_query,
            accessing_from: %{source: relationship.source, name: relationship.name},
            read_action: {related_query.action.name, related_query.arguments}
          )
          |> apply_through_step_wrapper_filters(
            step_filters,
            [last.source],
            source_query,
            related_query.resource
          )
          |> authorize_through_step(source_query, relationship.name)
          |> case do
            {:ok, step_query} -> {:ok, [{step_query, primary_key, primary_key, hop}]}
            {:error, error} -> {:error, error}
          end

        _ ->
          raise ArgumentError,
                "`#{inspect(last.source)}.#{last.name}` has a limit or a filter that uses " <>
                  "`parent/1`, which isn't supported at the end of the through path of " <>
                  "`#{inspect(relationship.source)}.#{relationship.name}` because " <>
                  "#{inspect(last.destination)} has a composite primary key."
      end
    else
      {:ok, []}
    end
  end

  # Only the terminal query has the outer relationship's source as its parent.
  defp destination_wrapper_filters(wrappers) do
    Enum.filter(wrappers, fn {wrapper, starts_at_root?, _parent_depth} ->
      !is_nil(wrapper.filter) &&
        (starts_at_root? || !Ash.Filter.has_parent_expr?(wrapper.filter))
    end)
  end

  defp apply_through_step_wrapper_filters(
         query,
         wrapper_filters,
         parent_stack,
         source_query,
         destination
       ) do
    {ancestor_filters, local_filters} =
      wrapper_filters
      |> Enum.reject(fn {wrapper, _, _} -> is_nil(wrapper.filter) end)
      |> Enum.split_with(fn {wrapper, _, parent_depth} ->
        parent_depth > 0 && Ash.Filter.has_parent_expr?(wrapper.filter)
      end)

    query = apply_through_wrapper_filters(query, local_filters, parent_stack, source_query)

    case ancestor_filters do
      [] ->
        query

      [{wrapper, _, _} | _] ->
        if Ash.DataLayer.data_layer_can?(destination, :through_relationship_ancestor_filters) do
          filters =
            Enum.map(ancestor_filters, fn {wrapper, _, parent_depth} ->
              {parent_depth,
               through_wrapper_filter(wrapper, [wrapper.source], query, source_query)}
            end)

          Ash.Query.set_context(query, %{data_layer: %{through_ancestor_filters: filters}})
        else
          Ash.Query.add_error(
            query,
            "Cannot bind parent/1 in nested through filter #{inspect(wrapper.source)}.#{wrapper.name} across multiple hops."
          )
        end
    end
  end

  defp apply_through_wrapper_filters(query, wrapper_filters, parent_stack, source_query \\ nil) do
    Enum.reduce(wrapper_filters, query, fn {wrapper, _, _}, query ->
      filter = through_wrapper_filter(wrapper, parent_stack, query, source_query)
      Ash.Query.do_filter(query, filter, parent_stack: parent_stack)
    end)
  end

  defp through_wrapper_filter(wrapper, parent_stack, query, source_query) do
    filter =
      if source_query do
        Ash.Expr.fill_template(wrapper.filter,
          actor: source_query.context[:private][:actor],
          tenant: source_query.to_tenant,
          args: source_query.arguments,
          context: query.context
        )
      else
        wrapper.filter
      end

    RelatedAuthorization.trusted_filter(wrapper.destination, filter, parent_stack)
  end

  defp authorize_through_step(%{valid?: false, errors: errors}, _source_query, path) do
    {:error, through_step_error(errors, path)}
  end

  defp authorize_through_step(step_query, source_query, path) do
    if source_query.context[:private][:authorize?] &&
         Ash.Actions.Helpers.authorizers?(step_query) do
      case Ash.can(
             step_query,
             source_query.context[:private][:actor],
             return_forbidden_error?: true,
             pre_flight?: false,
             alter_source?: true,
             run_queries?: false,
             base_query: step_query
           ) do
        {:ok, true} -> {:ok, step_query}
        {:ok, true, authorized_query} -> {:ok, authorized_query}
        {:ok, false, error} -> {:error, through_step_error(error, path)}
        {:error, error} -> {:error, through_step_error(error, path)}
      end
    else
      {:ok, step_query}
    end
  end

  defp through_step_error(error, path) do
    error
    |> Ash.Error.to_error_class()
    |> Ash.Error.set_path(path)
  end

  # The query for the records `relationship` arrives at, partway along a through path.
  defp through_step_query(relationship, source_query, related_query, opts) do
    read_action_relationship = opts[:read_action_relationship] || relationship

    {action, arguments} =
      opts[:read_action] ||
        {relationship_read_action_name(read_action_relationship),
         relationship_read_action_arguments(read_action_relationship)}

    relationship.destination
    |> Ash.Query.new()
    |> Ash.Query.set_tenant(source_query.tenant)
    |> Ash.Query.set_context(%{
      accessing_from:
        opts[:accessing_from] || %{source: relationship.source, name: relationship.name},
      shared: source_query.context[:shared] || %{}
    })
    |> Ash.Query.set_context(relationship.context)
    |> Ash.Query.for_read(
      action,
      arguments,
      authorize?: source_query.context[:private][:authorize?],
      actor: source_query.context[:private][:actor],
      tenant: source_query.tenant,
      tracer: source_query.context[:private][:tracer],
      domain: relationship.domain || related_query.domain
    )
    |> Ash.Query.do_filter(
      RelatedAuthorization.trusted_filter(
        relationship.destination,
        relationship.filter,
        [relationship.source]
      ),
      parent_stack: [relationship.source]
    )
    |> hydrate_refs(
      source_query.context[:private][:actor],
      relationship.source,
      source_query.arguments
    )
    |> clear_lateral_join_source()
    |> limit_through_step(relationship)
  end

  # A step's sort only decides which records its limit or offset keeps.
  defp limit_through_step(query, relationship) do
    limit = relationship_limit(relationship)

    if limit || Map.get(relationship, :offset) do
      query
      |> Ash.Query.sort(
        RelatedAuthorization.trusted_sort(relationship.destination, relationship.sort)
      )
      |> Ash.Query.default_sort(
        RelatedAuthorization.trusted_sort(relationship.destination, relationship.default_sort)
      )
      |> Ash.Query.limit(limit)
      |> apply_relationship_offset(relationship)
    else
      query
    end
  end

  # The most records a relationship relates to each source record.
  defp relationship_limit(relationship) do
    cond do
      relationship.cardinality == :one && Map.get(relationship, :from_many?) -> 1
      Map.get(relationship, :limit) -> relationship.limit
      true -> nil
    end
  end

  defp do_fetch_related_records(
         query,
         records,
         %{manual: {module, opts}} = relationship,
         related_query,
         last?
       ) do
    parent_stack = [
      query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
    ]

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        result =
          Ash.Resource.ManualRelationship.load(
            module,
            records,
            opts,
            %Ash.Resource.ManualRelationship.Context{
              relationship: relationship,
              source_context: query.context,
              query:
                related_query
                |> Ash.Query.sort(
                  RelatedAuthorization.trusted_sort(relationship.destination, relationship.sort)
                )
                |> Ash.Query.do_filter(
                  RelatedAuthorization.trusted_filter(
                    relationship.destination,
                    relationship.filter,
                    parent_stack
                  )
                )
                |> Map.put(:load, [])
                |> Ash.Query.set_context(%{
                  accessing_from: %{source: relationship.source, name: relationship.name},
                  parent_stack: parent_stack
                }),
              actor: related_query.context[:private][:actor],
              authorize?: related_query.context[:private][:authorize?],
              tracer: related_query.context[:private][:tracer],
              domain: related_query.domain,
              tenant: related_query.tenant
            }
          )
          |> case do
            {:ok, result} -> {:ok, result}
            {:error, error} -> {:error, error}
          end
          |> case do
            {:ok, result_records} ->
              result_records
              |> normalize_manual_results(records, relationship)
              |> Enum.with_index()
              |> Enum.flat_map(fn {value, index} ->
                value
                |> List.wrap()
                |> Enum.map(&Ash.Resource.put_metadata(&1, :manual_key, index))
              end)
              |> Ash.load(related_query,
                domain: related_query.domain,
                actor: related_query.context[:private][:actor],
                authorize?: related_query.context[:private][:authorize?],
                tenant: related_query.tenant
              )
              |> case do
                {:ok, results} ->
                  results
                  |> regroup_manual_results(relationship, Enum.count(records))
                  |> paginate_manual_relationships(records, relationship, related_query)

                {:error, error} ->
                  {:error, error}
              end

            {:error, error} ->
              {:error, error}
          end

        {relationship, related_query, result}
      end
    )
  end

  defp do_fetch_related_records(
         query,
         records,
         %{no_attributes?: true} = relationship,
         related_query,
         last?
       ) do
    parent_stack = [
      query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
    ]

    # A prepared through plan already supplies the parent to the destination query.
    needs_per_record_iteration? =
      is_nil(related_query.context[:data_layer][:lateral_join_source]) &&
        load_has_parent_expr?(relationship, related_query)

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        result =
          if needs_per_record_iteration? do
            # Iterate per-record, resolving parent expressions for each
            do_per_record_no_attributes_load(
              records,
              relationship,
              related_query,
              parent_stack,
              query
            )
          else
            related_query
            |> select_destination_attribute(relationship)
            |> Ash.Query.set_context(%{
              accessing_from: %{source: relationship.source, name: relationship.name},
              parent_stack: parent_stack
            })
            |> then(fn query ->
              if relationship.cardinality == :one && Map.get(relationship, :from_many?) do
                Ash.Query.limit(query, 1)
              else
                query
              end
            end)
            |> apply_relationship_offset(relationship)
            |> then(fn query ->
              if is_list(query.page) && query.context[:data_layer][:lateral_join_source] do
                Ash.Actions.Read.read_and_return_unpaged(query, nil,
                  authorize_with: relationship.authorize_read_with
                )
              else
                Ash.Actions.Read.unpaginated_read(query, nil,
                  authorize_with: relationship.authorize_read_with
                )
              end
            end)
          end

        {relationship, related_query, result}
      end
    )
  end

  defp do_fetch_related_records(
         query,
         _records,
         relationship,
         %{context: %{data_layer: %{lateral_join_source: {_, _}}}} = related_query,
         last?
       ) do
    parent_stack = [
      query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
    ]

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        result =
          related_query
          |> select_destination_attribute(relationship)
          |> Ash.Query.set_context(%{
            accessing_from: %{source: relationship.source, name: relationship.name},
            parent_stack: parent_stack
          })
          |> Ash.Actions.Read.read_and_return_unpaged(nil,
            authorize_with: relationship.authorize_read_with
          )

        {relationship, related_query, result}
      end
    )
  end

  defp do_fetch_related_records(
         query,
         records,
         %{type: :many_to_many} = relationship,
         related_query,
         last?
       ) do
    record_ids =
      Enum.map(records, fn record ->
        Map.get(record, relationship.source_attribute)
      end)

    join_relationship =
      Ash.Resource.Info.relationship(relationship.source, relationship.join_relationship)

    parent_stack = [
      query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
    ]

    join_query =
      relationship.through
      |> Ash.Query.filter(^ref(relationship.source_attribute_on_join_resource) in ^record_ids)
      |> Ash.Query.do_filter(
        RelatedAuthorization.trusted_filter(
          relationship.through,
          join_relationship.filter,
          parent_stack
        ),
        parent_stack: parent_stack
      )
      |> Ash.Query.set_context(%{
        accessing_from: %{source: relationship.source, name: relationship.join_relationship},
        parent_stack: parent_stack,
        shared: query.context[:shared] || %{}
      })
      |> Ash.Query.select(
        [
          relationship.source_attribute_on_join_resource,
          relationship.destination_attribute_on_join_resource
        ] ++ Ash.Resource.Info.primary_key(join_relationship.destination)
      )
      |> Ash.Query.for_read(
        join_relationship.read_action ||
          Ash.Resource.Info.primary_action!(relationship.through, :read).name,
        relationship_read_action_arguments(join_relationship),
        authorize?: related_query.context[:private][:authorize?],
        actor: related_query.context[:private][:actor],
        tracer: related_query.context[:private][:tracer],
        tenant: related_query.tenant,
        domain:
          Ash.Domain.Info.related_domain(
            related_query,
            join_relationship,
            related_query.domain
          )
      )
      |> Ash.Query.sort(
        RelatedAuthorization.trusted_sort(relationship.through, join_relationship.sort)
      )
      |> Ash.Query.set_context(join_relationship.context)
      |> then(fn q ->
        if join_relationship.limit do
          Ash.Query.limit(q, join_relationship.limit)
        else
          q
        end
      end)

    related_query =
      if related_query.page && !Ash.Actions.Sort.sorting_on_identity?(related_query) do
        Ash.Query.sort(related_query, Ash.Resource.Info.primary_key(related_query.resource))
      else
        related_query
      end

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        destination_query =
          related_query
          |> select_destination_attribute(relationship)
          |> Ash.Query.sort(
            RelatedAuthorization.trusted_sort(relationship.destination, relationship.sort)
          )
          |> Ash.Query.do_filter(
            RelatedAuthorization.trusted_filter(
              relationship.destination,
              relationship.filter,
              parent_stack
            ),
            parent_stack: parent_stack
          )
          |> Ash.Query.set_context(%{
            accessing_from: %{source: relationship.source, name: relationship.name},
            parent_stack: parent_stack
          })
          |> Map.put(:page, nil)

        result =
          if Ash.Filter.has_parent_expr?(join_query.filter) ||
               Ash.Filter.has_parent_expr?(destination_query.filter) do
            read_relationship_by_parent(records, fn record ->
              source_values = [Map.get(record, relationship.source_attribute)]

              with {:ok, parent_join_query} <- resolve_parent_in_query(join_query, record),
                   {:ok, parent_destination_query} <-
                     resolve_parent_in_query(destination_query, record) do
                # The attachment step applies the destination's offset and limit to each group.
                parent_destination_query =
                  Ash.Query.unset(parent_destination_query, [:limit, :offset])

                parent_join_query
                |> Ash.Query.filter(
                  ^ref(relationship.source_attribute_on_join_resource) in ^source_values
                )
                |> read_many_to_many(parent_destination_query, relationship)
              end
            end)
          else
            read_many_to_many(join_query, destination_query, relationship)
          end

        {relationship, related_query, result}
      end
    )
  end

  defp do_fetch_related_records(query, records, relationship, related_query, last?) do
    destination_attributes = Enum.map(records, &Map.get(&1, relationship.source_attribute))

    parent_stack = [
      query.resource | Ash.Actions.Read.parent_stack_from_context(query.context)
    ]

    Ash.Actions.Read.AsyncLimiter.async_or_inline(
      related_query,
      Ash.Context.to_opts(related_query.context),
      last?,
      fn ->
        result =
          if Ash.Filter.has_parent_expr?(related_query.filter) do
            read_attribute_relationship_by_parent(
              records,
              relationship,
              related_query,
              parent_stack
            )
          else
            read_attribute_relationship(
              related_query,
              relationship,
              destination_attributes,
              parent_stack
            )
          end

        {relationship, related_query, result}
      end
    )
  end

  defp read_many_to_many(join_query, destination_query, relationship) do
    with {:ok, join_records} <- Ash.Actions.Read.unpaginated_read(join_query, nil) do
      # Stitch by the destination type's comparable key, while preserving the
      # raw destination values for the query's membership filter.
      to_key =
        key_fn_for_type(
          Ash.Resource.Info.attribute(
            relationship.destination,
            relationship.destination_attribute
          ).type
        ) || (& &1)

      {join_id_mapping, destination_ids} =
        Enum.reduce(join_records, {%{}, MapSet.new()}, fn join_record, {mapping, ids} ->
          destination_value =
            Map.get(join_record, relationship.destination_attribute_on_join_resource)

          source_value = Map.get(join_record, relationship.source_attribute_on_join_resource)

          {
            Map.update(mapping, to_key.(destination_value), [source_value], &[source_value | &1]),
            MapSet.put(ids, destination_value)
          }
        end)

      with {:ok, records} <-
             destination_query
             |> Ash.Query.filter(^ref(relationship.destination_attribute) in ^destination_ids)
             |> Ash.Actions.Read.unpaginated_read(nil,
               authorize_with: relationship.authorize_read_with
             ) do
        {:ok,
         Enum.flat_map(records, fn record ->
           join_id_mapping
           |> Map.get(to_key.(Map.get(record, relationship.destination_attribute)), [])
           |> Enum.map(&Map.put(record, :__lateral_join_source__, &1))
         end)}
      end
    end
  end

  defp read_attribute_relationship(
         related_query,
         relationship,
         destination_attributes,
         parent_stack
       ) do
    related_query
    |> select_destination_attribute(relationship)
    |> Ash.Query.filter(^ref(relationship.destination_attribute) in ^destination_attributes)
    |> Ash.Query.unset([:limit, :offset, :distinct, :distinct_sort, :page])
    |> Ash.Query.set_context(%{
      accessing_from: %{source: relationship.source, name: relationship.name},
      parent_stack: parent_stack
    })
    |> Ash.Actions.Read.unpaginated_read(nil,
      authorize_with: relationship.authorize_read_with
    )
  end

  defp read_attribute_relationship_by_parent(records, relationship, related_query, parent_stack) do
    read_relationship_by_parent(records, fn record ->
      with {:ok, query} <- resolve_parent_in_query(related_query, record) do
        read_attribute_relationship(
          query,
          relationship,
          [Map.get(record, relationship.source_attribute)],
          parent_stack
        )
      end
    end)
  end

  # Without a lateral join, keep results separate even when parents share a join value.
  defp read_relationship_by_parent(records, read) do
    records
    |> Enum.reduce_while({:ok, []}, fn record, {:ok, groups} ->
      case read.(record) do
        {:ok, related_records} -> {:cont, {:ok, [related_records | groups]}}
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
    |> case do
      {:ok, groups} -> {:ok, {:per_record, Enum.reverse(groups)}}
      error -> error
    end
  end

  defp resolve_parent_in_query(query, record) do
    opts = Ash.Scope.to_opts(query.context, domain: query.domain, tenant: query.tenant)

    with {:ok, filter} <- resolve_parent_in_filter(query.filter, record, record.__struct__, opts) do
      {:ok, %{query | filter: filter}}
    end
  end

  defp uses_relationship_read_action?(%{read_action: nil, destination: destination}, name) do
    match?(%{name: ^name}, Ash.Resource.Info.primary_action(destination, :read))
  end

  defp uses_relationship_read_action?(relationship, name), do: relationship.read_action == name

  defp relationship_read_action_name(relationship) do
    relationship.read_action ||
      Ash.Resource.Info.primary_action!(relationship.destination, :read).name
  end

  defp relationship_read_action_arguments(relationship, provided_arguments \\ %{}) do
    relationship
    |> Map.get(:read_action_arguments, %{})
    |> Map.merge(provided_arguments)
  end

  defp related_query_arguments(%Ash.Query{arguments: arguments}), do: arguments
  defp related_query_arguments(_), do: %{}

  defp do_per_record_no_attributes_load(
         records,
         relationship,
         related_query,
         parent_stack,
         _source_query
       ) do
    primary_key = Ash.Resource.Info.primary_key(relationship.source)

    records
    |> Enum.reduce_while({:ok, []}, fn record, {:ok, acc} ->
      # Resolve parent expressions using this record's values
      resolved_filter =
        if related_query.filter do
          resolve_parent_in_filter(related_query.filter, record, relationship.source)
        else
          {:ok, nil}
        end

      case resolved_filter do
        {:ok, resolved_filter} ->
          per_record_query =
            related_query
            |> Map.put(:filter, resolved_filter)
            |> select_destination_attribute(relationship)
            |> Ash.Query.set_context(%{
              accessing_from: %{source: relationship.source, name: relationship.name},
              parent_stack: parent_stack
            })
            |> then(fn query ->
              if relationship.cardinality == :one && Map.get(relationship, :from_many?) do
                Ash.Query.limit(query, 1)
              else
                query
              end
            end)
            |> apply_relationship_offset(relationship)

          case Ash.Actions.Read.unpaginated_read(per_record_query, nil,
                 authorize_with: relationship.authorize_read_with
               ) do
            {:ok, results} ->
              # Tag results with the source record's primary key
              tagged_results =
                Enum.map(results, fn result ->
                  Map.put(result, :__lateral_join_source__, Map.take(record, primary_key))
                end)

              {:cont, {:ok, tagged_results ++ acc}}

            {:error, error} ->
              {:halt, {:error, error}}
          end

        {:error, error} ->
          {:halt, {:error, error}}
      end
    end)
  end

  @doc false
  def resolve_parent_in_filter(filter, parent_record, source_resource, opts \\ []) do
    {:ok,
     Ash.Filter.map(filter, fn
       %Ash.Query.Parent{expr: expr} ->
         case Ash.Expr.eval(expr,
                record: parent_record,
                resource: source_resource,
                domain: opts[:domain],
                actor: opts[:actor],
                tenant: opts[:tenant],
                unknown_on_unknown_refs?: Keyword.get(opts, :unknown_on_unknown_refs?, true)
              ) do
           {:ok, value} ->
             value

           other ->
             throw({:resolve_parent_error, other})
         end

       other ->
         other
     end)}
  catch
    {:resolve_parent_error, {:error, error}} ->
      {:error, error}

    {:resolve_parent_error, _other} ->
      {:error,
       "could not resolve a `parent/1` expression in a filter; the referenced " <>
         "parent field(s) must be selected on the source query"}
  end

  @doc false
  # Cascades query a relationship for many source records at once, with no parent
  # binding. This resolves the `parent()` references once for each record, and records
  # with equal resolved filters share one clause. It returns an error when one query for
  # all the source records cannot select the same rows as a query for each of them.
  def filter_by_parents(query, relationship, records) do
    with :ok <- check_one_query_for_all_parents(query, relationship, records),
         {:ok, groups} <- group_by_resolved_filter(query.filter, relationship, records) do
      filter =
        Enum.reduce(groups, false, fn {resolved, group}, acc ->
          expr(^acc or ^group_filter(relationship, resolved, group))
        end)

      # `related_query/4` makes a parent-filtered query a lateral join of its source. With
      # the parents resolved, the query does not need that, and SQL data layers cannot use
      # a lateral join query for a bulk update or destroy.
      query =
        %{query | filter: nil}
        |> Ash.Query.do_filter(filter)
        |> Ash.Query.set_context(%{data_layer: %{lateral_join_source: nil}})

      {:ok, query}
    end
  end

  # Only the lateral join applies a through path or a manual relationship. A limit, an
  # offset and a distinct apply to each source record, so they need it too when there is
  # more than one.
  defp check_one_query_for_all_parents(query, relationship, records) do
    cond do
      is_list(Map.get(relationship, :through)) ->
        cannot_filter_by_parents("the relationship has a through path")

      Map.get(relationship, :manual) ->
        cannot_filter_by_parents("the relationship is manual")

      sort_has_parent_expr?(query) ->
        cannot_filter_by_parents("the relationship sort references `parent/1`")

      match?([_, _ | _], records) and
          (not is_nil(query.limit) or query.offset not in [nil, 0] or
             query.distinct not in [nil, []]) ->
        cannot_filter_by_parents(
          "the relationship has a limit, offset or distinct, and there is more than one source record"
        )

      true ->
        :ok
    end
  end

  defp cannot_filter_by_parents(reason) do
    {:error,
     Ash.Error.to_ash_error(
       "could not resolve the `parent/1` expressions of a relationship without a parent binding: " <>
         reason
     )}
  end

  defp group_by_resolved_filter(filter, relationship, records) do
    Enum.reduce_while(records, {:ok, %{}}, fn record, {:ok, groups} ->
      with {:ok, resolved} <- resolve_parent_in_filter(filter, record, relationship.source),
           false <- Ash.Filter.has_parent_expr?(resolved) do
        {:cont, {:ok, Map.update(groups, resolved, [record], &[record | &1])}}
      else
        true ->
          {:halt,
           {:error,
            Ash.Error.to_ash_error(
              "could not resolve a nested `parent/1` expression in a relationship filter"
            )}}

        {:error, error} ->
          {:halt, {:error, Ash.Error.to_ash_error(error)}}
      end
    end)
  end

  defp group_filter(%{no_attributes?: true}, resolved, _records), do: resolved.expression

  defp group_filter(relationship, resolved, records) do
    values = Enum.map(records, &Map.get(&1, relationship.source_attribute))

    expr(^ref(relationship.destination_attribute) in ^values and ^resolved.expression)
  end

  defp sort_has_parent_expr?(%Ash.Query{resource: resource, sort: sort, context: context}) do
    case Ash.Actions.Sort.process(resource, sort, %{}, context) do
      {:ok, sort} -> has_parent_expr_in_sort?(sort)
      _ -> false
    end
  end

  defp regroup_manual_results(records, %{cardinality: :many}, count) do
    indexed_records =
      Enum.group_by(records, & &1.__metadata__.manual_key, &delete_manual_key/1)

    Enum.map(0..max(count - 1, 0), fn index ->
      Map.get(indexed_records, index, [])
    end)
  end

  defp regroup_manual_results(records, %{cardinality: :one}, count) do
    indexed_records =
      Map.new(records, fn record ->
        {record.__metadata__.manual_key, delete_manual_key(record)}
      end)

    Enum.map(0..max(count - 1, 0), fn index ->
      Map.get(indexed_records, index)
    end)
  end

  defp delete_manual_key(record) do
    Map.update!(record, :__metadata__, &Map.delete(&1, :manual_key))
  end

  defp normalize_manual_results(result_records, [%resource{} | _] = records, relationship)
       when is_map(result_records) do
    default =
      case relationship.cardinality do
        :one ->
          nil

        :many ->
          []
      end

    if Ash.Resource.Info.primary_key_simple_equality?(resource) do
      pkey = Ash.Resource.Info.primary_key(resource)

      single_match? =
        case pkey do
          [_] -> true
          _ -> false
        end

      Enum.map(records, fn record ->
        value =
          if single_match? do
            case Map.fetch(result_records, Map.get(record, Enum.at(pkey, 0))) do
              {:ok, value} -> {:ok, value}
              :error -> Map.fetch(result_records, Map.take(record, pkey))
            end
          else
            Map.fetch(result_records, Map.take(record, pkey))
          end

        case value do
          {:ok, result} ->
            result

          :error ->
            default
        end
      end)
    else
      pkey = Ash.Resource.Info.primary_key(resource)

      case pkey do
        [pkey_key] ->
          Enum.map(records, fn record ->
            pkey_values = Map.take(record, pkey)

            value =
              Enum.find_value(result_records, fn {key, value} ->
                if is_map(key) do
                  if resource.primary_key_matches?(key, pkey_values) do
                    {:ok, value}
                  end
                else
                  if resource.primary_key_matches?(%{pkey_key => key}, pkey_values) do
                    {:ok, value}
                  end
                end
              end) || :error

            case value do
              {:ok, result} ->
                result

              :error ->
                default
            end
          end)

        _pkeys ->
          Enum.map(records, fn record ->
            pkey_values = Map.take(record, pkey)

            value =
              Enum.find_value(result_records, fn {key, value} ->
                if resource.primary_key_matches?(key, pkey_values) do
                  {:ok, value}
                end
              end) || :error

            case value do
              {:ok, result} ->
                result

              :error ->
                default
            end
          end)
      end
    end
  end

  defp normalize_manual_results(result_records, _records, _relationship) do
    result_records
  end

  defp select_destination_attribute(related_query, relationship) do
    if Map.get(relationship, :no_attributes?) ||
         !Ash.Resource.Info.attribute(
           relationship.destination,
           relationship.destination_attribute
         ) do
      related_query
    else
      Ash.Query.ensure_selected(related_query, [relationship.destination_attribute])
    end
  end

  defp do_attach_related_records(
         [%resource{} | _] = records,
         relationship,
         related_records,
         {:lazy, _related_query}
       ) do
    pkey = Ash.Resource.Info.primary_key(resource)
    pkey_to_key = pkey_normalizer(resource, pkey)

    if pkey_to_key do
      records_by_pkey =
        Enum.reduce(related_records, %{}, fn related, acc ->
          Enum.reduce(related.__metadata__.__lazy_join_sources__, acc, fn source, acc ->
            Map.update(acc, pkey_to_key.(source), [related], &[related | &1])
          end)
        end)

      Enum.map(records, fn record ->
        record_pkey = pkey_to_key.(Map.take(record, pkey))

        related = Enum.reverse(Map.get(records_by_pkey, record_pkey, []))

        related =
          case relationship.cardinality do
            :many ->
              related

            :one ->
              case related do
                [related_record] ->
                  related_record

                [] ->
                  nil

                [related_record | _] ->
                  # 4.0
                  Logger.warning("""
                  Got more than one result while loading relationship `#{inspect(relationship.source)}.#{relationship.name}`.

                  In the future this will be an error. If you have a `has_one` relationship that could produce multiple
                  related records, you must specify `from_many? true` on the relationship, *or* specify a `sort` (which
                  implicitly sets `from_many?` to `true`.
                  """)

                  related_record
              end
          end

        case Map.get(record, relationship.name) do
          %Ash.ForbiddenField{} -> record
          %Ash.NotLoaded{} -> record
          _ -> Map.put(record, relationship.name, related)
        end
      end)
    else
      Enum.map(records, fn record ->
        related =
          Enum.filter(related_records, fn related_record ->
            Enum.any?(
              related_record.__metadata__.__lazy_join_sources__,
              &resource.primary_key_matches?(&1, record)
            )
          end)

        related =
          case relationship.cardinality do
            :many ->
              related

            :one ->
              case related do
                [related_record] ->
                  related_record

                [] ->
                  nil

                [related_record | _] ->
                  # 4.0
                  Logger.warning("""
                  Got more than one result while loading relationship `#{inspect(relationship.source)}.#{relationship.name}`.

                  In the future this will be an error. If you have a `has_one` relationship that could produce multiple
                  related records, you must specify `from_many? true` on the relationship, *or* specify a `sort` (which
                  implicitly sets `from_many?` to `true`.
                  """)

                  related_record
              end
          end

        case Map.get(record, relationship.name) do
          %Ash.ForbiddenField{} -> record
          %Ash.NotLoaded{} -> record
          _ -> Map.put(record, relationship.name, related)
        end
      end)
    end
  end

  defp do_attach_related_records(
         [_ | _] = records,
         relationship,
         %Ash.Page.Unpaged{} = unpaged,
         %{context: %{data_layer: %{lateral_join_source: {_records, lateral_join_source_path}}}} =
           related_query
       ) do
    %Ash.Page.Unpaged{
      related_records: related_records,
      opts: opts,
      more_by_source: more_by_source
    } = unpaged

    attach_fun =
      if relationship.cardinality == :many do
        fn record, relationship_name, value ->
          count_key =
            Ash.Actions.Read.paginated_relationship_count_aggregate_name(relationship.name)

          # Retrieve the count (if present) while deleting it from the record aggregates
          {count, record} = pop_in(record.aggregates[count_key])

          # We scope the lateral join to the specific record, so that next runs of rerun
          # just fetch the entries related to this record
          related_query =
            Ash.Query.set_context(related_query, %{
              data_layer: %{lateral_join_source: {[record], lateral_join_source_path}},
              pagination_more_by_source: more_by_source
            })

          page =
            Ash.Actions.Read.to_page(
              value,
              related_query.action,
              count,
              related_query.sort,
              related_query,
              related_query,
              opts
            )

          attach_related(record, relationship_name, page)
        end
      else
        &attach_related/3
      end

    attach_lateral_join_related_records(
      records,
      relationship,
      related_records,
      attach_fun
    )
  end

  defp do_attach_related_records(
         [_ | _] = records,
         relationship,
         related_records,
         %{context: %{data_layer: %{lateral_join_source: {_, _}}}}
       ) do
    attach_lateral_join_related_records(records, relationship, related_records)
  end

  defp do_attach_related_records(records, relationship, {:per_record, groups}, related_query) do
    Enum.zip_with(records, groups, fn record, related_records ->
      [record] = do_attach_related_records([record], relationship, related_records, related_query)
      record
    end)
  end

  defp do_attach_related_records(
         records,
         %{type: :many_to_many} = relationship,
         related_records,
         related_query
       ) do
    do_attach_related_records(
      records,
      relationship,
      related_records,
      Ash.Query.set_context(related_query, %{data_layer: %{lateral_join_source: {nil, nil}}})
    )
    |> Enum.map(fn row ->
      Map.update!(row, relationship.name, fn related_records ->
        apply_runtime_query_operations(
          row,
          relationship,
          related_records,
          related_query
        )
      end)
    end)
  end

  defp do_attach_related_records(
         records,
         %{manual: {_module, _opts}} = relationship,
         values,
         _related_query
       ) do
    default =
      case relationship.cardinality do
        :one -> nil
        :many -> []
      end

    records
    |> Enum.zip_with(values, fn
      record, nil ->
        Map.put(record, relationship.name, default)

      record, value ->
        Map.put(record, relationship.name, value)
    end)
  end

  defp do_attach_related_records(
         records,
         %{no_attributes?: true} = relationship,
         related_records,
         _related_query
       ) do
    # Check if related records have __lateral_join_source__ SET (not just the key existing)
    # All Ash resource structs have the __lateral_join_source__ key defined,
    # but the value is nil unless it was actually set by a lateral join operation
    has_lateral_join_source? =
      case related_records do
        [first | _] -> not is_nil(first.__lateral_join_source__)
        _ -> false
      end

    if has_lateral_join_source? do
      # Use lateral join attachment logic
      attach_lateral_join_related_records(records, relationship, related_records)
    else
      # Original behavior: assign all related records to all source records
      Enum.map(records, fn record ->
        case relationship.cardinality do
          :many ->
            Map.put(record, relationship.name, related_records)

          :one ->
            related_record =
              case related_records do
                [related_record] ->
                  related_record

                [] ->
                  nil

                [related_record | _] ->
                  # 4.0
                  Logger.warning("""
                  Got more than one result while loading relationship `#{inspect(relationship.source)}.#{relationship.name}`.

                  In the future this will be an error. If you have a `has_one` relationship that could produce multiple
                  related records, you must specify `from_many? true` on the relationship, *or* specify a `sort` (which
                  implicitly sets `from_many?` to `true`.
                  """)

                  related_record
              end

            Map.put(record, relationship.name, related_record)
        end
      end)
    end
  end

  defp do_attach_related_records(records, relationship, related_records, related_query) do
    attribute = Ash.Resource.Info.attribute(relationship.source, relationship.source_attribute)
    to_key = key_fn_for_type(attribute.type)

    related =
      if to_key do
        Enum.group_by(related_records, &to_key.(Map.get(&1, relationship.destination_attribute)))
      else
        related_records
      end

    default =
      if relationship.cardinality == :one do
        nil
      else
        []
      end

    if to_key do
      Enum.map(records, fn record ->
        value = to_key.(Map.get(record, relationship.source_attribute))

        if relationship.cardinality == :many do
          Map.put(
            record,
            relationship.name,
            apply_runtime_query_operations(
              record,
              relationship,
              Map.get(related, value) || default,
              related_query
            )
          )
        else
          related_records =
            case Map.fetch(related, value) do
              :error ->
                []

              {:ok, records} ->
                List.wrap(records)
            end

          related_records =
            apply_runtime_query_operations(
              record,
              relationship,
              related_records,
              related_query
            )

          related_record =
            case related_records do
              [] ->
                nil

              [single] ->
                single

              [single | _] ->
                # 4.0
                Logger.warning("""
                Got more than one result while loading relationship `#{inspect(relationship.source)}.#{relationship.name}`.

                In the future this will be an error. If you have a `has_one` relationship that could produce multiple
                related records, you must specify `from_many? true` on the relationship, *or* specify a `sort` (which
                implicitly sets `from_many?` to `true`.
                """)

                single
            end

          Map.put(
            record,
            relationship.name,
            related_record
          )
        end
      end)
    else
      Enum.map(records, fn record ->
        value = Map.get(record, relationship.source_attribute)

        if relationship.cardinality == :many do
          related
          |> Enum.filter(fn result ->
            destination_value = Map.get(result, relationship.destination_attribute)

            Ash.Type.equal?(attribute.type, value, destination_value, attribute.constraints)
          end)
          |> then(fn result ->
            result =
              apply_runtime_query_operations(record, relationship, {:ok, result}, related_query)

            put_result(record, result, relationship.name, default)
          end)
        else
          related
          |> Enum.find_value(:error, fn result ->
            destination_value = Map.get(result, relationship.destination_attribute)

            if Ash.Type.equal?(attribute.type, value, destination_value, attribute.constraints) do
              {:ok, result}
            end
          end)
          |> then(fn result ->
            result =
              apply_runtime_query_operations(record, relationship, result, related_query)

            put_result(record, result, relationship.name, default)
          end)
        end
      end)
    end
  end

  defp paginate_manual_relationships(values, records, %{cardinality: :many} = relationship, query)
       when is_list(query.page) do
    query =
      if Ash.Actions.Sort.sorting_on_identity?(query) do
        query
      else
        Ash.Query.sort(
          query,
          query.action.pagination.stable_sort || Ash.Resource.Info.primary_key(query.resource)
        )
      end

    # Loading the manual results clears the sort used for their keysets.
    # Rebuild them and paginate each parent's results with the original query.
    {:ok,
     Enum.zip_with(values, records, fn value, record ->
       value
       |> Ash.Actions.Sort.runtime_sort(query.sort, domain: query.domain)
       |> Ash.Page.Keyset.data_with_keyset(query.resource, query.sort)
       |> apply_runtime_pagination(record, relationship, query)
     end)}
  rescue
    error in Ash.Error.Page.InvalidKeyset -> {:error, error}
  end

  defp paginate_manual_relationships(values, _records, _relationship, _query), do: {:ok, values}

  defp apply_runtime_query_operations(record, relationship, {:ok, value}, related_query) do
    {:ok, apply_runtime_query_operations(record, relationship, value, related_query)}
  end

  defp apply_runtime_query_operations(_record, _relationship, :error, _related_query), do: :error

  defp apply_runtime_query_operations(_record, _relationship, empty, _related_query)
       when empty in [nil, []],
       do: empty

  defp apply_runtime_query_operations(record, relationship, value, related_query)
       when not is_list(value) do
    record |> apply_runtime_query_operations(relationship, [value], related_query) |> Enum.at(0)
  end

  defp apply_runtime_query_operations(record, relationship, value, related_query) do
    value
    |> apply_runtime_offset(related_query)
    |> apply_runtime_limit(related_query)
    |> apply_runtime_pagination(record, relationship, related_query)
  end

  defp apply_runtime_pagination(
         value,
         source_record,
         relationship,
         %{page: page_opts} = related_query
       )
       when not is_nil(page_opts) do
    pagination_type =
      cond do
        related_query.action.pagination.keyset? && (page_opts[:before] || page_opts[:after]) ->
          :keyset

        page_opts[:offset] ->
          :offset

        related_query.action.pagination.offset? && related_query.action.pagination.keyset? ->
          Application.get_env(:ash, :default_page_type, :offset)

        related_query.action.pagination.offset? ->
          :offset

        true ->
          :keyset
      end

    count =
      Map.get(source_record.aggregates, "__paginated_#{relationship.name}_count__") ||
        if(page_opts[:count], do: length(value))

    limit =
      page_opts[:limit] ||
        related_query.action.pagination.default_limit ||
        related_query.action.pagination.max_page_size || 250

    value =
      if pagination_type == :keyset && (page_opts[:before] || page_opts[:after]) do
        after_or_before =
          if page_opts[:before] do
            :before
          else
            :after
          end

        # Apparently dialyzer hated me trying to write this as a *with* statement???
        # giving up and making it a case statement because I don't have time for this shit

        case Ash.Page.Keyset.filter(
               related_query,
               page_opts[:before] || page_opts[:after],
               related_query.sort,
               after_or_before
             ) do
          {:ok, filter} ->
            case Ash.Query.do_filter(related_query.resource, filter) do
              %{valid?: true} = query ->
                case Ash.Filter.Runtime.filter_matches(
                       related_query.domain,
                       value,
                       query.filter,
                       tenant: related_query.tenant,
                       actor: related_query.context[:private][:actor]
                     ) do
                  {:ok, value} ->
                    value

                  {:error, error} ->
                    raise Ash.Error.to_ash_error(error)
                end

              %{valid?: false, errors: errors} ->
                raise Ash.Error.to_ash_error(errors)
            end

          {:error, error} ->
            raise Ash.Error.to_ash_error(error)
        end
      else
        value
      end

    {value, rest} =
      value
      |> then(fn values -> if page_opts[:before], do: Enum.reverse(values), else: values end)
      |> Enum.drop(page_opts[:offset] || 0)
      |> Enum.split(limit)

    value = if page_opts[:before], do: Enum.reverse(value), else: value

    more? = !Enum.empty?(rest)

    case pagination_type do
      :offset ->
        Ash.Page.Offset.new(value, count, related_query, more?, [])

      :keyset ->
        Ash.Page.Keyset.new(value, count, related_query.sort, related_query, more?, [])
    end
  end

  defp apply_runtime_pagination(value, _, _, _) do
    value
  end

  defp apply_runtime_offset(value, %{offset: nil}), do: value
  defp apply_runtime_offset(value, %{offset: offset}), do: Enum.drop(value, offset)

  defp apply_runtime_limit(value, %{limit: nil}), do: value
  defp apply_runtime_limit(value, %{limit: limit}), do: Enum.take(value, limit)

  defp put_result(record, {:ok, match}, key, _default) do
    Map.put(
      record,
      key,
      match
    )
  end

  defp put_result(record, :error, key, default) do
    Map.put(record, key, default)
  end

  defp attach_related(record, relationship_name, value) do
    Map.put(record, relationship_name, value)
  end

  defp attach_lateral_join_related_records(
         [%resource{} | _] = records,
         relationship,
         related_records,
         attach_fun \\ &attach_related/3
       ) do
    source_attribute =
      if Map.get(relationship, :no_attributes?) do
        nil
      else
        Ash.Resource.Info.attribute(relationship.source, relationship.source_attribute)
      end

    primary_key = Ash.Resource.Info.primary_key(resource)
    pkey_to_key = pkey_normalizer(resource, primary_key)
    attr_to_key = source_attribute && key_fn_for_type(source_attribute.type)

    # Fast path requires that we can build comparable Map keys for whichever
    # shape `__lateral_join_source__` takes. The pkey side is always needed;
    # the attribute side only when this relationship has a `source_attribute`.
    if pkey_to_key && (is_nil(source_attribute) || attr_to_key) do
      # `__lateral_join_source__` is set by the data layer at query time and
      # holds *either* a pkey map (`%{id: ...}`) or a single attribute value,
      # depending on how the lateral join was constructed. Dispatch on shape:
      # plain map → pkey path; anything else (including structs like
      # `%Ash.CiString{}`) → attribute path. This mirrors the existing
      # slow-path dispatch below (`is_map(...)` check around the
      # `primary_key_matches?` vs `Ash.Type.equal?` branch).
      lateral_source_key = fn
        m when is_map(m) and not is_struct(m) -> pkey_to_key.(m)
        v -> attr_to_key.(v)
      end

      values =
        if relationship.cardinality == :many do
          Enum.group_by(related_records, &lateral_source_key.(&1.__lateral_join_source__))
        else
          # `Enum.reverse` + `Map.new` makes the *first* related record win on
          # key collisions (Map.new keeps the last write); reversing flips that
          # to first-wins, matching the prior behaviour of this code.
          Map.new(
            Enum.reverse(related_records),
            &{lateral_source_key.(&1.__lateral_join_source__), &1}
          )
        end

      default =
        if relationship.cardinality == :many do
          []
        else
          nil
        end

      if source_attribute do
        # Two lookups because `__lateral_join_source__` could have been
        # populated as either shape; try pkey first, then the attribute value.
        Enum.map(records, fn record ->
          with :error <- Map.fetch(values, pkey_to_key.(Map.take(record, primary_key))),
               :error <-
                 Map.fetch(
                   values,
                   attr_to_key.(Map.get(record, relationship.source_attribute))
                 ) do
            attach_fun.(record, relationship.name, default)
          else
            {:ok, value} ->
              attach_fun.(record, relationship.name, value)
          end
        end)
      else
        Enum.map(records, fn record ->
          case Map.fetch(values, pkey_to_key.(Map.take(record, primary_key))) do
            {:ok, value} ->
              attach_fun.(record, relationship.name, value)

            :error ->
              attach_fun.(record, relationship.name, default)
          end
        end)
      end
    else
      Enum.map(records, fn record ->
        func =
          if relationship.cardinality == :one do
            :find
          else
            :filter
          end

        related =
          apply(Enum, func, [
            related_records,
            fn related_record ->
              if is_map(related_record.__lateral_join_source__) do
                resource.primary_key_matches?(record, related_record.__lateral_join_source__)
              else
                Ash.Type.equal?(
                  source_attribute.type,
                  related_record.__lateral_join_source__,
                  Map.get(record, relationship.source_attribute)
                )
              end
            end
          ])

        attach_fun.(record, relationship.name, related)
      end)
    end
  end

  defp lateral_join?(%{action: action} = query, source_query, relationship, source_data) do
    if action.manual do
      raise_if_parent_expr!(relationship, query, "manual actions")
      false
    else
      {offset, limit} = offset_and_limit(query)

      resources =
        relationship
        |> Map.get(:through)
        |> case do
          through when is_list(through) ->
            expanded = expand_through_path(relationship.source, through)
            through_resources = Enum.map(expanded, & &1.destination)
            [relationship.source] ++ through_resources ++ [relationship.destination]

          through ->
            [relationship.source, through, relationship.destination]
        end
        |> Enum.reject(&is_nil/1)

      has_distinct? = query.distinct not in [[], nil]
      has_page? = query.page not in [nil, false]
      through? = is_list(Map.get(relationship, :through))

      supports_lateral_join? =
        Ash.DataLayer.data_layer_can?(relationship.source, {:lateral_join, resources}) ||
          (through? &&
             Ash.DataLayer.data_layer_can?(
               relationship.destination,
               {:lateral_join, resources, :through}
             ))

      cond do
        !supports_lateral_join? ->
          false

        is_many_to_many_not_unique_on_join?(relationship, query, source_query) ->
          raise_if_parent_expr!(
            relationship,
            query,
            "many to many relationships that don't have unique constraints on their join resource attributes"
          )

          false

        Map.get(relationship, :from_many?) ->
          true

        Map.get(relationship, :manual) ->
          # Manual relationships handle their own data fetching and return a map,
          # not records with __lateral_join_source__ fields
          false

        # The through path is only applied by the lateral join.
        through? ->
          true

        limit == 1 && is_nil(relationship.context) && is_nil(relationship.filter) &&
          is_nil(relationship.sort) && relationship.cardinality != :many ->
          load_has_parent_expr?(relationship, query)

        limit == 1 && (source_data == :unknown || Enum.count_until(source_data, 2) == 1) &&
            relationship.type != :many_to_many ->
          load_has_parent_expr?(relationship, query)

        load_has_parent_expr?(relationship, query) ->
          true

        relationship.type == :many_to_many && !is_list(relationship.through) &&
            Ash.DataLayer.prefer_lateral_join_for_many_to_many?(
              Ash.DataLayer.data_layer(relationship.source)
            ) ->
          true

        limit || offset || has_distinct? || has_page? ->
          true

        true ->
          false
      end
    end
  end

  # The last physical relationship and the wrappers that end there.
  defp through_destination(%{through: through} = relationship) when is_list(through) do
    relationship
    |> through_steps()
    |> through_destination()
  end

  defp through_destination([_ | _] = steps) do
    {_hop, last, wrappers} = List.last(steps)
    {last, wrappers}
  end

  defp through_destination(_relationship), do: {nil, []}

  defp through_read_action_relationship(relationship, last, wrappers) do
    layers =
      [relationship | Enum.map(wrappers, &elem(&1, 0))]
      |> Enum.reject(&is_nil/1)
      |> Enum.concat(List.wrap(last))

    {selected, arguments} =
      Enum.reduce_while(layers, {nil, %{}}, fn layer, {_, overrides} ->
        arguments = relationship_read_action_arguments(layer, overrides)
        selection = {layer, arguments}
        if layer.read_action, do: {:halt, selection}, else: {:cont, selection}
      end)

    Map.put(selected, :read_action_arguments, arguments)
  end

  @doc false
  def read_action_for_load(relationship), do: read_action_for_load(relationship, MapSet.new())

  defp read_action_for_load(%{read_action: action}, _visited) when not is_nil(action),
    do: {:ok, action}

  defp read_action_for_load(%{through: [_ | _] = through} = relationship, visited) do
    key = {relationship.source, relationship.name}
    {path, [terminal]} = Enum.split(through, -1)

    with false <- MapSet.member?(visited, key),
         source when not is_nil(source) <- Ash.Resource.Info.related(relationship.source, path),
         terminal when not is_nil(terminal) <- Ash.Resource.Info.relationship(source, terminal) do
      read_action_for_load(terminal, MapSet.put(visited, key))
    else
      _ -> :error
    end
  end

  defp read_action_for_load(_relationship, _visited), do: {:ok, nil}

  defp expand_through_path(resource, path) do
    resource
    |> expand_through_steps(path)
    |> Enum.map(&elem(&1, 0))
  end

  defp through_steps(relationship, preserve_windows? \\ false)

  defp through_steps(%{through: through, source: source}, preserve_windows?)
       when is_list(through),
       do: expand_through_steps(source, through, preserve_windows?)

  defp through_steps(_relationship, _preserve_windows?), do: []

  defp preserve_through_windows(steps, relationship) do
    if Enum.any?(steps, fn {_, _, wrappers} ->
         Enum.any?(wrappers, fn {wrapper, _, _} -> bounded_through?(wrapper) end)
       end) do
      through_steps(relationship, true)
    else
      steps
    end
  end

  defp add_through_join_filters(steps, relationship, filters) do
    source = relationship.source

    filters
    |> Enum.filter(fn {path, filter} ->
      path != [] && !is_nil(filter) && List.starts_with?(relationship.through, path)
    end)
    |> Enum.reduce(steps, fn {path, filter}, steps ->
      {prefix, [name]} = Enum.split(path, -1)
      previous = Ash.Resource.Info.related(source, prefix)
      wrapper = %{Ash.Resource.Info.relationship(previous, name) | filter: filter}
      last_step = length(expand_through_steps(source, path, true)) - 1
      source_step = length(expand_through_steps(source, prefix, true))

      List.update_at(steps, last_step, fn {hop, arriving, wrappers} ->
        {hop, arriving, [{wrapper, prefix == [], last_step - source_step} | wrappers]}
      end)
    end)
  end

  defp bounded_through?(relationship),
    do: relationship_limit(relationship) || Map.get(relationship, :offset)

  # A step contains a physical join, the arriving relationship, and the through
  # declarations ending at that step in outside-in order.
  defp expand_through_steps(resource, path, preserve_windows? \\ false) do
    expand_through_steps(resource, path, [], true, [], preserve_windows?)
  end

  defp expand_through_steps(_resource, [], acc, _starts_at_root?, _ancestors, _preserve_windows?),
    do: Enum.reverse(acc)

  defp expand_through_steps(
         resource,
         [name | rest],
         acc,
         starts_at_root?,
         ancestors,
         preserve_windows?
       ) do
    relationship = Ash.Resource.Info.relationship(resource, name)

    if is_nil(relationship) do
      raise Ash.Error.Query.NoSuchRelationship,
        resource: resource,
        relationship: name
    end

    case relationship do
      %{through: through} when is_list(through) ->
        wrapper_at_root? = starts_at_root? && acc == []
        key = {resource, name}

        if chain = Ash.Resource.Relationships.Through.closed_cycle(key, ancestors) do
          raise ArgumentError, Ash.Resource.Relationships.Through.cycle_message(chain)
        end

        nested =
          if preserve_windows? && bounded_through?(relationship) do
            [through_window_step(relationship)]
          else
            nested =
              expand_through_steps(
                resource,
                through,
                [],
                wrapper_at_root?,
                [key | ancestors],
                preserve_windows?
              )

            [{last_hop, arriving, nested_wrappers} | preceding] = Enum.reverse(nested)
            wrappers = [{relationship, wrapper_at_root?, length(preceding)} | nested_wrappers]
            [{last_hop, arriving, wrappers} | preceding]
          end

        expand_through_steps(
          elem(hd(nested), 0).destination,
          rest,
          nested ++ acc,
          starts_at_root?,
          ancestors,
          preserve_windows?
        )

      %{type: :many_to_many} ->
        # The join table becomes a separate hop. Bind the destination filter's
        # parent to the original source of the many-to-many relationship.
        {arriving, filters} =
          if Ash.Filter.has_parent_expr?(relationship.filter) do
            {%{relationship | filter: nil}, [{relationship, starts_at_root? && acc == [], 1}]}
          else
            {relationship, []}
          end

        join_relationship =
          Ash.Resource.Info.relationship(resource, relationship.join_relationship)

        join_hop = %Ash.Resource.Relationships.BelongsTo{
          name: relationship.name,
          source: relationship.through,
          destination: relationship.destination,
          source_attribute: relationship.destination_attribute_on_join_resource,
          destination_attribute: relationship.destination_attribute,
          domain: relationship.domain
        }

        expand_through_steps(
          relationship.destination,
          rest,
          [{join_hop, arriving, filters}, {join_relationship, join_relationship, []} | acc],
          starts_at_root?,
          ancestors,
          preserve_windows?
        )

      _ ->
        expand_through_steps(
          relationship.destination,
          rest,
          [{relationship, relationship, []} | acc],
          starts_at_root?,
          ancestors,
          preserve_windows?
        )
    end
  end

  # The bounded relationship is read as a whole, including filters and sort,
  # before continuing from the selected records.
  defp through_window_step(relationship) do
    window = %Ash.Resource.Relationships.Through.Window{
      name: relationship.name,
      source: relationship.source,
      destination: relationship.destination,
      source_attribute: List.first(Ash.Resource.Info.primary_key(relationship.source)),
      destination_attribute: List.first(Ash.Resource.Info.primary_key(relationship.destination)),
      filter: relationship.filter
    }

    arriving =
      relationship
      |> Map.replace(:filter, nil)
      |> Map.replace(:limit, nil)
      |> Map.replace(:offset, nil)
      |> Map.replace(:from_many?, false)

    {window, arriving, []}
  end

  @doc false
  def prepare_through_window(window, source_query) do
    relationship = Ash.Resource.Info.relationship(window.source, window.name)
    prepare_through_query(relationship, source_query)
  end

  @doc false
  def prepare_through_expression(source_query, path, opts \\ []) when path != [] do
    source = source_query.resource

    relationship =
      case path do
        [name] -> Ash.Resource.Info.relationship(source, name)
        [_ | _] -> nil
      end

    case relationship do
      %{through: [_ | _]} ->
        prepare_through_query(relationship, source_query, opts)

      _ ->
        prepare_through_query(
          %Ash.Resource.Relationships.HasMany{
            source: source,
            destination: Ash.Resource.Info.related(source, path),
            through: path,
            read_action_arguments: %{}
          },
          source_query,
          opts
        )
    end
  end

  defp prepare_through_query(relationship, source_query, opts \\ []) do
    source =
      relationship.source
      |> Ash.Query.new()
      |> Ash.Query.set_context(Map.take(source_query.context, [:private, :shared]))
      |> Ash.Query.set_domain(
        Ash.Resource.Info.domain(relationship.source) || source_query.domain
      )
      |> Ash.Query.set_tenant(source_query.tenant)
      |> Ash.Query.as_of(source_query.as_of)

    base_query = opts[:base_query] || Ash.Query.new(relationship.destination)

    {_relationship, query} =
      build_related_query(relationship, [], base_query, source, opts[:join_filters] || %{})

    with {:ok, query} <- authorize_through_step(query, source, relationship.name),
         {_, path} <- query.context[:data_layer][:lateral_join_source] do
      query = Ash.Query.set_context(query, %{data_layer: %{lateral_join_source: nil}})
      {:ok, query, source, path}
    else
      nil -> {:error, "The data layer could not build a through relationship selection"}
      {:error, error} -> {:error, error}
    end
  end

  defp load_has_parent_expr?(relationship, query) do
    Ash.Filter.has_parent_expr?(query.filter) ||
      has_parent_expr?(relationship, query.context, query.domain)
  end

  defp raise_if_parent_expr!(relationship, query, reason) do
    if load_has_parent_expr?(relationship, query) do
      raise ArgumentError, "Found `parent_expr` in unsupported context: #{reason}"
    end
  end

  @doc false
  def has_parent_expr?(%{
        destination: destination,
        filter: filter,
        sort: sort,
        context: rel_context
      }) do
    sort =
      case Ash.Actions.Sort.process(destination, sort, %{}, rel_context) do
        {:ok, sort} ->
          sort

        _ ->
          nil
      end

    has_parent_expr_in_sort?(sort) ||
      Ash.Filter.has_parent_expr?(filter)
  end

  @doc false
  def has_parent_expr?(
        %{
          destination: destination,
          filter: filter,
          source: source,
          sort: sort,
          context: rel_context
        },
        context,
        domain
      ) do
    sort =
      case Ash.Actions.Sort.process(destination, sort, %{}, rel_context) do
        {:ok, sort} ->
          sort

        _ ->
          nil
      end

    parent_stack = [source | Ash.Actions.Read.parent_stack_from_context(context)]

    has_parent_expr_in_sort?(sort) ||
      filter
      |> Ash.Filter.hydrate_refs(%{
        parent_stack: parent_stack,
        resource: destination,
        public?: false
      })
      |> Ash.Actions.Read.add_calc_context_to_filter(
        context[:private][:actor],
        context[:private][:authorize],
        context[:private][:tenant],
        context[:private][:tracer],
        domain,
        destination,
        expand?: true,
        parent_stack: parent_stack,
        source_context: context
      )
      |> Ash.Filter.has_parent_expr?()
  end

  defp has_parent_expr_in_sort?(sort) do
    sort
    |> List.wrap()
    |> Enum.any?(fn
      atom when is_atom(atom) ->
        false

      {atom, _} when is_atom(atom) ->
        false

      %Ash.Query.Calculation{} = calculation ->
        expression =
          Ash.Resource.Calculation.expression(
            calculation.module,
            calculation.opts,
            calculation.context
          )

        Ash.Filter.has_parent_expr?(expression)

      {%Ash.Query.Calculation{} = calculation, _} ->
        expression =
          Ash.Resource.Calculation.expression(
            calculation.module,
            calculation.opts,
            calculation.context
          )

        Ash.Filter.has_parent_expr?(expression)
    end)
  end

  defp apply_relationship_offset(query, relationship) do
    if Map.get(relationship, :offset) do
      Ash.Query.offset(query, relationship.offset)
    else
      query
    end
  end

  defp offset_and_limit(query) do
    if query.offset == 0 do
      {nil, query.limit}
    else
      {query.offset, query.limit}
    end
  end

  defp is_many_to_many_not_unique_on_join?(
         %{type: :many_to_many, unique_on_join_relationship?: true},
         _query,
         _source_query
       ),
       do: false

  defp is_many_to_many_not_unique_on_join?(
         %{type: :many_to_many} = relationship,
         query,
         source_query
       ) do
    keys =
      [
        relationship.source_attribute_on_join_resource,
        relationship.destination_attribute_on_join_resource
      ]

    join_keys =
      if query.tenant && source_query.tenant &&
           Ash.Resource.Info.multitenancy_strategy(relationship.through) == :attribute do
        attr = Ash.Resource.Info.multitenancy_attribute(relationship.through)
        [attr | keys]
      else
        keys
      end

    primary_key_is_join_keys? =
      Enum.all?(
        Ash.Resource.Info.primary_key(relationship.through),
        &(&1 in join_keys)
      )

    is_unique_on_join_keys? =
      Enum.any?(Ash.Resource.Info.identities(relationship.through), fn identity ->
        Enum.all?(identity.keys, &(&1 in join_keys)) &&
          identity_where_safe_for_join_keys?(identity.where, join_keys)
      end)

    not (primary_key_is_join_keys? || is_unique_on_join_keys?)
  end

  defp is_many_to_many_not_unique_on_join?(_, _, _), do: false

  defp identity_where_safe_for_join_keys?(nil, _join_keys), do: true

  defp identity_where_safe_for_join_keys?(
         %Ash.Query.BooleanExpression{op: :and, left: left, right: right},
         join_keys
       ) do
    identity_where_safe_for_join_keys?(left, join_keys) &&
      identity_where_safe_for_join_keys?(right, join_keys)
  end

  defp identity_where_safe_for_join_keys?(expr, join_keys) do
    case non_nil_ref_name(expr) do
      {:ok, name} ->
        name in join_keys

      :error ->
        false
    end
  end

  defp non_nil_ref_name(%Ash.Query.Operator.IsNil{left: ref, right: false}) do
    ref_name(ref)
  end

  defp non_nil_ref_name(%Ash.Query.Not{
         expression: %Ash.Query.Call{name: :is_nil, args: [ref]}
       }) do
    ref_name(ref)
  end

  defp non_nil_ref_name(%Ash.Query.Not{
         expression: %Ash.Query.Operator.IsNil{left: ref, right: true}
       }) do
    ref_name(ref)
  end

  defp non_nil_ref_name(_), do: :error

  defp ref_name(%Ash.Query.Ref{relationship_path: [], attribute: %{name: name}}), do: {:ok, name}

  defp ref_name(%Ash.Query.Ref{relationship_path: [], attribute: name}) when is_atom(name),
    do: {:ok, name}

  defp ref_name(_), do: :error

  # Returns a function that converts a value of `type` into a term safe for use
  # as a Map key (i.e. comparable with `==`). Callers use this to build O(n+m)
  # hash-based joins instead of O(n*m) `Ash.Type.equal?/3` scans.
  #
  # Three outcomes:
  #
  #   * `simple_equality?` types (string, integer, uuid, ...): returns `& &1`.
  #     Values already work as Map keys; no transformation needed.
  #   * Types that define `c:Ash.Type.to_simple_equality_comparable/1` (e.g.
  #     `:ci_string` returns the downcased binary): returns a closure that
  #     applies the callback.
  #   * Neither: returns `nil`. The caller's contract is that `nil` means
  #     "no safe Map key exists, fall back to the scan-based slow path."
  defp key_fn_for_type(type) do
    cond do
      Ash.Type.simple_equality?(type) ->
        & &1

      Ash.Type.simple_equality_comparable?(type) ->
        &Ash.Type.to_simple_equality_comparable(type, &1)

      true ->
        nil
    end
  end

  # The pkey analogue of `key_fn_for_type/1`. Returns a function that
  # normalizes a `%{field => value}` pkey map (the shape produced by
  # `Map.take(record, primary_key)`) into one usable as a Map key.
  defp pkey_normalizer(resource, primary_key) do
    if Ash.Resource.Info.primary_key_simple_equality?(resource) do
      & &1
    else
      Enum.reduce_while(primary_key, [], fn name, acc ->
        case key_fn_for_type(Ash.Resource.Info.attribute(resource, name).type) do
          nil -> {:halt, nil}
          f -> {:cont, [{name, f} | acc]}
        end
      end)
      |> case do
        nil ->
          nil

        pairs ->
          fn pkey_map ->
            Map.new(pairs, fn {name, f} -> {name, f.(Map.get(pkey_map, name))} end)
          end
      end
    end
  end
end
