# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.WorkflowTest do
  use ExUnit.Case, async: false

  import Ash.Signals.Test, only: [assert_emits_signal: 4]

  def acknowledge(_input, _context), do: :ok

  def return_signal_title(input, _context),
    do:
      {:ok,
       apply(SparkExamples.SignalResult.Report, :new!, [%{title: input.arguments.proposed_title}])}

  defmodule CollectSignalBatch do
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, _opts, _context) do
      send(self(), {:collected_signal_batch, input.arguments.batch})
      :ok
    end
  end

  defmodule RecordingSignalDelivery do
    @behaviour Ash.Signals.Delivery

    @impl true
    def deliver(signals, listeners, opts, context) do
      send(self(), {:delivered_batch, opts[:queue], length(signals)})
      Ash.Signals.Delivery.Inline.deliver(signals, listeners, [], context)
    end
  end

  test "generic actions emit fields from a typed result" do
    source = """
    spark 1
    typed_struct SparkExamples.SignalResult.Report do
      typed_struct do
        field :title, :string, description: "The returned title."
      end
    end
    signals SparkExamples.SignalResult.Events do
      signals do
        signal :published do argument :headline, :string end
      end
    end
    resource SparkExamples.SignalResult.Publisher do
      domain SparkExamples.SignalResult
      storage ets
      actions do
        action :publish, SparkExamples.SignalResult.Report do
          argument :proposed_title, :string
          run implementation(return_title)
          emit SparkExamples.SignalResult.Events, :published, fields: [headline: :title]
        end
      end
    end
    """

    bindings = %{"return_title" => &__MODULE__.return_signal_title/2}

    modules =
      [{"signal_result.spark", source}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string()

    events = SparkExamples.SignalResult.Events

    on_exit(fn ->
      for module <- [Ash.Signals.Registry.index_module(events) | Enum.map(modules, &elem(&1, 0))] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    report = SparkExamples.SignalResult.Report

    assert_emits_signal(events, :published, %{headline: "Ash"}, fn ->
      assert %{__struct__: ^report, title: "Ash"} =
               SparkExamples.SignalResult.Publisher
               |> Ash.ActionInput.for_action(:publish, %{proposed_title: "Ash"})
               |> Ash.run_action!()
    end)
  end

  test "generic listeners receive a batch of generated signal types" do
    source = """
    spark 1
    typed_struct SparkExamples.SignalBatch.Receipt do
      typed_struct do
        field :item, SparkExamples.SignalBatch.Events.Published, allow_nil?: false
      end
    end
    signals SparkExamples.SignalBatch.Events do
      use_options fragments: [SparkExamples.SignalBatch.EventsFragment]
    end
    fragment SparkExamples.SignalBatch.EventsFragment for signals do
      signals do
        signal :published do
          phase :after_transaction
          argument :title, :string, allow_nil?: false
        end
      end
    end
    resource SparkExamples.SignalBatch.Publisher do
      domain SparkExamples.SignalBatch
      storage ets
      actions do
        action :publish do
          argument :titles, {:array, :string}
          run implementation(acknowledge)
          emit SparkExamples.SignalBatch.Events, :published,
            phase: :after_transaction, dynamic?: true
        end
      end
    end
    resource SparkExamples.SignalBatch.Audit do
      domain SparkExamples.SignalBatch
      storage ets
      signals_in do
        from SparkExamples.SignalBatch.Events do
          on :published, :log, batch?: true, argument: :batch,
            delivery: record_delivery(queue: :audit)
        end
      end
      actions do
        action :log do
          argument :batch, {:array, SparkExamples.SignalBatch.Events.Published}, allow_nil?: false
          run implementation(collect_batch)
        end
      end
    end
    """

    [prefix, _rest] = String.split(source, "SparkExamples.SignalBatch.Events.Published", parts: 2)

    assert Enum.any?(
             Ash.SparkFile.Completion.items(prefix, [], %{}, fn -> [source] end),
             &(&1.label == "SparkExamples.SignalBatch.Events.Published")
           )

    registrations = [
      {Ash.Signals.Delivery,
       [
         record_delivery: [
           implementation: RecordingSignalDelivery,
           arguments: [queue: [type: {:one_of, [:audit, :mail]}, required: true]]
         ]
       ]}
    ]

    [prefix, _rest] = String.split(source, "record_delivery(queue:", parts: 2)

    items =
      Ash.SparkFile.Completion.items(
        prefix,
        [],
        %{},
        fn -> [source] end,
        source,
        fn -> %{} end,
        registrations
      )

    assert Enum.any?(items, &(&1.label == "record_delivery"))

    modules =
      [{"signal_batch.spark", source}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "acknowledge" => &__MODULE__.acknowledge/2,
          "collect_batch" => CollectSignalBatch
        },
        behaviors: registrations
      )
      |> Code.compile_string()

    event_type = SparkExamples.SignalBatch.Events.Published
    receipt_type = SparkExamples.SignalBatch.Receipt
    signals = SparkExamples.SignalBatch.Events

    on_exit(fn ->
      for module <- [
            event_type,
            Ash.Signals.Registry.index_module(signals) | Enum.map(modules, &elem(&1, 0))
          ] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    SparkExamples.SignalBatch.Publisher
    |> Ash.ActionInput.for_action(:publish, %{titles: ["First", "Second"]})
    |> Ash.ActionInput.after_transaction(fn input, result ->
      payloads = Enum.map(input.arguments.titles, &%{title: &1})
      with :ok <- Ash.Signals.emit_many(input, signals, :published, payloads), do: result
    end)
    |> Ash.run_action!()

    assert_receive {:delivered_batch, :audit, 2}

    assert_receive {:collected_signal_batch,
                    [
                      %{__struct__: ^event_type, title: "First"} = first,
                      %{__struct__: ^event_type, title: "Second"}
                    ]}

    refute_received {:collected_signal_batch, _}

    assert %{item: ^first} = apply(receipt_type, :new!, [%{item: first}])
  end

  defmodule NativeListenerActions do
    use Spark.Dsl.Fragment, of: Ash.Resource

    actions do
      read :find_title do
        argument :previous_title, :string, allow_nil?: false
        filter expr(title == ^arg(:previous_title))
      end

      update :rename do
        argument :tag, :string
      end

      action :collect do
        argument :event, :term
        argument :events, {:array, :term}
      end
    end
  end

  test "signal listener completion and runtime use actions from a compiled resource fragment" do
    source = """
    spark 1
    resource SparkExamples.NativeListener.Note do
      domain SparkExamples.NativeListener
      storage ets
      use_options fragments: [#{inspect(NativeListenerActions)}, SparkExamples.NativeListener.Handlers]
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do
        defaults [:read, create: [:title]]
        default_accept [:title]
      end
    end
    fragment SparkExamples.NativeListener.Handlers for resource do
      signals_in do
        from SparkExamples.NativeListener.Events do
          on :renamed, :listen, action: :rename, read_action: :find_title,
            inputs: [title: :new_title], args: [previous_title: :old_title]
        end
      end
    end
    signals SparkExamples.NativeListener.Events do
      signals do
        signal :renamed do
          phase :after_action
          argument :new_title, :string
          argument :old_title, :string
        end
      end
    end
    resource SparkExamples.NativeListener.Publisher do
      domain SparkExamples.NativeListener
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :old_title, :string, public?: true
        attribute :new_title, :string, public?: true
      end
      actions do
        create :publish do
          accept [:old_title, :new_title]
          emit SparkExamples.NativeListener.Events, :renamed
        end
      end
    end
    """

    labels = fn marker, fragments ->
      [prefix, _rest] = String.split(source, marker, parts: 2)

      prefix
      |> Ash.SparkFile.Completion.items([], %{}, fn -> [source | fragments] end, source)
      |> Enum.map(& &1.label)
    end

    assert labels.("title: :new_title]", []) == ["tag", "title"]
    assert labels.("previous_title: :old_title]", []) == ["previous_title"]

    [before_listener, _] = String.split(source, "on :renamed", parts: 2)
    prefix = before_listener <> "on :renamed, :collect, batch?: true, argument: :"

    assert [%{label: ":events"}] =
             Ash.SparkFile.Completion.items(prefix, [], %{}, fn -> [] end)

    edited = """
    spark 1
    fragment #{inspect(NativeListenerActions)} for resource do
      actions do update :rename do accept []; argument :replacement, :string end end
    end
    """

    assert labels.("title: :new_title]", [edited]) == ["replacement"]

    modules =
      [{"native_listener.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    note = SparkExamples.NativeListener.Note
    publisher = SparkExamples.NativeListener.Publisher

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(note)
      Ash.DataLayer.Ets.stop(publisher)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    matching = Ash.create!(note, %{title: "Old"})
    unrelated = Ash.create!(note, %{title: "Other"})
    Ash.create!(publisher, %{old_title: "Old", new_title: "New"}, action: :publish)
    assert %{title: "New"} = Ash.get!(note, matching.id)
    assert %{title: "Other"} = Ash.get!(note, unrelated.id)
  end

  test "wildcard actions, pipelines, signals, and a core notifier compose through Ash" do
    fixture = Path.join([__DIR__, "fixtures", "signal_publications.spark"])

    bindings = %{
      "article_origin" => &__MODULE__.article_origin/0,
      "article:preview" => &__MODULE__.preview/2,
      "article:normalize-title" => &String.trim/1,
      "article:validate-title" => &__MODULE__.validate_title/2,
      "article:publish" => &__MODULE__.publish/2,
      "article:editorial" => &__MODULE__.editorial/2,
      "article:headline" => &__MODULE__.headline/1,
      "article:notify-read" => &__MODULE__.notify_read/3
    }

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string("generated_workflow.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert "Preview: Spark" ==
             SparkExamples.Workflow.Article
             |> Ash.ActionInput.for_action(:preview, %{title: "Spark"})
             |> Ash.run_action!()

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             SparkExamples.Workflow.Article
             |> Ash.Changeset.for_create(:publish, %{title: "?"})
             |> Ash.create()

    assert [%Ash.Error.Changes.InvalidAttribute{field: :title, message: "must contain a letter"}] =
             errors

    result =
      SparkExamples.Workflow.Article
      |> Ash.Changeset.for_create(:publish, %{title: " Spark "})
      |> Ash.create!()

    assert %{title: "Spark", state: :published, origin: "editor", id: id} = result
    topic = "posts:article:#{id}"
    assert_receive {:broadcast, ^topic, "publish", %{data: %{id: ^id}}}
    all_topic = "posts:all:#{id}"
    assert_receive {:broadcast, ^all_topic, "created", %{data: %{id: ^id}}}
    headline_topic = "posts:headline:#{id}"
    assert_receive {:broadcast, ^headline_topic, "headline", "Spark"}
    assert_receive {:broadcast, "posts:tagged:spark", "tagged", "spark"}
    assert_receive {:broadcast, "posts:tagged", "tagged", "spark"}

    assert [%{id: ^id}] = Ash.read!(SparkExamples.Workflow.Article)
    observed_topic = "posts:observed:#{id}"
    refute_received {:broadcast, ^observed_topic, "observe", _}
    assert [%{id: ^id}] = Ash.read!(SparkExamples.Workflow.Article, action: :observe)
    assert_receive {:broadcast, ^observed_topic, "observe", %{data: %{id: ^id}}}

    log_resource = SparkExamples.Workflow.Log
    assert [%{id: log_id, article_id: ^id, title: "Spark"}] = Ash.read!(log_resource)

    wrong_article =
      Ash.create!(log_resource, %{article_id: Ash.UUID.generate(), title: "Spark"},
        action: :record
      )

    wrong_title = Ash.create!(log_resource, %{article_id: id, title: "Other"}, action: :record)

    query = Ash.Query.for_read(SparkExamples.Workflow.Article, :editorial)
    assert query.limit == 1
    assert [%{id: ^id}] = Ash.read!(query)

    assert_emits_signal(
      SparkExamples.Workflow.Events,
      :renamed,
      %{new_title: "Revised", previous_title: "Spark", signal_id: rename_signal_id},
      fn -> Ash.update!(result, %{title: "Revised"}, action: :rename) end
    )

    assert_receive {:broadcast, "posts:renamed:Spark", "renamed", %{data: %{title: "Revised"}}}
    assert_receive {:broadcast, "posts:renamed:Revised", "renamed", %{data: %{title: "Revised"}}}
    assert_receive {:broadcast, "posts:renamed", "renamed", %{data: %{title: "Revised"}}}

    assert %{title: "Revised", rename_signal_id: ^rename_signal_id} =
             Ash.get!(log_resource, log_id)

    assert %{title: "Spark", rename_signal_id: nil} = Ash.get!(log_resource, wrong_article.id)
    assert %{title: "Other", rename_signal_id: nil} = Ash.get!(log_resource, wrong_title.id)

    refute_received {:broadcast, "posts:updates", "updated", _}
    Ash.update!(result, %{title: "Archived"}, action: :archive)
    assert_receive {:broadcast, "posts:updates", "updated", %{data: %{title: "Archived"}}}
  end

  test "generic actions call Reactors defined in the same batch" do
    fixture = Path.join([__DIR__, "fixtures", "reactor_composition.spark"])

    bindings = %{
      "counter:step" => SparkExamples.Workflow.Increment,
      "counter:increment" => &__MODULE__.increment/1,
      "counter:finished" => &__MODULE__.finished?/1
    }

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string("generated_reactor_composition.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    payload = %{title: "Spark", state: :published}

    assert {:ok, %{payload: ^payload, verified: ^payload}} =
             Reactor.run(SparkExamples.Workflow.Parent, %{headline: "Spark"})

    assert {:ok, %{title: "Spark", state: :published}} =
             Reactor.run(SparkExamples.Workflow.Repeat, %{title: "Spark"})

    common = %{title: "Common", state: :published}

    assert {:ok,
            [
              %{inherited: ^common, also_inherited: ^common, element: "First"},
              %{inherited: ^common, also_inherited: ^common, element: "Second"}
            ]} =
             Reactor.run(SparkExamples.Workflow.MapTitles, %{
               title: "Common",
               titles: ["First", "Second"]
             })

    assert {:ok, %{count: 3}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: 0})

    assert {:ok, %{count: 5}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: 4})

    assert {:ok, %{count: 0}} =
             Reactor.run(SparkExamples.Workflow.CountToThree, %{count: -5})

    publisher = SparkExamples.Workflow.Publisher
    assert Ash.Resource.Info.primary_action!(publisher, :action).name == :repeat_preview

    preview = %{title: "Preview", state: :published}

    assert {:ok, %{payload: ^preview, verified: ^preview}} =
             apply(publisher, :publish_preview, ["Preview"])

    assert {:ok, %{title: "Preview", state: :published}} =
             apply(publisher, :repeat_preview, ["Preview"])
  end

  test "a declared Reactor can reference a later step and return its consumer" do
    source = """
    spark 1
    reactor SparkExamples.Workflow.ForwardReference do
      input :title
      collect :consumer do argument :value, result(payload) end
      collect :payload do argument :title, input(title) end
      return consumer
    end
    """

    modules =
      [{"forward_reactor.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_forward_reactor.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{value: %{title: "First"}}} =
             Reactor.run(SparkExamples.Workflow.ForwardReference, %{title: "First"})
  end

  test "a transaction can consume Reactor inputs and enclosing step results" do
    source = """
    spark 1
    resource SparkExamples.Transaction.Post do
      domain SparkExamples.Transaction
      storage mnesia
      attributes do
        uuid_primary_key :id
      end
    end
    reactor SparkExamples.Transaction.Workflow do
      input :title
      collect :outer do argument :title, input(title) end
      transaction :save, SparkExamples.Transaction.Post do
        collect :payload do
          argument :direct, input(title)
          argument :from_outer, result(outer)
        end
        return payload
      end
      return save
    end
    """

    modules =
      [{"transaction_references.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_transaction_references.ex")

    on_exit(fn ->
      :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(SparkExamples.Transaction.Post))

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    Ash.DataLayer.Mnesia.start(SparkExamples.Transaction)

    assert {:ok, %{direct: "Spark", from_outer: %{title: "Spark"}}} =
             Reactor.run(SparkExamples.Transaction.Workflow, %{title: "Spark"})
  end

  test "a switch branch can return a result from its enclosing Reactor" do
    source = """
    spark 1
    reactor SparkExamples.Workflow.SwitchOuter do
      input :title
      collect :outer do argument :title, input(title) end
      switch :choose do
        on input(title)
        matches? {String, :valid?, []} do
          collect :matched do argument :local, input(title) end
          return outer
        end
      end
      return choose
    end
    """

    modules =
      [{"switch_outer.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_switch_outer.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{title: "Outside the branch"}} =
             Reactor.run(SparkExamples.Workflow.SwitchOuter, %{title: "Outside the branch"})
  end

  test "switch branches accept recursive sibling steps and run through Reactor" do
    source = """
    spark 1
    resource SparkExamples.Workflow.BranchPost do
      storage embedded
      actions do
        action :preview, :string do
          argument :title, :string, allow_nil?: false
          run implementation("preview")
        end
      end
    end

    reactor SparkExamples.Workflow.Branch do
      input :count
      switch :choose do
        on input(:count)
        matches? implementation("minimum_reached") do
          action :preview, SparkExamples.Workflow.BranchPost, :preview do
            inputs %{title: value("Branch")}
          end
          return :preview
        end
        default do
          collect :pending do
            argument :status, value(:pending)
          end
          return :pending
        end
      end
      return :choose
    end
    """

    sources = [{"branch.spark", source}]

    options = [
      bindings: %{
        "minimum_reached" => &__MODULE__.minimum_reached?/1,
        "preview" => &__MODULE__.preview/2
      }
    ]

    on_exit(fn ->
      for module <- [SparkExamples.Workflow.Branch, SparkExamples.Workflow.BranchPost] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics = Ash.SparkFile.Diagnostics.check(sources, options)
    refute Enum.any?(diagnostics, &(&1.severity == :error))
    assert {:ok, "Preview: Branch"} = Reactor.run(SparkExamples.Workflow.Branch, %{count: 3})
    assert {:ok, %{status: :pending}} = Reactor.run(SparkExamples.Workflow.Branch, %{count: 2})
  end

  test "circular Reactor composition reports its Spark source" do
    source = """
    spark 1
    reactor First do compose :second, Second end
    reactor Second do compose :first, First end
    """

    error =
      assert_raise CompileError, ~r/cannot order dependent Reactors: First, Second/, fn ->
        Ash.SparkFile.compile!([{"reactor_cycle.spark", source}])
      end

    assert error.file == "reactor_cycle.spark"
    assert error.line == 2
  end

  def article_origin, do: "editor"
  def preview(input, _context), do: {:ok, "Preview: #{input.arguments.title}"}
  def increment(%{count: count}), do: {:ok, %{count: count + 1}}
  def finished?(%{count: count}), do: minimum_reached?(count)
  def minimum_reached?(count), do: count >= 3

  def validate_title(changeset, _context) do
    if String.match?(Ash.Changeset.get_attribute(changeset, :title) || "", ~r/\p{L}/u) do
      :ok
    else
      {:error, field: :title, message: "must contain a letter"}
    end
  end

  def headline(notification), do: notification.data.title

  def notify_read(query, records, _context) do
    notifications =
      Enum.map(records, fn record ->
        Ash.Notifier.Notification.new(query.resource, action: query.action, data: record)
      end)

    {:ok, records, notifications}
  end

  def publish(changeset, _context),
    do: Ash.Changeset.change_attribute(changeset, :state, :published)

  def editorial(query, _context), do: Ash.Query.limit(query, 1)

  defmodule PubSub do
    def broadcast(topic, event, notification) do
      send(self(), {:broadcast, topic, event, notification})
      :ok
    end
  end
end
