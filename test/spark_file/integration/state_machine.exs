# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

Code.append_path(System.fetch_env!("SPARK_CHECK_EXTENSION_EBIN"))

if !Code.ensure_loaded?(AshStateMachine) do
  raise "The compiled ash_state_machine dependency is required"
end

defmodule SparkIntegration.NativeDomain do
  use Ash.Domain, validate_config_inclusion?: false

  resources do
    resource SparkIntegration.NativeTicket
  end
end

defmodule SparkIntegration.NativeTicket do
  use Ash.Resource,
    domain: SparkIntegration.NativeDomain,
    data_layer: Ash.DataLayer.Ets,
    extensions: [AshStateMachine]

  attributes do
    uuid_primary_key :id
    attribute :title, :string
  end

  actions do
    defaults create: [:title]

    read :list do
      primary? true
      argument :search, :string
      filter expr(contains(title, ^arg(:search)))
    end

    update :accept do
      require_atomic? false
      change transition_state(:accepted)
      change transition_state(:archived), where: [action_is(:archive)]
    end

    update :archive do
      require_atomic? false
      change next_state()
    end
  end

  state_machine do
    initial_states([:pending])
    default_initial_state(:pending)

    transitions do
      transition(:accept, from: :pending, to: :accepted)
      transition(:archive, from: :accepted, to: :archived)
    end
  end
end

path = Path.join(__DIR__, "state_machine.spark")

[{path, File.read!(path)}]
|> Ash.SparkFile.compile!(extensions: [resource: [Ash.SparkFile.StateMachine]])
|> Code.compile_string()

native = SparkIntegration.NativeTicket
spark = SparkIntegration.StateMachine.Ticket

shape = fn resource ->
  Enum.map(AshStateMachine.Info.state_machine_transitions(resource), fn transition ->
    {transition.action, transition.from, transition.to}
  end)
end

if shape.(native) != shape.(spark) do
  raise "Native and Spark state machines compiled different transitions"
end

for resource <- [native, spark] do
  %{state: :pending} = ticket = Ash.create!(resource, %{title: "Scheduled work"})
  {:error, %Ash.Error.Invalid{errors: errors}} = Ash.update(ticket, %{}, action: :archive)
  true = Enum.any?(errors, &(Exception.message(&1) =~ "no next state available"))
  %{state: :accepted} = ticket = Ash.update!(ticket, %{}, action: :accept)
  %{state: :archived} = Ash.update!(ticket, %{}, action: :archive)

  [%{state: :archived}] =
    resource |> Ash.Query.for_read(:list, %{search: "Scheduled"}) |> Ash.read!()
end

IO.puts(
  "Native and Spark state machines agree on transitions, invalid updates, and filtered reads."
)
