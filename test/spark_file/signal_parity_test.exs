# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.SignalParityTest do
  use ExUnit.Case, async: false

  import Ash.Signals.Test, only: [assert_emits_signal: 4]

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
        emit Events, :published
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

  test "native and Spark listeners authorize the signal delivery and reject direct calls" do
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
          emit SparkExamples.SignalParity.Events, :published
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

    modules =
      [{"signal_parity.spark", source}]
      |> Ash.SparkFile.compile!()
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
        Ash.create!(publisher, %{title: "Ash"}, action: :publish, authorize?: true)
      end)

      assert [%{title: "Ash"}] = Ash.read!(listener, authorize?: true)
    end
  end
end
