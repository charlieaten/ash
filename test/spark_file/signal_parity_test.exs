# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.SignalParityTest do
  use ExUnit.Case, async: false

  import Ash.Signals.Test, only: [assert_emits_signal: 4, refute_emits_signal: 3]

  defmodule Events do
    use Ash.Signals

    signals do
      signal :published do
        argument :title, :string, allow_nil?: false
      end
    end
  end

  defmodule Publisher do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      create :publish do
        accept [:title]
        argument :headline, :string, allow_nil?: false
        argument :deliver?, :boolean, default: true

        emit Events, :published,
          values: [title: arg(:headline)],
          where: argument_equals(:deliver?, true)
      end
    end
  end

  defmodule Listener do
    use Ash.Resource,
      domain: Ash.Test.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]

      create :record do
        accept [:title]
      end
    end

    signals_in do
      from Events do
        on :published, :record
      end
    end

    policies do
      policy action(:record) do
        authorize_if signal_in(Events, :published)
      end

      policy action_type(:read) do
        authorize_if always()
      end
    end
  end

  defmodule TransactionEvents do
    use Ash.Signals

    signals do
      signal :preparing do
        phase :before_action
        argument :title, :string, allow_nil?: false
      end

      signal :writing do
        argument :title, :string, allow_nil?: false
      end

      signal :committed do
        phase :after_transaction
        argument :title, :string, allow_nil?: false
      end
    end
  end

  defmodule TransactionPublisher do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Mnesia

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]

      create :before_write do
        accept [:title]
        emit TransactionEvents, :preparing, phase: :before_action
      end

      create :after_write do
        accept [:title]
        emit TransactionEvents, :writing
      end

      create :after_commit do
        accept [:title]
        emit TransactionEvents, :committed, phase: :after_transaction
      end
    end
  end

  defmodule TransactionListener do
    use Ash.Resource, domain: Ash.Test.Domain, data_layer: Ash.DataLayer.Mnesia

    attributes do
      uuid_primary_key :id
      attribute :title, :string, allow_nil?: false, public?: true
    end

    actions do
      defaults [:read]

      create :record do
        accept [:title]
        validate attribute_does_not_equal(:title, "blocked")
      end
    end

    signals_in do
      from TransactionEvents do
        on :preparing, :record
        on :writing, :record_writing, action: :record
        on :committed, :record_commit, action: :record
      end
    end
  end

  test "native and Spark guards control delivery to a listener that requires signal authorization" do
    source = """
    spark 1
    signals SparkExamples.SignalParity.Events do
      signals do
        signal :published do
          argument :title, :string, allow_nil?: false
        end
      end
    end
    resource SparkExamples.SignalParity.Publisher do
      domain SparkExamples.SignalParity
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end
      actions do
        create :publish do
          accept [:title]
          argument :headline, :string, allow_nil?: false
          argument :deliver?, :boolean, default: true
          emit SparkExamples.SignalParity.Events, :published do
            values [title: arg(:headline)]
            where delivery_enabled(:deliver?, true)
          end
        end
      end
    end
    resource SparkExamples.SignalParity.Listener do
      domain SparkExamples.SignalParity
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end
      actions do
        defaults [:read]
        create :record do accept [:title] end
      end
      signals_in do
        from SparkExamples.SignalParity.Events do
          on :published, :record
        end
      end
      policies do
        policy action(:record) do
          authorize_if signal_in(SparkExamples.SignalParity.Events, :published)
        end
        policy action_type(:read) do authorize_if always() end
      end
    end
    """

    behaviors = [
      validation: [
        delivery_enabled: [
          implementation: Ash.Resource.Validation.ArgumentEquals,
          arguments: [
            argument: [type: :atom, required: true],
            value: [type: :boolean, required: true]
          ]
        ]
      ]
    ]

    [guard_prefix, _] = String.split(source, "where delivery_enabled", parts: 2)

    for {suffix, expected} <- [
          {"where ", "delivery_enabled"},
          {"where delivery_enabled(:deliver?, ", "true"}
        ] do
      items =
        Ash.SparkFile.Completion.items(
          guard_prefix <> suffix,
          [],
          %{},
          fn -> [] end,
          source,
          fn -> %{} end,
          behaviors
        )

      assert Enum.any?(items, &(&1.label == expected))
    end

    modules =
      [{"signal_parity.spark", source}]
      |> Ash.SparkFile.compile!(behaviors: behaviors)
      |> Code.compile_string("generated_signal_parity.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {events, publisher, listener} <- [
          {Events, Publisher, Listener},
          {SparkExamples.SignalParity.Events, SparkExamples.SignalParity.Publisher,
           SparkExamples.SignalParity.Listener}
        ] do
      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.create(listener, %{title: "Direct call"}, action: :record, authorize?: true)

      assert_emits_signal(events, :published, %{title: "Ash"}, fn ->
        Ash.create!(publisher, %{title: "Stored title", headline: "Ash"},
          action: :publish,
          authorize?: true
        )
      end)

      assert %{title: "Quiet record"} =
               refute_emits_signal(events, :published, fn ->
                 Ash.create!(
                   publisher,
                   %{title: "Quiet record", headline: "Quiet", deliver?: false},
                   action: :publish,
                   authorize?: true
                 )
               end)

      assert [%{title: "Ash"}] = Ash.read!(listener, authorize?: true)
    end
  end

  test "Spark and native listeners have the same rollback boundary at each emission phase" do
    source = """
    spark 1
    signals SparkExamples.SignalTransactions.Events do
      signals do
        signal :preparing do
          phase :before_action
          argument :title, :string, allow_nil?: false
        end
        signal :writing do
          argument :title, :string, allow_nil?: false
        end
        signal :committed do
          phase :after_transaction
          argument :title, :string, allow_nil?: false
        end
      end
    end
    resource SparkExamples.SignalTransactions.Publisher do
      domain SparkExamples.SignalTransactions
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end
      actions do
        defaults [:read]
        create :before_write do
          accept [:title]
          emit SparkExamples.SignalTransactions.Events, :preparing, phase: :before_action
        end
        create :after_write do
          accept [:title]
          emit SparkExamples.SignalTransactions.Events, :writing
        end
        create :after_commit do
          accept [:title]
          emit SparkExamples.SignalTransactions.Events, :committed, phase: :after_transaction
        end
      end
    end
    resource SparkExamples.SignalTransactions.Listener do
      domain SparkExamples.SignalTransactions
      storage mnesia
      attributes do
        uuid_primary_key :id
        attribute :title, :string, allow_nil?: false, public?: true
      end
      actions do
        defaults [:read]
        create :record do
          accept [:title]
          validate attribute_does_not_equal(:title, "blocked")
        end
      end
      signals_in do
        from SparkExamples.SignalTransactions.Events do
          on :preparing, :record
          on :writing, :record_writing, action: :record
          on :committed, :record_commit, action: :record
        end
      end
    end
    """

    modules =
      [{"signal_transactions.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_signal_transactions.ex")

    pairs = [
      {TransactionPublisher, TransactionListener},
      {SparkExamples.SignalTransactions.Publisher, SparkExamples.SignalTransactions.Listener}
    ]

    native_resources = [TransactionPublisher, TransactionListener]
    spark_domain = SparkExamples.SignalTransactions
    Ash.DataLayer.Mnesia.start(Ash.Test.Domain, native_resources)
    Ash.DataLayer.Mnesia.start(spark_domain)

    on_exit(fn ->
      for resource <- native_resources ++ Ash.Domain.Info.resources(spark_domain) do
        :mnesia.delete_table(Ash.DataLayer.Mnesia.Info.table(resource))
      end

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for {publisher, listener} <- pairs do
      assert {:error, blocked} = Ash.create(publisher, %{title: "blocked"}, action: :before_write)
      assert Exception.message(blocked) =~ "blocked"
      assert Ash.read!(publisher) == []
      assert Ash.read!(listener) == []

      assert {:error, blocked} = Ash.create(publisher, %{title: "blocked"}, action: :after_write)
      assert Exception.message(blocked) =~ "blocked"
      assert Ash.read!(publisher) == []
      assert Ash.read!(listener) == []

      assert {:error, blocked} = Ash.create(publisher, %{title: "blocked"}, action: :after_commit)
      assert Exception.message(blocked) =~ "blocked"
      assert [%{title: "blocked"}] = Ash.read!(publisher)
      assert Ash.read!(listener) == []

      for action <- [:before_write, :after_write, :after_commit] do
        title = Atom.to_string(action)
        assert %{title: ^title} = Ash.create!(publisher, %{title: title}, action: action)
      end

      assert Enum.sort(Enum.map(Ash.read!(listener), & &1.title)) ==
               ["after_commit", "after_write", "before_write"]

      assert Enum.sort(Enum.map(Ash.read!(publisher), & &1.title)) ==
               ["after_commit", "after_write", "before_write", "blocked"]

      assert %Ash.BulkResult{status: :success} =
               Ash.bulk_create([%{title: "first"}, %{title: "second"}], publisher, :after_commit)

      assert Enum.sort(Enum.map(Ash.read!(listener), & &1.title)) ==
               ["after_commit", "after_write", "before_write", "first", "second"]
    end
  end
end
