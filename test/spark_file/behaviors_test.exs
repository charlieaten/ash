# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.BehaviorsTest do
  use ExUnit.Case, async: false

  alias Ash.SparkFile
  alias Ash.SparkFile.{Completion, Diagnostics}
  alias SparkExamples.RegisteredBehavior.Signals

  import Ash.Signals.Test, only: [assert_emits_signal: 4, refute_emits_signal: 3]

  defmodule ActorIsAdmin do
    use Ash.Policy.SimpleCheck

    @impl true
    def describe(_opts), do: "the actor is an admin"

    @impl true
    def match?(actor, _context, _opts), do: match?(%{role: :admin}, actor)
  end

  defmodule ValidTaxId do
    use Ash.Resource.Validation

    @impl true
    def describe(_opts), do: [message: "must start with TAX-"]

    @impl true
    def validate(changeset, opts, _context) do
      field = Keyword.fetch!(opts, :field)

      case Ash.Changeset.get_attribute(changeset, field) do
        "TAX-" <> <<_first, _rest::binary>> -> :ok
        _ -> {:error, field: field, message: "must start with TAX-"}
      end
    end
  end

  defmodule NormalizeTitle do
    use Ash.Resource.Change

    @impl true
    def change(changeset, opts, _context) do
      Ash.Changeset.update_change(changeset, Keyword.fetch!(opts, :field), &String.trim/1)
    end
  end

  defmodule FormatTitle do
    use Ash.Resource.Change

    @impl true
    def change(changeset, opts, _context) do
      Ash.Changeset.update_change(
        changeset,
        Keyword.fetch!(opts, :field),
        fn title ->
          opts
          |> Keyword.fetch!(:formatter)
          |> List.wrap()
          |> Enum.reduce(title, fn formatter, title -> formatter.(title) end)
        end
      )
    end
  end

  defmodule TitleExtension do
    use Spark.Dsl.Extension, sections: []

    def spark_file_behaviors do
      [change: [trim_title: registration(), trim_subtitle: registration()]]
    end

    def registration do
      [
        qualifier: __MODULE__,
        implementation: NormalizeTitle,
        arguments: [field: [type: {:in, [:title]}, required: true]]
      ]
    end
  end

  defmodule RunPipeline do
    use Ash.Resource.Change

    @impl true
    def change(changeset, options, _context) do
      %{first: {:trim, trim}, last: {:uppercase, uppercase}} = options[:pipeline]
      Ash.Changeset.update_change(changeset, :title, fn title -> uppercase.(trim.(title)) end)
    end
  end

  defmodule WithTitle do
    use Ash.Resource.Preparation

    @impl true
    def prepare(query, opts, _context) do
      Ash.Query.filter_input(query, %{title: Keyword.fetch!(opts, :title)})
    end
  end

  defmodule DisplayLabel do
    use Ash.Resource.Calculation

    @impl true
    def calculate(records, opts, _context) do
      Enum.map(records, fn _ -> Keyword.fetch!(opts, :text) end)
    end
  end

  defmodule QueryLabelExtension do
    use Spark.Dsl.Extension, sections: []

    def spark_file_behaviors do
      [
        calculation: [
          extension_label: [
            implementation: DisplayLabel,
            arguments: [text: [type: :string, required: true]]
          ]
        ]
      ]
    end
  end

  defmodule Greeting do
    use Ash.Resource.Actions.Implementation

    @impl true
    def run(input, opts, _context) do
      {:ok, Keyword.fetch!(opts, :prefix) <> Ash.ActionInput.get_argument(input, :name)}
    end
  end

  @behaviors [
    policy_check: [actor_is_admin: [implementation: ActorIsAdmin, arguments: []]],
    validation: [
      valid_tax_id: [
        implementation: ValidTaxId,
        arguments: [field: [type: {:in, [:tax_id]}, required: true]]
      ]
    ],
    change: [
      normalize_title: [
        implementation: NormalizeTitle,
        arguments: [field: [type: :atom, required: true]]
      ]
    ],
    preparation: [
      with_title: [
        implementation: WithTitle,
        arguments: [title: [type: {:in, ["Example", "Other"]}, required: true]]
      ]
    ],
    calculation: [
      display_label: [
        implementation: DisplayLabel,
        arguments: [text: [type: {:in, ["Post", "Blog"]}, required: true]]
      ]
    ],
    action_implementation: [
      greeting: [
        implementation: Greeting,
        arguments: [prefix: [type: {:in, ["Hi ", "Hello "]}, required: true]]
      ]
    ]
  ]

  defmodule TextFormatter do
    @callback format(String.t(), keyword()) :: String.t()
  end

  defmodule PrefixFormatter do
    @behaviour TextFormatter

    @impl true
    def format(text, opts), do: Keyword.fetch!(opts, :prefix) <> text
  end

  defmodule TextBuiltins do
    def plain(), do: {PrefixFormatter, prefix: ""}
  end

  defmodule TextExtensions do
    defmodule FormatRule do
      defstruct [:formatter, __spark_metadata__: nil]
    end

    @rule %Spark.Dsl.Entity{
      name: :validate,
      args: [:formatter],
      target: FormatRule,
      schema: [formatter: [type: {:spark_behaviour, TextFormatter, TextBuiltins}]]
    }

    @section %Spark.Dsl.Section{
      name: :text_formats,
      imports: [TextBuiltins],
      entities: [@rule],
      schema: [
        title: [type: {:spark_behaviour, TextFormatter}],
        subtitle: [type: {:spark_behaviour, TextFormatter, TextBuiltins}]
      ]
    }

    use Spark.Dsl.Extension, sections: [@section]
  end

  defmodule ReviewRules do
    defmodule Rule do
      defstruct [:check, :on_pass, __spark_metadata__: nil]
    end

    @validation {:spark_function_behaviour, Ash.Resource.Validation,
                 Ash.Resource.Validation.Builtins, {Ash.Resource.Validation.Function, 2}}
    @change {:spark_function_behaviour, Ash.Resource.Change, Ash.Resource.Change.Builtins,
             {Ash.Resource.Change.Function, 2}}

    @tagged_hook {:or,
                  [
                    @validation,
                    {:tagged_tuple, :check, @validation},
                    {:tagged_tuple, :then, @change}
                  ]}

    @rule %Spark.Dsl.Entity{
      name: :rule,
      args: [:check],
      target: Rule,
      schema: [check: [type: @validation], on_pass: [type: @change]]
    }

    @rules %Spark.Dsl.Section{
      name: :review_rules,
      imports: [Ash.Resource.Validation.Builtins, Ash.Resource.Change.Builtins],
      schema: [
        gate: [type: {:wrap_list, @validation}],
        handler: [type: {:or, [@validation, @change]}],
        handlers: [type: {:list, {:or, [@validation, @change]}}],
        hooks: [type: {:map, :atom, {:or, [@change, {:tuple, [@validation, @change]}]}}],
        tagged_hooks: [type: {:list, @tagged_hook}],
        wrapped_hooks: [type: {:wrap_list, @tagged_hook}],
        strict_hook: [
          type: {:or, [{:tagged_tuple, :check, @validation}, {:tagged_tuple, :then, @change}]}
        ],
        review_options: [
          type: :keyword_list,
          keys: [
            check: [type: @validation],
            handlers: [
              type: :map,
              keys: [
                on_pass: [type: @change],
                on_retry: [type: {:list, {:non_empty_keyword_list, [check: [type: @validation]]}}]
              ]
            ]
          ]
        ]
      ],
      entities: [@rule]
    }

    use Spark.Dsl.Extension, sections: [@rules]
  end

  @source """
  spark 1
  signals SparkExamples.RegisteredBehavior.Signals do
    signals do
      signal :published do
        argument :title, :string, allow_nil?: false
      end
    end
  end

  resource SparkExamples.RegisteredBehavior.Post do
    domain SparkExamples.RegisteredBehavior
    storage ets
    ets do private? true end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, public?: true, constraints: [trim?: false]
      attribute :tax_id, :string, public?: true
    end

    pipelines do
      pipeline :normalize do
        change normalize_title(:title)
      end
    end

    actions do
      defaults [:read]

      read :examples do
        prepare with_title("Example")
      end

      action :restricted_greet, :string do
        argument :name, :string, allow_nil?: false
        run greeting("Hi ")
      end

      action :greet, :string do
        argument :name, :string, allow_nil?: false
        run greeting("Hi ")
      end

      create :publish do
        accept [:title, :tax_id]
        validate valid_tax_id(:tax_id)
        change normalize_title(field: :title)
      end

      create :publish_inline do
        accept [:title, :tax_id]
        change normalize_title(:title), where: [valid_tax_id(:tax_id)]
      end

      create :publish_with_pipeline do
        accept [:title, :tax_id]
        pipe_through :normalize, where: [valid_tax_id(:tax_id)]
        emit SparkExamples.RegisteredBehavior.Signals, :published do
          where [valid_tax_id(:tax_id)]
        end
      end

      create :publish_block do
        accept [:title, :tax_id]
        change normalize_title(:title) do
          where [all([valid_tax_id(:tax_id)])]
        end
      end
    end

    calculations do
      calculate :label, :string, display_label("Post")
      calculate :inline_label, :string, calculation: display_label("Blog")

      calculate :block_label, :string do
        calculation display_label(text: "Post")
      end
    end

    policies do
      policy [action(:restricted_greet), matches("actor is an editor", implementation(actor_is_editor))] do
        authorize_if always()
      end

      policy action([:read, :examples, :greet, :publish, :publish_inline, :publish_block, :publish_with_pipeline]) do
        authorize_if actor_is_admin()
      end
    end
  end
  """

  def actor_is_editor(actor, _context), do: match?(%{role: :editor}, actor)

  @bindings %{"actor_is_editor" => &__MODULE__.actor_is_editor/2}

  test "registered changes validate and complete named callbacks and callback lists" do
    source = """
    spark 1
    resource SparkExamples.CallbackBehavior.Post do
      storage embedded

      attributes do
        attribute :title, :string, public?: true
      end

      actions do
        create :publish do
          accept [:title]
          change format_title(:title, formatter: implementation(uppercase_title))
        end
        create :publish_with_formatters do
          accept [:title]
          change format_title(:title, formatter: [implementation(trim_title), implementation(uppercase_title)])
        end
      end
    end
    """

    behaviors = [
      change: [
        format_title: [
          implementation: FormatTitle,
          arguments: [
            field: [type: :atom, required: true],
            formatter: [type: {:or, [{:fun, 1}, {:list, {:fun, 1}}]}, required: true]
          ]
        ]
      ]
    ]

    bindings =
      Map.merge(@bindings, %{
        "uppercase_title" => &String.upcase/1,
        "trim_title" => &String.trim/1,
        "formatters" => [&String.trim/1]
      })

    resource = SparkExamples.CallbackBehavior.Post

    generated =
      SparkFile.compile!([{"callback_behavior.spark", source}],
        behaviors: behaviors,
        bindings: bindings
      )

    Code.compile_string(generated)

    on_exit(fn ->
      :code.purge(resource)
      :code.delete(resource)
    end)

    assert %{title: "ASH"} = Ash.create!(resource, %{title: "Ash"}, action: :publish)

    assert %{title: "ASH"} =
             Ash.create!(resource, %{title: " Ash "}, action: :publish_with_formatters)

    invalid =
      String.replace(source, "implementation(uppercase_title)", "implementation(actor_is_editor)")

    assert [
             %{line: 12, column: 45, end_column: 76, message: direct_error},
             %{line: 16, column: 45, end_column: 106, message: list_error}
           ] =
             Diagnostics.check([{"callback_behavior.spark", invalid}],
               behaviors: behaviors,
               bindings: bindings
             )

    assert direct_error =~ "invalid change 'format_title'"
    assert direct_error =~ "expected function of arity 1"
    assert list_error =~ "invalid change 'format_title'"
    assert list_error =~ "invalid list in :formatter option"
    assert list_error =~ "element at position 1"

    [prefix, _rest] = String.split(source, "formatter: implementation", parts: 2)

    for {argument, expected} <- [
          {"implementation(", ["formatters", "trim_title", "uppercase_title"]},
          {"formatter: implementation(", ["formatters", "trim_title", "uppercase_title"]},
          {"[implementation(", ["trim_title", "uppercase_title"]},
          {"formatter: [implementation(trim_title), implementation(",
           ["trim_title", "uppercase_title"]}
        ] do
      items =
        Completion.items(
          prefix <> argument,
          [],
          bindings,
          fn -> [] end,
          nil,
          fn -> %{} end,
          behaviors
        )

      assert Enum.map(items, & &1.label) == expected
    end
  end

  test "registered behavior schemas validate and complete callbacks in maps and tuples" do
    source = """
    spark 1
    resource SparkExamples.StructuredCallbacks do
      storage embedded
      attributes do
        attribute :title, :string, public?: true
      end
      actions do
        create :publish do
          accept [:title]
          change run_pipeline(%{:first => {:trim, implementation(trim)}, last: {:uppercase, implementation(uppercase)}})
        end
      end
    end
    """

    behaviors = [
      change: [
        run_pipeline: [
          implementation: RunPipeline,
          arguments: [
            pipeline: [type: {:map, :atom, {:tuple, [:atom, {:fun, 1}]}}, required: true]
          ]
        ]
      ]
    ]

    bindings = %{
      "trim" => &String.trim/1,
      "uppercase" => &String.upcase/1,
      "split" => &String.split/2
    }

    module = SparkExamples.StructuredCallbacks

    [{"pipeline.spark", source}]
    |> SparkFile.compile!(behaviors: behaviors, bindings: bindings)
    |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    assert %{title: "SPARK"} = Ash.create!(module, %{title: " Spark "}, action: :publish)

    invalid = String.replace(source, "implementation(uppercase)", "implementation(split)")

    assert [%{line: 10, column: 26, message: message}] =
             Diagnostics.check([{"pipeline.spark", invalid}],
               behaviors: behaviors,
               bindings: bindings
             )

    assert message =~ "invalid change 'run_pipeline'"
    assert message =~ "arity 1"

    [prefix, _tail] = String.split(source, "implementation(uppercase)", parts: 2)

    items =
      Completion.items(
        prefix <> "implementation(",
        [],
        bindings,
        fn -> [] end,
        nil,
        fn -> %{} end,
        behaviors
      )

    assert Enum.map(items, & &1.label) == ~w(trim uppercase)
  end

  test "registered calls run in the native Ash pipeline" do
    modules =
      [{"registered.spark", @source}]
      |> SparkFile.compile!(behaviors: @behaviors, bindings: @bindings)
      |> Code.compile_string("generated_registered_behaviors.ex")

    resource = SparkExamples.RegisteredBehavior.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    input = %{title: " Example ", tax_id: "TAX-42"}
    admin = %{role: :admin}

    assert {:ok, %{id: example_id, title: "Example"}} =
             Ash.create(resource, input, action: :publish, actor: admin, authorize?: true)

    assert {:ok, _other} =
             Ash.create(resource, %{input | title: "Other"},
               action: :publish,
               actor: admin,
               authorize?: true
             )

    assert {:ok, [%{id: ^example_id, label: "Post", inline_label: "Blog", block_label: "Post"}]} =
             resource
             |> Ash.Query.load([:label, :inline_label, :block_label])
             |> Ash.read(action: :examples, actor: admin, authorize?: true)

    assert {:ok, "Hi Ada"} =
             resource
             |> Ash.ActionInput.for_action(:greet, %{name: "Ada"}, actor: admin)
             |> Ash.run_action(authorize?: true)

    assert {:ok, "Hi Ada"} =
             resource
             |> Ash.ActionInput.for_action(:restricted_greet, %{name: "Ada"},
               actor: %{role: :editor}
             )
             |> Ash.run_action(authorize?: true)

    assert {:error, %Ash.Error.Forbidden{}} =
             resource
             |> Ash.ActionInput.for_action(:restricted_greet, %{name: "Ada"}, actor: admin)
             |> Ash.run_action(authorize?: true)

    for action <- [:publish_inline, :publish_block] do
      assert {:ok, %{title: "Example"}} =
               Ash.create(resource, input, action: action, actor: admin, authorize?: true)

      assert {:ok, %{title: " Example "}} =
               Ash.create(resource, %{input | tax_id: "invalid"},
                 action: action,
                 actor: admin,
                 authorize?: true
               )
    end

    assert {:ok, %{title: "Example"}} =
             assert_emits_signal(Signals, :published, %{title: "Example"}, fn ->
               Ash.create(resource, input,
                 action: :publish_with_pipeline,
                 actor: admin,
                 authorize?: true
               )
             end)

    assert {:ok, %{title: " Example "}} =
             refute_emits_signal(Signals, :published, fn ->
               Ash.create(resource, %{input | tax_id: "invalid"},
                 action: :publish_with_pipeline,
                 actor: admin,
                 authorize?: true
               )
             end)

    assert {:error, %Ash.Error.Forbidden{}} =
             Ash.create(resource, input,
               action: :publish,
               actor: %{role: :editor},
               authorize?: true
             )

    assert {:error, %Ash.Error.Invalid{errors: errors}} =
             Ash.create(resource, %{input | tax_id: "invalid"},
               action: :publish,
               actor: admin,
               authorize?: true
             )

    assert [%Ash.Error.Changes.InvalidAttribute{field: :tax_id, message: "must start with TAX-"}] =
             errors
  end

  test "enabled extensions contribute behavior calls to the compiler and completion" do
    header = """
    spark 1
    resource SparkExamples.ExtensionBehavior.Post do
      domain SparkExamples.ExtensionBehavior
      storage ets
    """

    extension = "  use_options extensions: [#{inspect(TitleExtension)}]\n"

    body = """
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
      end
      actions do
        create :publish do
          accept [:title]
          change trim_title(:title)
          change #{inspect(TitleExtension)}.trim_title(:title)
        end
      end
    end
    """

    source = header <> extension <> body
    prefix = source |> String.split("trim_title", parts: 2) |> hd()

    labels = fn prefix -> Enum.map(Completion.items(prefix), & &1.label) end
    assert "trim_title" in labels.(prefix)
    assert ":title" in labels.(prefix <> "trim_title(")
    refute "trim_title" in labels.(String.replace(prefix, extension, ""))

    assert_raise CompileError, ~r/unknown change 'trim_title'/, fn ->
      SparkFile.compile!([{"without_extension.spark", header <> body}])
    end

    registrations = [change: [trim_title: TitleExtension.registration()]]

    assert [%{file: "extension.spark", line: 2, column: 0, end_column: 8, message: message}] =
             Diagnostics.check([{"extension.spark", source}], behaviors: registrations)

    assert message =~ "#{inspect(TitleExtension)}: Spark behavior 'trim_title' conflicts"

    assert_raise CompileError, ~r/extension.spark:2: .*trim_title.*conflicts/, fn ->
      SparkFile.compile!([{"extension.spark", source}], behaviors: registrations)
    end

    items = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, fn -> [] end, nil, fn -> %{} end, registrations)
    end

    assert Enum.any?(items.(""), &(&1.label == "trim_subtitle"))
    assert Enum.any?(items.("trim_subtitle("), &(&1.label == ":title"))

    modules = [{"extension.spark", source}] |> SparkFile.compile!() |> Code.compile_string()
    resource = SparkExamples.ExtensionBehavior.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert %{title: "Spark"} = Ash.create!(resource, %{title: " Spark "}, action: :publish)
  end

  test "a registered state machine adapter supplies transition helpers" do
    resource = SparkExamples.ImplicitStateMachine.Ticket

    section = """
      state_machine do
        initial_states [:pending]
        default_initial_state :pending
        extra_states [:archived]
        transitions do
          transition :accept, from: :pending, to: :accepted
        end
      end
    """

    source = """
    spark 1
    resource #{inspect(resource)} do
      domain SparkExamples.ImplicitStateMachine
      storage ets
      attributes do uuid_primary_key :id end
      actions do
        defaults [:read, create: []]
        update :accept do
          require_atomic? false
          change transition_state(:accepted)
        end
      end
    #{section}end
    """

    extensions = [resource: [Ash.SparkFile.StateMachine]]

    diagnostics = fn source ->
      Diagnostics.check([{"state_machine.spark", source}], extensions: extensions)
      |> Enum.filter(&(&1.severity == :error))
      |> Enum.map(& &1.message)
    end

    labels = fn source ->
      [prefix, _] = String.split(source, "transition_state", parts: 2)

      Completion.items(prefix, extensions, %{}, fn -> [source] end, source)
      |> Enum.map(& &1.label)
    end

    inactive = String.replace(source, section, "")

    assert Enum.any?(Diagnostics.check([{"unregistered_state_machine.spark", source}]), fn
             %{message: "unknown resource section 'state_machine'"} -> true
             _ -> false
           end)

    if Code.ensure_loaded?(AshStateMachine) do
      assert diagnostics.(inactive) == ["unknown change 'transition_state'"]
      refute "transition_state" in labels.(inactive)

      fragment = SparkExamples.ImplicitStateMachine.Machine

      on_exit(fn ->
        Ash.DataLayer.Ets.stop(resource)

        for module <- [resource, fragment, SparkExamples.ImplicitStateMachine] do
          :code.purge(module)
          :code.delete(module)
        end
      end)

      assert [] = diagnostics.(source)
      assert "transition_state" in labels.(source)

      inherited =
        inactive
        |> String.replace(
          "  storage ets\n",
          "  storage ets\n  use_options fragments: [#{inspect(fragment)}]\n"
        )
        |> Kernel.<>("\nfragment #{inspect(fragment)} for resource do\n#{section}end\n")

      assert [] = diagnostics.(inherited)
      assert "transition_state" in labels.(inherited)

      for input <- [source, inherited],
          suffix <- ["transition_state(", "transition_state(target: :"] do
        [prefix, _rest] = String.split(input, "transition_state", parts: 2)
        items = Completion.items(prefix <> suffix, extensions, %{}, fn -> [input] end, input)

        assert Enum.map(items, & &1.label) |> Enum.filter(&String.starts_with?(&1, ":")) == [
                 ":accepted"
               ]
      end

      unknown =
        String.replace(source, "transition_state(:accepted)", "transition_state(:accpted)")

      assert [%{line: line, column: column, end_column: last, message: message}] =
               Enum.filter(
                 Diagnostics.check([{"state_machine.spark", unknown}], extensions: extensions),
                 &(&1.severity == :error)
               )

      assert message =~ "transition_state: unknown state :accpted"

      assert binary_part(Enum.at(String.split(unknown, "\n"), line - 1), column, last - column) ==
               ":accpted"

      unreachable =
        String.replace(source, "transition_state(:accepted)", "transition_state(:archived)")

      assert [message] = diagnostics.(unreachable)
      assert message =~ "state :archived is not a target of action :accept"

      assert [] = diagnostics.(inherited)
      assert %{state: :pending} = ticket = Ash.create!(resource, %{})
      assert %{state: :accepted} = Ash.update!(ticket, %{}, action: :accept)
    end
  end

  test "counter changes preserve Ash rollover and optimistic locking" do
    source = """
    spark 1
    resource SparkExamples.CounterOptions.Counter do
      domain SparkExamples.CounterOptions
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :version, :integer, default: 0
      end

      actions do
        defaults [read, create]

        update :bump do
          require_atomic? false
          change increment(:version, amount: 2, overflow_limit: 3)
        end

        update :lock do
          require_atomic? false
          change optimistic_lock(:version)
        end
      end
    end
    """

    modules = [{"counter_options.spark", source}] |> SparkFile.compile!() |> Code.compile_string()
    resource = SparkExamples.CounterOptions.Counter

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert %{version: 0} = counter = Ash.create!(resource, %{})
    assert %{version: 2} = counter = Ash.update!(counter, %{}, action: :bump)
    assert %{version: 2} = counter = Ash.update!(counter, %{}, action: :bump)
    assert %{version: 3} = Ash.update!(counter, %{}, action: :lock)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
             Ash.update(counter, %{}, action: :lock)
  end

  test "a registered change accepts an Ash expression and validates it as an option" do
    source = """
    spark 1
    resource SparkExamples.ExpressionBehavior.Post do
      domain SparkExamples.ExpressionBehavior
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :state, :atom, public?: true
        attribute :title, :string, public?: true
      end
      actions do
        defaults [:read, create: [:state, :title]]
        update :rename do
          accept [:title]
          change only_where(expr(state == :ready))
        end
      end
    end
    """

    behaviors = fn type ->
      [
        change: [
          only_where: [
            implementation: Ash.Resource.Change.Filter,
            arguments: [filter: [type: type, required: true]]
          ]
        ]
      ]
    end

    sources = [{"expression_argument.spark", source}]

    modules =
      sources
      |> SparkFile.compile!(behaviors: behaviors.(:any))
      |> Code.compile_string()

    resource = SparkExamples.ExpressionBehavior.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    ready = Ash.create!(resource, %{state: :ready, title: "Original"})
    draft = Ash.create!(resource, %{state: :draft, title: "Original"})

    assert {:ok, %{title: "Updated"}} = Ash.update(ready, %{title: "Updated"}, action: :rename)
    assert {:error, _} = Ash.update(draft, %{title: "Updated"}, action: :rename)
    assert %{title: "Original"} = Ash.get!(resource, draft.id)

    invalid_sources =
      [
        {"expression_argument.spark",
         String.replace(source, "ExpressionBehavior", "InvalidExpressionBehavior")}
      ]

    assert [%{line: 14, column: 24, end_column: 45, message: message}] =
             Task.await(
               Task.async(fn ->
                 SparkFile.Diagnostics.check(invalid_sources, behaviors: behaviors.(:integer))
               end)
             )

    assert message =~ "invalid change 'only_where'"
    assert message =~ "expected integer"
  end

  defmodule GuardedChange do
    use Ash.Resource.Change

    @impl true
    def change(changeset, options, context) do
      %{check: {validation, options}, on_pass: {change, change_options}} = options[:plan]

      with {:ok, options} <- Ash.Resource.Validation.init(validation, options),
           :ok <-
             Ash.Resource.Validation.validate(
               validation,
               changeset,
               options,
               %Ash.Resource.Validation.Context{
                 actor: context.actor
               }
             ) do
        Ash.Resource.Change.change(change, changeset, change_options, context)
      else
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end
  end

  test "registered helpers compose through the behavior types in their argument schemas" do
    source = """
    spark 1
    resource SparkExamples.ComposedBehavior.Post do
      domain SparkExamples.ComposedBehavior
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :tax_id, :string
        attribute :title, :string
      end
      actions do
        defaults [:read]
        create :publish do
          accept [:tax_id, :title]
          change guarded(plan: %{
            check: all([valid_tax_id(:tax_id), present(:title)]),
            on_pass: normalize_title(:title)
          })
        end
      end
    end
    """

    arguments = [
      plan: [
        required: true,
        type: :map,
        keys: [
          check: [type: Ash.Resource.Validation.validation_type(), required: true],
          on_pass: [type: Ash.Resource.Change.schema()[:change][:type], required: true]
        ]
      ]
    ]

    registrations =
      Keyword.update!(@behaviors, :change, fn changes ->
        changes ++ [guarded: [implementation: GuardedChange, arguments: arguments]]
      end)

    file = "compose_behaviors.spark"
    resource = SparkExamples.ComposedBehavior.Post

    modules =
      [{file, source}]
      |> SparkFile.compile!(behaviors: registrations)
      |> Code.compile_string()

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert %{title: "Publish"} =
             Ash.create!(resource, %{tax_id: "TAX-001", title: " Publish "}, action: :publish)

    assert {:error, error} =
             Ash.create(resource, %{tax_id: "001", title: " Publish "}, action: :publish)

    assert Exception.message(error) =~ "must start with TAX-"

    for {segment, included, excluded} <- [
          {"check: ", "valid_tax_id", "normalize_title"},
          {"on_pass: ", "normalize_title", "valid_tax_id"},
          {"all([valid_tax_id(", ":tax_id", "normalize_title"}
        ] do
      [prefix, _] = String.split(source, segment, parts: 2)

      labels =
        Completion.items(
          prefix <> segment,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          registrations
        )
        |> Enum.map(& &1.label)

      assert included in labels
      refute excluded in labels
    end

    for {before, after_text, token, message} <- [
          {"all([valid_tax_id", "all([normalize_title", "normalize_title",
           "unknown validation 'normalize_title'"},
          {"valid_tax_id(:tax_id)", "valid_tax_id(:other)", ":other",
           "invalid validation 'valid_tax_id'"}
        ] do
      invalid = String.replace(source, before, after_text)

      assert [%{file: ^file, severity: :error, message: actual} = error] =
               Diagnostics.check([{file, invalid}], behaviors: registrations)

      assert actual =~ message
      line = invalid |> String.split("\n") |> Enum.at(error.line - 1)
      assert binary_part(line, error.column, error.end_column - error.column) == token
    end
  end

  defmodule ProvidedCalculation do
    use Ash.Resource.Calculation

    @impl true
    def expression(opts, _context), do: Keyword.fetch!(opts, :value)
  end

  defmodule ProvidedPolicyFilter do
    use Ash.Policy.FilterCheck

    @impl true
    def describe(_opts), do: "the registered filter matches"

    @impl true
    def filter(_actor, _context, opts), do: Keyword.fetch!(opts, :filter)
  end

  test "expressions passed to registered calculations and policy checks get contextual feedback" do
    source = """
    spark 1
    resource SparkExamples.ProvidedExpressions.Post do
      domain SparkExamples.ProvidedExpressions
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do
        defaults [:read, create: [:title]]
      end

      calculations do
        calculate :label, :string, provided_value(value: expr(title <> "!"))
      end

      code_interface do
        define :with_values do
          action :read
          default_options [query: [
            calculate: {:heading, :string, expr(title <> "?")},
            calculate: {:caption, :string, provided_value(value: expr(title <> "."))}
          ]]
        end
      end

      policies do
        policy action_type(:create) do
          authorize_if always()
        end

        policy action_type(:read) do
          authorize_if matches_filter(expr(title == "Visible"))
        end
      end
    end
    """

    behaviors = [
      calculation: [
        provided_value: [
          implementation: ProvidedCalculation,
          arguments: [value: [type: :any, required: true]]
        ]
      ],
      policy_check: [
        matches_filter: [
          implementation: ProvidedPolicyFilter,
          arguments: [filter: [type: :any, required: true]]
        ]
      ]
    ]

    resource = SparkExamples.ProvidedExpressions.Post

    on_exit(fn ->
      for module <- [resource, SparkExamples.ProvidedExpressions] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check([{"expressions.spark", source}], behaviors: behaviors)
    assert %{id: visible} = Ash.create!(resource, %{title: "Visible"}, authorize?: true)
    Ash.create!(resource, %{title: "Hidden"}, authorize?: true)

    assert [%{id: ^visible, label: "Visible!"}] =
             resource |> Ash.Query.load(:label) |> Ash.read!(authorize?: true)

    require Ash.Expr

    assert [%{id: ^visible, calculations: %{caption: "Visible.", tagged: {:label, "Visible"}}}] =
             resource
             |> Ash.Query.calculate(:caption, :string, {
               ProvidedCalculation,
               value: Ash.Expr.expr(title <> ".")
             })
             |> Ash.Query.calculate(:tagged, :term, Ash.Expr.expr({:label, title}))
             |> Ash.read!(authorize?: true)

    assert {:ok, [%{id: ^visible, calculations: %{heading: "Visible?", caption: "Visible."}}]} =
             apply(resource, :with_values, [[authorize?: true]])

    invalid_defaults =
      source
      |> String.replace(~s|expr(title <> "?")|, ~s|expr(titel <> "?")|)
      |> String.replace(~s|expr(title <> ".")|, ~s|expr(titel <> ".")|)

    diagnostics =
      Diagnostics.check([{"query_expressions.spark", invalid_defaults}], behaviors: behaviors)

    assert [
             %{severity: :error, line: first, message: "No such field titel" <> _},
             %{severity: :error, line: second, message: "No such field titel" <> _}
           ] = Enum.sort_by(diagnostics, & &1.line)

    assert second == first + 1
    assert Enum.map(diagnostics, &highlighted_text(invalid_defaults, &1)) == ["titel", "titel"]

    for {from, to, token} <- [
          {~s|expr(title <> "!")|, "expr(missing_calculation(title))", "missing_calculation"},
          {~s|expr(title == "Visible")|, "expr(missing_check(title))", "missing_check"},
          {"policy action_type(:read) do",
           "policy [action_type(:read), matches_filter(expr(missing_condition(title)))] do",
           "missing_condition"}
        ] do
      invalid = String.replace(source, from, to)

      assert [%{message: message} = diagnostic] =
               Diagnostics.check([{"invalid_expressions.spark", invalid}], behaviors: behaviors)

      assert message =~ "No such function #{token}"
      assert highlighted_text(invalid, diagnostic) == token
    end

    for marker <- [
          "provided_value(value: expr(",
          "matches_filter(expr(",
          "calculate: {:heading, :string, expr(",
          "calculate: {:caption, :string, provided_value(value: expr("
        ] do
      [prefix, _rest] = String.split(source, marker, parts: 2)

      items =
        Completion.items(
          prefix <> marker,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          behaviors
        )

      assert Enum.any?(items, &(&1.label == "title")), "missing title in #{marker}"
      assert Enum.any?(items, &(&1.label == "contains")), "missing contains in #{marker}"
    end
  end

  test "behaviors resolve by kind and highlight the call, invalid argument, or unknown key" do
    for {from, to, target, message} <- [
          {"actor_is_admin()", "actor_is_admin", "actor_is_admin",
           "write the 'actor_is_admin' helper call with parentheses"},
          {"actor_is_admin()", "valid_tax_id(:tax_id)", "valid_tax_id",
           "unknown policy check 'valid_tax_id'"},
          {"actor_is_admin()", "actor_is_admin(:extra)", "actor_is_admin",
           "expected at most 0 positional arguments"},
          {"valid_tax_id(:tax_id)", "valid_tax_id(:title)", ":title",
           "invalid validation 'valid_tax_id'"},
          {"normalize_title(field: :title)", "normalize_title()", "normalize_title",
           "invalid change 'normalize_title'"},
          {"normalize_title(field: :title)", ~s|normalize_title(field: "title")|, ~s|"title"|,
           "invalid change 'normalize_title'"},
          {"normalize_title(field: :title)", "normalize_title(fild: :title)", "fild",
           "unknown options [:fild]"},
          {~s|with_title("Example")|, ~s|with_title("Missing")|, ~s|"Missing"|,
           "invalid preparation 'with_title'"},
          {~s|with_title("Example")|, "valid_tax_id(:tax_id)", "valid_tax_id",
           "unknown preparation 'valid_tax_id'"},
          {~s|display_label("Post")|, ~s|display_label("Unknown")|, ~s|"Unknown"|,
           "invalid calculation 'display_label'"},
          {~s|greeting("Hi ")|, ~s|display_label("Post")|, "display_label",
           "unknown generic action implementation 'display_label'"}
        ] do
      source = String.replace(@source, from, to, global: false)

      assert [%{message: actual} = diagnostic] =
               Diagnostics.check([{"registered.spark", source}],
                 behaviors: @behaviors,
                 bindings: @bindings
               )

      assert highlighted_text(source, diagnostic) == target
      assert actual =~ message
    end
  end

  test "conditions locate errors inside nested or repeated validations" do
    for {from, to, target, message} <- [
          {"where: [valid_tax_id(:tax_id)]",
           ~s|where: [attribute_equals(:title, "🍕"), actor_is_admin()]|, "actor_is_admin",
           "unknown validation 'actor_is_admin'"},
          {"all([valid_tax_id(:tax_id)])",
           "all([valid_tax_id(:tax_id), any([negate(valid_tax_id(:title))])])", ":title",
           "invalid validation 'valid_tax_id'"},
          {"all([valid_tax_id(:tax_id)])",
           "all([\n        valid_tax_id(:tax_id),\n        valid_tax_id(:title)\n      ])",
           ":title", "invalid validation 'valid_tax_id'"}
        ] do
      source = String.replace(@source, from, to, global: false)

      assert [%{line: line, message: actual} = diagnostic] =
               Diagnostics.check([{"registered.spark", source}],
                 behaviors: @behaviors,
                 bindings: @bindings
               )

      assert highlighted_text(source, diagnostic) == target

      assert line_text(source, line) =~
               to |> String.split("\n") |> Enum.find(&String.contains?(&1, target))

      assert actual =~ message
    end
  end

  defp highlighted_text(source, %{line: line, column: column, end_column: end_column}) do
    utf16 = :unicode.characters_to_binary(line_text(source, line), :utf8, :utf16)

    utf16
    |> binary_part(column * 2, (end_column - column) * 2)
    |> :unicode.characters_to_binary(:utf16)
  end

  defp line_text(source, line), do: source |> String.split("\n") |> Enum.at(line - 1)

  test "one declaration reports independent errors in its arguments and nested conditions" do
    source =
      String.replace(
        @source,
        "change normalize_title(:title), where: [valid_tax_id(:tax_id)]",
        """
        change missing_change(:title), where: [
          all([missing_validation(:tax_id), valid_tax_id(:title)]),
          implementation(wrong_behavior)
        ]
        """
        |> String.trim_trailing(),
        global: false
      )

    options = [
      behaviors: @behaviors,
      bindings: Map.put(@bindings, "wrong_behavior", NormalizeTitle)
    ]

    sources = [{"independent_calls.spark", source}]

    assert_raise CompileError, ~r/unknown change 'missing_change'/, fn ->
      SparkFile.compile!(sources, options)
    end

    diagnostics = Diagnostics.check(sources, options)

    expected = [
      {"missing_change", "unknown change 'missing_change'"},
      {"missing_validation", "unknown validation 'missing_validation'"},
      {":title", "invalid validation 'valid_tax_id'"},
      {"wrong_behavior",
       "implementation 'wrong_behavior' does not match the expected validation type"}
    ]

    assert length(diagnostics) == length(expected)

    for {%{line: line, column: column, end_column: end_column, message: actual}, {name, message}} <-
          Enum.zip(diagnostics, expected) do
      text = source |> String.split("\n") |> Enum.at(line - 1)
      {expected_column, _} = :binary.match(text, name)
      assert column == expected_column
      assert end_column == column + byte_size(name)
      assert actual =~ message
    end
  end

  test "build resolves registered calculations with query options and explicit keyword lists" do
    source = """
    spark 1
    resource SparkExamples.QueryCalculation.Post do
      domain SparkExamples.QueryCalculation
      storage ets

      attributes do uuid_primary_key :id end

      actions do
        defaults [:read, create: []]

        read :labeled do
          prepare build(offset: nil, calculate: {:label, :string, display_label("Post")})
        end

        read :alternate_label do
          prepare build([calculate: {:label, :string, display_label(text: "Blog"), %{}}])
        end
      end
    end
    """

    resource = SparkExamples.QueryCalculation.Post

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      for module <- [resource, SparkExamples.QueryCalculation] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check([{"query_calculation.spark", source}], behaviors: @behaviors)

    Ash.create!(resource, %{})
    assert [%{calculations: %{label: "Post"}}] = Ash.read!(resource, action: :labeled)
    assert [%{calculations: %{label: "Blog"}}] = Ash.read!(resource, action: :alternate_label)

    [prefix, _] = String.split(source, ~s|display_label("Post")|, parts: 2)

    complete = fn suffix ->
      Completion.items(
        prefix <> suffix,
        [],
        %{},
        fn -> [source] end,
        source,
        fn -> %{} end,
        @behaviors
      )
      |> Enum.map(& &1.label)
    end

    assert "display_label" in complete.("")
    refute "normalize_title" in complete.("")
    assert ~s("Post") in complete.("display_label(")

    invalid = String.replace(source, ~s|display_label("Post")|, "display_label(:invalid)")

    assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
             Diagnostics.check([{"invalid_query_calculation.spark", invalid}],
               behaviors: @behaviors
             )

    assert message =~ "invalid calculation 'display_label'"
    text = Enum.at(String.split(invalid, "\n"), line - 1)
    assert binary_part(text, first, last - first) == ":invalid"
  end

  test "built-in calculations resolve inside preparations and interface query defaults" do
    source = """
    spark 1
    resource SparkExamples.NativeQueryCalculation.Post do
      domain SparkExamples.NativeQueryCalculation
      storage ets
      ets do private? true end
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :subtitle, :string
      end
      actions do
        defaults [:read, create: [:title, :subtitle]]
        read :labeled do
          prepare build(calculate: {:label, :string, concat([:title, :subtitle], " - ")})
        end
      end
      code_interface do
        define :with_label do
          action :read
          default_options [query: [calculate: {:label, :string, concat([:title, :subtitle], " / ")}]]
        end
      end
    end
    """

    assert [] = Diagnostics.check([{"native_query_calculation.spark", source}])

    resource = SparkExamples.NativeQueryCalculation.Post

    on_exit(fn ->
      for module <- [resource, SparkExamples.NativeQueryCalculation] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    Ash.create!(resource, %{title: "Spark", subtitle: "Ash"})
    assert [%{calculations: %{label: "Spark - Ash"}}] = Ash.read!(resource, action: :labeled)
    assert {:ok, [%{calculations: %{label: "Spark / Ash"}}]} = apply(resource, :with_label, [])

    for position <- ["prepare build", "default_options [query:"] do
      {start, _} = :binary.match(source, position)

      {offset, length} =
        :binary.match(binary_part(source, start, byte_size(source) - start), "concat([:title, ")

      prefix = binary_part(source, 0, start + offset + length) <> ":"

      items = Completion.items(prefix, [], %{}, fn -> [source] end, source)
      labels = Enum.map(items, & &1.label)

      assert ":subtitle" in labels, "missing :subtitle in #{position}: #{inspect(labels)}"
      refute ":title" in labels
    end

    malformed = String.replace(source, ~s|concat([:title, :subtitle], " - ")|, "concat()")

    assert [%{severity: :error, message: message, line: line, column: first, end_column: last}] =
             Diagnostics.check([{"malformed_builtin.spark", malformed}])

    assert message =~ "concat expected 1 or 2 arguments, got 0"

    assert malformed
           |> String.split("\n")
           |> Enum.at(line - 1)
           |> binary_part(first, last - first) ==
             "concat"
  end

  test "concat validates literal field arguments before Ash runs a query" do
    source = """
    spark 1
    resource SparkExamples.InvalidConcatArguments.Post do
      domain SparkExamples.InvalidConcatArguments
      storage ets
      @bad_fields ["title"]
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :heading, :string, concat([:title, "title", 42])
      end
      actions do
        defaults [:read]
        read :with_heading do
          prepare build(calculate: {:label, :string, concat(:title)})
        end
      end
      code_interface do
        define :with_label do
          action :read
          default_options [query: [calculate: {:label, :string, concat(@bad_fields)}]]
        end
      end
    end
    """

    expected = [
      {~s("title"), ~s(Expected a field name in concat, got: "title".)},
      {"42", "Expected a field name in concat, got: 42."},
      {":title", "Expected a list of field names in concat, got: :title."},
      {"@bad_fields", ~s(Expected a field name in concat, got: "title".)}
    ]

    actual =
      for diagnostic <- Diagnostics.check([{"invalid_concat.spark", source}]) do
        %{severity: :error, line: line, column: first, end_column: last} = diagnostic
        text = source |> String.split("\n") |> Enum.at(line - 1)
        {binary_part(text, first, last - first), diagnostic.message}
      end

    assert Enum.sort(actual) == Enum.sort(expected)

    assert_raise CompileError, ~r/Expected a field name in concat/, fn ->
      SparkFile.compile!([{"invalid_concat.spark", source}])
    end
  end

  test "concat diagnostics identify the field token in declarations, preparations, and interface queries" do
    resource = SparkExamples.ConcatFields.Post

    source = """
    spark 1
    resource SparkExamples.ConcatFields.Post do
      domain SparkExamples.ConcatFields
      storage ets
      use_options fragments: [SparkExamples.ConcatFields.Shared]
      @fallback [:title, :unknown_constant]
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :constant_heading, :string, concat(@fallback)
      end
      actions do
        defaults [:read]
        read :list do
          prepare build(calculate: {:mistyped, :string, concat([:title, :mistyped])})
        end
      end
      code_interface do
        define :with_heading do
          action :list
          default_options [query: [
            calculate: {:first, :string, concat([:title, :"missing field"])},
            calculate: {:second, :string, concat([:title, :unknown_default])},
            calculate: {:valid, :string, concat([:title, :id, :shared_label])}
          ]]
        end
      end
    end
    """

    fragment = """
    spark 1
    fragment SparkExamples.ConcatFields.Shared for resource do
      alias Ash.Resource.Calculation.Builtins, as: Calculations
      calculations do
        calculate :shared_label, :string, Calculations.concat([:title, :unknown_shared])
      end
    end
    """

    on_exit(fn ->
      for module <- [resource, SparkExamples.ConcatFields, SparkExamples.ConcatFields.Shared] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    sources = [{"concat_fields.spark", source}, {"concat_fragment.spark", fragment}]

    expected = [
      {"concat_fields.spark", "Unknown field :unknown_constant in concat.", "@fallback"},
      {"concat_fields.spark", "Unknown field :mistyped in concat.", ":mistyped"},
      {"concat_fields.spark", ~s(Unknown field :"missing field" in concat.),
       ~s(:"missing field")},
      {"concat_fields.spark", "Unknown field :unknown_default in concat.", ":unknown_default"},
      {"concat_fragment.spark", "Unknown field :unknown_shared in concat.", ":unknown_shared"}
    ]

    actual =
      Enum.map(Diagnostics.check(sources), fn diagnostic ->
        %{severity: :error, file: file, line: line, column: first, end_column: last} =
          diagnostic

        text = Enum.at(String.split(Map.fetch!(Map.new(sources), file), "\n"), line - 1)
        token = binary_part(text, first, last - first)
        assert first == elem(:binary.matches(text, token) |> List.last(), 0)
        {file, diagnostic.message, token}
      end)

    assert Enum.sort(actual) == Enum.sort(expected)
  end

  test "interface query defaults resolve and complete registered calculations and host bindings" do
    source = """
    spark 1
    resource SparkExamples.DefaultQueryCalculation.Post do
      domain SparkExamples.DefaultQueryCalculation
      storage ets
      ets do private? true end
      attributes do uuid_primary_key :id end
      actions do defaults [read, create: []] end
      code_interface do
        define :labeled do
          action :read
          default_options [query: [calculate: {:label, :string, display_label("Post")}]]
        end
      end
    end
    domain SparkExamples.DefaultQueryCalculation do
      resources do
        resource SparkExamples.DefaultQueryCalculation.Post do
          define :alternate, action: :read, default_options: [
            query: [calculate: {:label, :string, {implementation(label_module), [text: "Blog"]}}]
          ]
        end
      end
    end
    """

    resource = SparkExamples.DefaultQueryCalculation.Post
    domain = SparkExamples.DefaultQueryCalculation
    bindings = %{"label_module" => DisplayLabel, "wrong_kind" => NormalizeTitle}

    modules =
      [{"default_query_calculation.spark", source}]
      |> SparkFile.compile!(behaviors: @behaviors, bindings: bindings)
      |> Code.compile_string()

    on_exit(fn ->
      for {module, _} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    Ash.create!(resource, %{})
    assert {:ok, [%{calculations: %{label: "Post"}}]} = apply(resource, :labeled, [])
    assert {:ok, [%{calculations: %{label: "Blog"}}]} = apply(domain, :alternate, [])

    [prefix, _] = String.split(source, ~s|display_label("Post")|, parts: 2)

    complete = fn prefix ->
      Completion.items(
        prefix,
        [],
        bindings,
        fn -> [source] end,
        source,
        fn -> %{} end,
        @behaviors
      )
      |> Enum.map(& &1.label)
    end

    assert "display_label" in complete.(prefix)
    refute "normalize_title" in complete.(prefix)
    assert ~s("Post") in complete.(prefix <> "display_label(")
    assert ":string" in complete.(String.replace_suffix(prefix, ":string, ", ":"))

    [host_prefix, _] = String.split(source, "label_module)", parts: 2)
    assert complete.(host_prefix) == ["label_module"]

    extension = "  use_options extensions: [#{inspect(QueryLabelExtension)}]\n"
    extension_prefix = String.replace(prefix, "  storage ets\n", "  storage ets\n" <> extension)
    assert "extension_label" in complete.(extension_prefix)
    refute "extension_label" in complete.(prefix)

    extension_source =
      String.replace(source, prefix, extension_prefix)
      |> String.replace("display_label(", "extension_label(")

    assert SparkFile.compile!([{"extension_query_defaults.spark", extension_source}],
             behaviors: @behaviors,
             bindings: bindings
           ) =~ inspect(DisplayLabel)

    invalid = String.replace(source, ~s|display_label("Post")|, "display_label(:invalid)")

    assert [%{line: line, column: first, end_column: last, severity: :error, message: message}] =
             Diagnostics.check([{"invalid_default_query_calculation.spark", invalid}],
               behaviors: @behaviors,
               bindings: bindings
             )

    assert message =~ "invalid calculation 'display_label'"
    text = invalid |> String.split("\n") |> Enum.at(line - 1)
    assert binary_part(text, first, last - first) == ":invalid"
  end

  test "registered argument lists complete allowed literals and omit supplied values" do
    source = """
    spark 1
    resource SparkExamples.LabelList do
      calculations do
        calculate :label, :string, choose_label(labels: ["ready",
    """

    behaviors = [
      calculation: [
        choose_label: [
          implementation: DisplayLabel,
          arguments: [labels: [type: {:list, {:in, ["ready", "waiting"]}}, required: true]]
        ]
      ]
    ]

    assert [%{label: ~s("waiting")}] =
             Completion.items(source, [], %{}, fn -> [] end, nil, fn -> %{} end, behaviors)
  end

  test "each invalid custom aggregate reference inside an expression has its own diagnostic" do
    source = """
    spark 1
    resource SparkExamples.AggregateDiagnostics.Post do
      storage embedded

      calculations do
        calculate :labels, :term, expr({
          custom_aggregate(comments, type: :string, implementation: missing_first()),
          custom_aggregate(comments, type: :string, implementation: missing_second())
        })
      end
    end
    """

    diagnostics = Diagnostics.check([{"aggregate_calls.spark", source}])

    assert Enum.map(diagnostics, &{&1.line, &1.message}) == [
             {7, "unknown custom aggregate 'missing_first'"},
             {8, "unknown custom aggregate 'missing_second'"}
           ]
  end

  test "matches checks callback arity and completes only supported bindings" do
    [prefix, _rest] = String.split(@source, "implementation(actor_is_editor)", parts: 2)
    bindings = Map.put(@bindings, "one_argument", &String.trim/1)

    assert [%{label: "actor_is_editor"}] =
             Completion.items(prefix <> "implementation(", [], bindings)

    source =
      String.replace(@source, "implementation(actor_is_editor)", "implementation(one_argument)")

    {text, line} =
      source
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.find(fn {text, _} -> String.contains?(text, "matches(") end)

    {column, length} = :binary.match(text, "matches")

    assert [%{line: ^line, column: ^column, end_column: end_column, message: message}] =
             Diagnostics.check([{"registered.spark", source}],
               behaviors: @behaviors,
               bindings: bindings
             )

    assert end_column == column + length
    assert message =~ "matches expects a remote function of arity 2"
  end

  test "compare uses native field and argument operands with scoped authoring feedback" do
    source = """
    spark 1
    resource SparkExamples.ComparisonOperand do
      storage embedded
      attributes do
        attribute :amount, :integer, public?: true
        attribute :credit_limit, :integer, public?: true
      end
      actions do
        create :publish do
          accept [:amount, :credit_limit]
          argument :minimum, :integer
          validate compare(:amount, less_than_or_equal_to: {:ref, :credit_limit},
            greater_than_or_equal_to: :minimum)
        end
        action :check do
          argument :minimum, :integer
          argument :maximum, :integer
          validate numericality(:minimum, less_than: :maximum)
          run implementation(acknowledge)
        end
      end
    end
    """

    module = SparkExamples.ComparisonOperand
    bindings = %{"acknowledge" => &__MODULE__.acknowledge/2}
    sources = [{"compare.spark", source}]

    sources
    |> SparkFile.compile!(bindings: bindings)
    |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    assert {:ok, %{amount: 5}} =
             Ash.create(module, %{amount: 5, credit_limit: 10, minimum: 3}, action: :publish)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(module, %{amount: 11, credit_limit: 10, minimum: 3}, action: :publish)

    assert {:error, %Ash.Error.Invalid{}} =
             Ash.create(module, %{amount: 2, credit_limit: 10, minimum: 3}, action: :publish)

    for {marker, expected} <- [
          {"less_than_or_equal_to: {:ref, :", [":amount", ":credit_limit", ":minimum"]},
          {"greater_than_or_equal_to: :", [":amount", ":credit_limit", ":minimum"]},
          {"less_than: :", [":maximum", ":minimum"]}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      labels =
        Completion.items(prefix <> marker, [], bindings, fn -> [source] end)
        |> Enum.map(& &1.label)

      assert labels == expected
    end

    invalid = String.replace(source, "{:ref, :credit_limit}", "{:ref, :credit_limt}")

    assert [%{file: "compare.spark", line: 12, severity: :warning} = warning] =
             Diagnostics.check([{"compare.spark", invalid}], bindings: bindings)

    assert warning.message =~ "neither an attribute nor an argument"
    text = invalid |> String.split("\n") |> Enum.at(warning.line - 1)

    assert binary_part(text, warning.column, warning.end_column - warning.column) ==
             ":credit_limt"

    unavailable =
      String.replace(
        source,
        "numericality(:minimum, less_than: :maximum)",
        "numericality(:amount, less_than: {:ref, :credit_limit})"
      )

    lines = String.split(unavailable, "\n")

    diagnostics = Diagnostics.check([{"compare.spark", unavailable}], bindings: bindings)
    assert Enum.all?(diagnostics, &(&1.severity == :warning))

    warnings =
      for warning <- Enum.sort_by(diagnostics, &{&1.line, &1.column}) do
        token =
          lines
          |> Enum.at(warning.line - 1)
          |> binary_part(warning.column, warning.end_column - warning.column)

        {token, warning.message}
      end

    assert warnings == [
             {":amount", "Unknown argument :amount in action :check."},
             {":credit_limit", "Unknown argument :credit_limit in action :check."}
           ]
  end

  def acknowledge(_input, _context), do: :ok

  test "tuple and map slots resolve each helper against its nested behavior schema" do
    source = """
    spark 1
    resource SparkExamples.NestedExtensionHooks do
      storage embedded
      use_options do extensions [#{inspect(ReviewRules)}] end
      review_rules do
        hooks %{
          confirm: {valid_tax_id(:tax_id), normalize_title(:title)},
          standalone: normalize_title(:title),
          :preview => {valid_tax_id(:tax_id), normalize_title(:title)}
        }
      end
    end
    """

    module = SparkExamples.NestedExtensionHooks
    sources = [{"nested_hooks.spark", source}]

    sources
    |> SparkFile.compile!(behaviors: @behaviors)
    |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    expected = {{ValidTaxId, [field: :tax_id]}, {NormalizeTitle, [field: :title]}}

    assert %{
             confirm: ^expected,
             preview: ^expected,
             standalone: {NormalizeTitle, [field: :title]}
           } =
             Spark.Dsl.Extension.get_opt(module, [:review_rules], :hooks)

    for {marker, visible, hidden} <- [
          {"confirm: {", "valid_tax_id", "normalize_title"},
          {"confirm: {valid_tax_id(:tax_id), ", "normalize_title", "valid_tax_id"},
          {":preview => {", "valid_tax_id", "normalize_title"},
          {"standalone: ", "normalize_title", "valid_tax_id"}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      labels =
        Completion.items(
          prefix <> marker,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          @behaviors
        )
        |> Enum.map(& &1.label)

      assert visible in labels
      refute hidden in labels
    end

    invalid =
      String.replace(source, ":preview => {valid_tax_id", ":preview => {normalize_title")

    assert [%{file: "nested_hooks.spark", line: 9, severity: :error, message: message} = error] =
             Diagnostics.check([{"nested_hooks.spark", invalid}], behaviors: @behaviors)

    assert message == "unknown validation 'normalize_title'"
    line = invalid |> String.split("\n") |> Enum.at(error.line - 1)
    assert binary_part(line, error.column, error.end_column - error.column) == "normalize_title"
  end

  defmodule RunTaggedHook do
    use Ash.Resource.Change

    @impl true
    def change(changeset, options, context) do
      {change, change_options} =
        case Keyword.fetch!(options, :hook) do
          {:then, hook} -> hook
          hook -> hook
        end

      Ash.Resource.Change.change(change, changeset, change_options, context)
    end
  end

  defmodule NativeTaggedHook do
    use Ash.Resource, data_layer: :embedded

    attributes do
      attribute :title, :string
    end

    actions do
      create :publish do
        accept [:title]
        change {RunTaggedHook, hook: {:then, {NormalizeTitle, [field: :title]}}}
      end
    end
  end

  test "tagged tuple schemas resolve extension helpers and completion by the selected tag" do
    source = """
    spark 1
    resource SparkExamples.TaggedExtensionHooks do
      storage embedded
      use_options extensions: [#{inspect(ReviewRules)}]
      attributes do
        attribute :title, :string
      end
      actions do
        create :publish do
          accept [:title]
          change run_hook({:then, normalize_title(:title)})
        end
        create :publish_direct do
          accept [:title]
          change run_hook(normalize_title(:title))
        end
      end
      review_rules do
        tagged_hooks [valid_tax_id(:tax_id), {:check, valid_tax_id(:tax_id)}, {:then, normalize_title(:title)}]
        wrapped_hooks {:then, normalize_title(:title)}
        strict_hook {:then, normalize_title(:title)}
      end
    end
    """

    run_hook = [
      implementation: RunTaggedHook,
      arguments: [
        hook: [
          type:
            {:or,
             [
               {:spark_behaviour, Ash.Resource.Change},
               {:tagged_tuple, :then, {:spark_behaviour, Ash.Resource.Change}}
             ]},
          required: true
        ]
      ]
    ]

    behaviors = Keyword.update!(@behaviors, :change, &Keyword.put(&1, :run_hook, run_hook))
    module = SparkExamples.TaggedExtensionHooks
    file = "tagged_hooks.spark"
    SparkFile.compile!([{file, source}], behaviors: behaviors) |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    assert [
             {ValidTaxId, [field: :tax_id]},
             {:check, {ValidTaxId, [field: :tax_id]}},
             {:then, {NormalizeTitle, [field: :title]}}
           ] = Spark.Dsl.Extension.get_opt(module, [:review_rules], :tagged_hooks)

    assert [{:then, {NormalizeTitle, [field: :title]}}] =
             Spark.Dsl.Extension.get_opt(module, [:review_rules], :wrapped_hooks)

    for resource <- [NativeTaggedHook, module] do
      assert %{title: "Spark"} = Ash.create!(resource, %{title: " Spark "}, action: :publish)
    end

    assert %{title: "Spark"} = Ash.create!(module, %{title: " Spark "}, action: :publish_direct)

    for {marker, visible, hidden, argument} <- [
          {"tagged_hooks [", "valid_tax_id", "normalize_title", ":tax_id"},
          {"{:check, ", "valid_tax_id", "normalize_title", ":tax_id"},
          {"}, {:then, ", "normalize_title", "valid_tax_id", "field"},
          {"wrapped_hooks {:then, ", "normalize_title", "valid_tax_id", "field"},
          {"run_hook({:then, ", "normalize_title", "valid_tax_id", "field"}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      labels = fn suffix ->
        Completion.items(
          prefix <> marker <> suffix,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          behaviors
        )
        |> Enum.map(& &1.label)
      end

      assert visible in labels.("")
      refute hidden in labels.("")
      assert argument in labels.(visible <> "(")
    end

    for {marker, expected} <- [
          {"tagged_hooks [valid_tax_id(:tax_id), {", [":check", ":then"]},
          {"strict_hook {:", [":check", ":then"]},
          {"run_hook({", [":then"]}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      labels =
        Completion.items(
          prefix <> marker,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          behaviors
        )
        |> Enum.map(& &1.label)

      assert Enum.sort(labels) == expected
    end

    bad_tag = String.replace(source, "strict_hook {:then", "strict_hook {:thne")

    assert [%{file: ^file, severity: :error} = tag_error] =
             Diagnostics.check([{file, bad_tag}], behaviors: behaviors)

    assert tag_error.message == "unknown tuple tag :thne, expected :check or :then"
    tag_line = bad_tag |> String.split("\n") |> Enum.at(tag_error.line - 1)

    assert binary_part(tag_line, tag_error.column, tag_error.end_column - tag_error.column) ==
             ":thne"

    invalid = String.replace(source, "}, {:then, normalize_title", "}, {:then, valid_tax_id")

    assert [%{file: ^file, severity: :error, message: "unknown change 'valid_tax_id'"} = error] =
             Diagnostics.check([{file, invalid}], behaviors: behaviors)

    line = invalid |> String.split("\n") |> Enum.at(error.line - 1)
    assert binary_part(line, error.column, error.end_column - error.column) == "valid_tax_id"
  end

  test "keyed extension schemas resolve helpers by name in nested maps and keyword lists" do
    source = """
    spark 1
    resource SparkExamples.KeyedExtensionHooks do
      storage embedded
      use_options extensions: [#{inspect(ReviewRules)}]
      review_rules do
        review_options [
          check: valid_tax_id(:tax_id),
          handlers: %{
            on_pass: normalize_title(:title),
            :on_retry => [[check: valid_tax_id(:tax_id)]]
          }
        ]
      end
    end
    """

    resource = SparkExamples.KeyedExtensionHooks
    file = "keyed_hooks.spark"

    SparkFile.compile!([{file, source}], behaviors: @behaviors) |> Code.compile_string()

    on_exit(fn ->
      :code.purge(resource)
      :code.delete(resource)
    end)

    check = {ValidTaxId, [field: :tax_id]}
    change = {NormalizeTitle, [field: :title]}

    assert [
             check: ^check,
             handlers: %{on_pass: ^change, on_retry: [[check: ^check]]}
           ] = Spark.Dsl.Extension.get_opt(resource, [:review_rules], :review_options)

    for {marker, visible, hidden, argument} <- [
          {"  check: ", "valid_tax_id", "normalize_title", ":tax_id"},
          {"on_pass: ", "normalize_title", "valid_tax_id", "field"},
          {"[[check: ", "valid_tax_id", "normalize_title", ":tax_id"}
        ] do
      [prefix, _] = String.split(source, marker, parts: 2)

      items = fn suffix ->
        Completion.items(
          prefix <> marker <> suffix,
          [],
          %{},
          fn -> [source] end,
          source,
          fn -> %{} end,
          @behaviors
        )
        |> Enum.map(& &1.label)
      end

      assert visible in items.("")
      refute hidden in items.("")
      assert argument in items.(visible <> "(")
    end

    invalid = String.replace(source, "on_pass: normalize_title", "on_pass: valid_tax_id")

    assert [%{file: ^file, severity: :error, message: "unknown change 'valid_tax_id'"} = error] =
             Diagnostics.check([{file, invalid}], behaviors: @behaviors)

    line = invalid |> String.split("\n") |> Enum.at(error.line - 1)
    assert binary_part(line, error.column, error.end_column - error.column) == "valid_tax_id"
  end

  test "extension schemas select registered behavior kinds for options and entity arguments" do
    source = """
    spark 1
    resource SparkExamples.ExtensionBehavior.Post do
      storage embedded
      use_options do extensions [#{inspect(ReviewRules)}] end

      review_rules do
        gate [all([valid_tax_id(:tax_id)])]

        rule valid_tax_id(:tax_id), on_pass: normalize_title(:title)

        rule valid_tax_id(:tax_id) do
          on_pass normalize_title(:title)
        end
      end
    end
    """

    resource = SparkExamples.ExtensionBehavior.Post

    modules =
      [{"extension_behaviors.spark", source}]
      |> SparkFile.compile!(behaviors: @behaviors)
      |> Code.compile_string("generated_extension_behaviors.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    check = {ValidTaxId, [field: :tax_id]}
    change = {NormalizeTitle, [field: :title]}

    assert [{Ash.Resource.Validation.All, [validations: [^check]]}] =
             Spark.Dsl.Extension.get_opt(resource, [:review_rules], :gate)

    assert [%{check: ^check, on_pass: ^change}, %{check: ^check, on_pass: ^change}] =
             Spark.Dsl.Extension.get_entities(resource, [:review_rules])

    invalid =
      String.replace(
        source,
        "gate [all([valid_tax_id(:tax_id)])]",
        "gate [normalize_title(:title)]"
      )

    assert [%{line: 7, column: 10, message: "unknown validation 'normalize_title'"}] =
             Diagnostics.check([{"extension_behaviors.spark", invalid}], behaviors: @behaviors)

    for {marker, name, argument} <- [
          {"gate [all([", "valid_tax_id", ":tax_id"},
          {"rule ", "valid_tax_id", ":tax_id"},
          {"on_pass: ", "normalize_title", "field"},
          {"on_pass ", "normalize_title", "field"}
        ] do
      [before, _rest] = String.split(source, marker, parts: 2)

      items = fn suffix ->
        Completion.items(
          before <> marker <> suffix,
          [],
          %{},
          fn -> [] end,
          nil,
          fn -> %{} end,
          @behaviors
        )
      end

      assert name in Enum.map(items.(""), & &1.label)
      assert argument in Enum.map(items.(name <> "("), & &1.label)
      refute "actor_is_admin" in Enum.map(items.(""), & &1.label)
    end
  end

  test "extension slots with alternative behaviors resolve the helper and reject ambiguous names" do
    registrations =
      @behaviors
      |> Keyword.update!(:validation, fn entries ->
        Keyword.put(
          entries,
          :apply_rule,
          Keyword.put(entries[:valid_tax_id], :qualifier, ValidTaxId)
        )
      end)
      |> Keyword.update!(:change, fn entries ->
        Keyword.put(
          entries,
          :apply_rule,
          implementation: NormalizeTitle,
          qualifier: NormalizeTitle,
          arguments: [field: [type: {:in, [:title]}, required: true]]
        )
      end)

    source = """
    spark 1
    resource SparkExamples.AlternativeExtensionHooks do
      storage embedded
      use_options extensions: [#{inspect(ReviewRules)}]
      review_rules do
        handler valid_tax_id(:tax_id)
        handlers [
          normalize_title(:title),
          #{inspect(ValidTaxId)}.apply_rule(:tax_id),
          #{inspect(NormalizeTitle)}.apply_rule(:title)
        ]
      end
    end
    """

    module = SparkExamples.AlternativeExtensionHooks
    file = "alternative_hooks.spark"

    SparkFile.compile!([{file, source}], behaviors: registrations) |> Code.compile_string()

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    check = {ValidTaxId, [field: :tax_id]}
    change = {NormalizeTitle, [field: :title]}
    assert ^check = Spark.Dsl.Extension.get_opt(module, [:review_rules], :handler)

    assert [^change, ^check, ^change] =
             Spark.Dsl.Extension.get_opt(module, [:review_rules], :handlers)

    for marker <- ["handler ", "normalize_title(:title),\n      "] do
      [prefix, _rest] = String.split(source, marker, parts: 2)

      labels = fn suffix ->
        Completion.items(
          prefix <> marker <> suffix,
          [],
          %{},
          fn -> [] end,
          nil,
          fn -> %{} end,
          registrations
        )
        |> Enum.map(& &1.label)
      end

      names = labels.("")
      assert "valid_tax_id" in names
      assert "normalize_title" in names
      assert "#{inspect(ValidTaxId)}.apply_rule" in names
      refute "apply_rule" in names
      refute "actor_is_admin" in names
      assert ":tax_id" in labels.("valid_tax_id(")
      refute ":tax_id" in labels.("normalize_title(")
      assert ":title" in labels.("#{inspect(NormalizeTitle)}.apply_rule(")
      assert labels.("apply_rule(") == []
    end

    for {helper, expected} <- [
          {"apply_rule", "ambiguous helper 'apply_rule' for validation and change"},
          {"actor_is_admin", "unknown validation or change helper 'actor_is_admin'"}
        ] do
      invalid = String.replace(source, "handler valid_tax_id", "handler " <> helper)

      assert [%{file: ^file, severity: :error, message: message} = error] =
               Diagnostics.check([{file, invalid}], behaviors: registrations)

      assert message =~ expected
      line = invalid |> String.split("\n") |> Enum.at(error.line - 1)
      assert binary_part(line, error.column, error.end_column - error.column) == helper
    end
  end

  test "an extension can register implementations of its own behavior" do
    resource = SparkExamples.CustomBehavior.Post

    source = """
    spark 1
    resource SparkExamples.CustomBehavior.Post do
      storage embedded
      use_options do extensions [#{inspect(TextExtensions)}] end

      text_formats do
        title with_prefix("Draft: ")
        subtitle plain()
      end
    end
    """

    entry = [
      implementation: PrefixFormatter,
      arguments: [prefix: [type: {:in, ["Draft: "]}, required: true]]
    ]

    registrations = [{TextFormatter, [with_prefix: entry]}]

    modules =
      [{"custom_behavior.spark", source}]
      |> SparkFile.compile!(behaviors: registrations)
      |> Code.compile_string("generated_custom_behavior.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert {formatter, opts} = Spark.Dsl.Extension.get_opt(resource, [:text_formats], :title)
    assert formatter.format("Story", opts) == "Draft: Story"

    assert {PrefixFormatter, [prefix: ""]} =
             Spark.Dsl.Extension.get_opt(resource, [:text_formats], :subtitle)

    invalid = String.replace(source, ~s|with_prefix("Draft: ")|, "with_prefix(:invalid)")

    assert [%{line: 7, column: 22, message: message}] =
             Diagnostics.check([{"custom_behavior.spark", invalid}], behaviors: registrations)

    assert message =~ "invalid #{inspect(TextFormatter)} behavior 'with_prefix'"

    assert [%{message: collision}] =
             Diagnostics.check([{"custom_behavior.spark", source}],
               behaviors: [{TextFormatter, [with_prefix: entry, plain: entry]}]
             )

    assert collision =~ "'plain' conflicts with a built-in"

    assert_raise CompileError, ~r/requires a module implementing/, fn ->
      SparkFile.compile!([{"custom_behavior.spark", source}],
        behaviors: [{TextFormatter, [with_prefix: [implementation: ActorIsAdmin]]}]
      )
    end

    for {marker, expected} <- [
          {"title ", ["with_prefix"]},
          {"subtitle ", ["plain", "with_prefix"]}
        ] do
      [before, _rest] = String.split(source, marker, parts: 2)

      items = fn suffix ->
        Completion.items(
          before <> marker <> suffix,
          [],
          %{},
          fn -> [] end,
          nil,
          fn -> %{} end,
          registrations
        )
      end

      assert Enum.map(items.(""), & &1.label) == expected
      assert ~s|"Draft: "| in Enum.map(items.("with_prefix("), & &1.label)
    end
  end

  test "extension activation reports a built-in name collision before any helper is used" do
    active_source = """
    spark 1
    resource SparkExamples.CustomBehavior.Collision do
      storage embedded
      use_options extensions: [#{inspect(TextExtensions)}]
    end
    """

    inactive_source = """
    spark 1
    resource SparkExamples.CustomBehavior.Inactive do
      storage embedded
    end
    """

    entry = [
      implementation: PrefixFormatter,
      arguments: [prefix: [type: {:in, ["Draft: "]}, required: true]]
    ]

    registrations = [{TextFormatter, [with_prefix: entry, plain: entry]}]
    sources = [{"active.spark", active_source}, {"inactive.spark", inactive_source}]

    on_exit(fn ->
      :code.purge(SparkExamples.CustomBehavior.Inactive)
      :code.delete(SparkExamples.CustomBehavior.Inactive)
    end)

    assert [%{file: "active.spark", line: 2, column: 0, end_column: 8, message: message}] =
             Diagnostics.check(sources, behaviors: registrations)

    assert message =~ "'plain' conflicts with a built-in from #{inspect(TextBuiltins)}"

    assert_raise CompileError, ~r/active.spark:2: .*'plain' conflicts with a built-in/, fn ->
      SparkFile.compile!(sources, behaviors: registrations)
    end

    [active_prefix, _end] = String.split(active_source, "\nend", parts: 2)

    items = fn slot ->
      Completion.items(
        active_prefix <> "\n  text_formats do\n    " <> slot,
        [],
        %{},
        fn -> [] end,
        nil,
        fn -> %{} end,
        registrations
      )
    end

    assert %{insertText: "plain()"} = Enum.find(items.("subtitle "), &(&1.label == "plain"))
    assert items.("subtitle plain(") == []
    assert Enum.map(items.("title "), & &1.label) == ["with_prefix"]
  end

  test "a shadowing extension declaration uses only the completions from its own schema" do
    prefix = """
    spark 1
    resource SparkExamples.ExtensionScopes.Post do
      storage embedded
      use_options do extensions [#{inspect(TextExtensions)}] end

      text_formats do
        validate
    """

    prefix = String.trim_trailing(prefix) <> " "
    registrations = [{TextFormatter, [with_prefix: [implementation: PrefixFormatter]]}]

    options = fn registrations ->
      Completion.items(prefix, [], %{}, fn -> [] end, nil, fn -> %{} end, registrations)
      |> Enum.map(& &1.label)
    end

    assert options.(registrations) == ["plain", "with_prefix"]
    assert options.([]) == ["plain"]
  end

  def action_title, do: "Published"

  def write_context(%Ash.Changeset{}, origin), do: {:ok, %{origin: origin}}
  def read_context(%Ash.Query{}, title), do: {:ok, %{title: title}}

  test "built-in context helpers and lazy values validate their host bindings" do
    source = """
    spark 1
    resource SparkExamples.ActionBindings.Post do
      domain SparkExamples.ActionBindings
      storage ets
      ets do private? true end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end

      actions do
        defaults [:read, create: []]

        create :publish do
          change set_context(implementation(write_context))
          change set_attribute(:title, implementation(action_title))
        end

        read :published do
          prepare Ash.Resource.Preparation.Builtins.set_context(implementation(read_context))
          filter expr(title == ^context(:title))
        end
      end
    end
    """

    bindings = %{
      "write_context" => {__MODULE__, :write_context, [:publish]},
      "read_context" => {__MODULE__, :read_context, ["Published"]},
      "static_context" => %{title: "Other"},
      "wrong_mfa" => {__MODULE__, :write_context, []},
      "action_title" => &__MODULE__.action_title/0,
      "wrong_arity" => &String.trim/1
    }

    resource = SparkExamples.ActionBindings.Post
    sources = [{"action_bindings.spark", source}]

    on_exit(fn ->
      for module <- [resource, SparkExamples.ActionBindings] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    assert [] = Diagnostics.check(sources, bindings: bindings)

    assert %{context: %{origin: :publish}} =
             changeset = Ash.Changeset.for_create(resource, :publish)

    assert %{title: "Published", id: id} = Ash.create!(changeset)
    assert [%{id: ^id}] = Ash.read!(resource, action: :published)

    for {valid, invalid, expected} <- [
          {"write_context", "wrong_arity", "expected a context map"},
          {"read_context", "wrong_mfa", "write_context/1 to accept the subject"},
          {"action_title", "wrong_arity", "only 0 argument functions are supported"}
        ] do
      replacement = "implementation(#{invalid})"
      bad_source = String.replace(source, "implementation(#{valid})", replacement)

      assert [%{message: message} = diagnostic] =
               Diagnostics.check([{"action_bindings.spark", bad_source}], bindings: bindings)

      assert highlighted_text(bad_source, diagnostic) == replacement
      assert message =~ expected
    end

    binding_labels = fn name ->
      [prefix, _rest] = String.split(source, "implementation(#{name})", parts: 2)
      items = Completion.items(prefix <> "implementation(", [], bindings)
      Enum.map(items, & &1.label)
    end

    assert binding_labels.("write_context") == ["read_context", "static_context", "write_context"]
    assert binding_labels.("read_context") == ["read_context", "static_context", "write_context"]
    assert "action_title" in binding_labels.("action_title")
    refute "wrong_arity" in binding_labels.("action_title")
  end

  test "built-in callback completions follow extension change slots without a registry" do
    source = """
    spark 1
    resource SparkExamples.ExtensionCallbacks.Post do
      storage embedded
      use_options do extensions [#{inspect(ReviewRules)}] end

      review_rules do
        rule present(:title) do
          on_pass update_change(:title, implementation(wrong))
        end
      end
    end
    """

    [prefix, _] = String.split(source, "wrong", parts: 2)
    bindings = %{"normalize" => &String.trim/1, "wrong" => &String.trim/2}

    assert [%{label: "normalize"}] = Completion.items(prefix, [], bindings)

    assert [%{line: 8, column: 14, message: message}] =
             Diagnostics.check([{"extension_callbacks.spark", source}], bindings: bindings)

    assert message =~ "update_change expects a remote function of arity 1"
  end

  test "explicit implementation references must match the selected behavior slot" do
    prefix = """
    spark 1
    resource SparkExamples.ExplicitBindings.Post do
      storage embedded

      attributes do
        attribute :tax_id, :string
      end

      actions do
        create :publish do
    """

    suffix = "\n    end\n  end\nend\n"

    bindings = %{
      "tax_check" => ValidTaxId,
      "configured_tax_check" => {ValidTaxId, field: :tax_id},
      "title_change" => NormalizeTitle,
      "actor_check" => ActorIsAdmin,
      "wrong_arity" => &String.trim/1
    }

    for {declaration, labels} <- [
          {"      validate implementation(", ["configured_tax_check", "tax_check"]},
          {"      validate {implementation(", ["tax_check"]},
          {"      change normalize_title(:title), where: [implementation(",
           ["configured_tax_check", "tax_check"]}
        ] do
      assert Completion.items(prefix <> declaration, [], bindings) |> Enum.map(& &1.label) ==
               labels
    end

    for {declaration, binding} <- [
          {"      validate implementation(title_change)", "title_change"},
          {"      validate {implementation(title_change), field: :tax_id}", "title_change"},
          {"      validate implementation(wrong_arity)", "wrong_arity"}
        ] do
      source = prefix <> declaration <> suffix
      {column, length} = :binary.match(declaration, binding)

      assert [%{line: 11, column: ^column, end_column: end_column, message: message}] =
               Diagnostics.check([{"explicit_bindings.spark", source}], bindings: bindings)

      assert end_column == column + length
      assert message =~ "does not match the expected validation type"
    end
  end

  test "registrations reject names already used by Ash built-ins" do
    for {registrations, message} <- [
          {[policy_check: [always: [implementation: ActorIsAdmin]]],
           ~r/Spark policy check 'always' conflicts with an Ash built-in/},
          {[preparation: [build: [implementation: WithTitle]]],
           ~r/Spark preparation 'build' conflicts with an Ash built-in/},
          {[calculation: [expr: [implementation: DisplayLabel]]],
           ~r/Spark calculation 'expr' conflicts with an Ash built-in/},
          {[action_implementation: [reactor: [implementation: Greeting]]],
           ~r/Spark generic action implementation 'reactor' conflicts with an Ash built-in/}
        ] do
      assert_raise CompileError, message, fn ->
        SparkFile.compile!([{"registered.spark", @source}], behaviors: registrations)
      end
    end
  end

  test "completion preserves defaulted arguments before required arguments" do
    prefix =
      """
      spark 1
      resource SparkExamples.SparseBehavior.Post do
        storage embedded
        attributes do
          attribute :title, :string, public?: true
        end
        actions do
          create :publish do
            accept [:title]
      """ <> "      change "

    behaviors = [
      change: [
        tidy: [
          implementation: NormalizeTitle,
          arguments: [
            mode: [type: {:in, [:quiet, :loud]}, default: :quiet],
            field: [type: {:in, [:title]}, required: true],
            label: [type: :string, required: true]
          ]
        ]
      ]
    ]

    items = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, fn -> [] end, nil, fn -> %{} end, behaviors)
    end

    assert %{insertTextFormat: 2, insertText: snippet} =
             Enum.find(items.(""), &(&1.label == "tidy"))

    assert snippet == "tidy(field: ${1:field}, label: ${2:label})"

    assert [":loud", ":quiet", "field", "label", "mode"] ==
             items.("tidy(") |> Enum.map(& &1.label) |> Enum.sort()

    assert ["label", "mode"] ==
             items.("tidy(field: :title, ") |> Enum.map(& &1.label) |> Enum.sort()

    assert [":title", "field", "label"] ==
             items.("tidy(:quiet, ") |> Enum.map(& &1.label) |> Enum.sort()

    source =
      prefix <>
        String.replace(snippet, ["${1:field}", "${2:label}"], fn
          "${1:field}" -> ":title"
          "${2:label}" -> ~s("Display")
        end) <> "\n    end\n  end\nend\n"

    module = SparkExamples.SparseBehavior.Post

    Code.compile_string(
      SparkFile.compile!([{"sparse_behavior.spark", source}], behaviors: behaviors)
    )

    on_exit(fn ->
      :code.purge(module)
      :code.delete(module)
    end)

    assert [%{change: {NormalizeTitle, options}}] =
             Ash.Resource.Info.action(module, :publish).changes

    assert options[:mode] == :quiet
    assert options[:field] == :title
    assert options[:label] == "Display"
    assert %{title: "Trimmed"} = Ash.create!(module, %{title: " Trimmed "}, action: :publish)
  end

  test "completion provides behavior names and arguments for the current kind" do
    options = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [] end, nil, fn -> %{} end, @behaviors)
    end

    [policy, _rest] = String.split(@source, "actor_is_admin()", parts: 2)
    policy_items = options.(policy)

    assert %{insertText: "actor_is_admin()"} =
             Enum.find(policy_items, &(&1.label == "actor_is_admin"))

    refute Enum.any?(policy_items, &(&1.label == "valid_tax_id"))

    [validation, _rest] = String.split(@source, "valid_tax_id(:tax_id)", parts: 2)
    assert "valid_tax_id" in Enum.map(options.(validation), & &1.label)
    assert ":tax_id" in Enum.map(options.(validation <> "valid_tax_id("), & &1.label)
    refute "actor_is_admin" in Enum.map(options.(validation), & &1.label)

    for {marker, nested} <- [{"where: [", ""}, {"where [", "all(["}] do
      [condition, _rest] = String.split(@source, marker, parts: 2)
      prefix = condition <> marker <> nested
      labels = Enum.map(options.(prefix), & &1.label)

      assert "valid_tax_id" in labels
      assert "present" in labels
      refute "actor_is_admin" in labels
      refute "normalize_title" in labels
      assert ":tax_id" in Enum.map(options.(prefix <> "valid_tax_id("), & &1.label)
    end

    [preparation, _rest] = String.split(@source, ~s|with_title("Example")|, parts: 2)
    preparation_labels = Enum.map(options.(preparation), & &1.label)
    assert "with_title" in preparation_labels
    assert "build" in preparation_labels
    refute "actor_is_admin" in preparation_labels
    refute "valid_tax_id" in preparation_labels
    refute "normalize_title" in preparation_labels
    assert ~s|"Example"| in Enum.map(options.(preparation <> "with_title("), & &1.label)

    for start <- [
          "pipe_through :normalize, where: [",
          "emit SparkExamples.RegisteredBehavior.Signals, :published do\n        where ["
        ] do
      [left, _right] = String.split(@source, start, parts: 2)
      prefix = left <> start

      assert "valid_tax_id" in Enum.map(options.(prefix), & &1.label)
      assert ":tax_id" in Enum.map(options.(prefix <> "valid_tax_id("), & &1.label)
      refute "normalize_title" in Enum.map(options.(prefix), & &1.label)
    end

    for {call, registered, builtin, value} <- [
          {~s|display_label("Post")|, "display_label", "expr", ~s|"Post"|},
          {~s|greeting("Hi ")|, "greeting", "reactor", ~s|"Hi "|}
        ] do
      [prefix, _rest] = String.split(@source, call, parts: 2)
      labels = Enum.map(options.(prefix), & &1.label)
      assert registered in labels
      assert builtin in labels
      refute "valid_tax_id" in labels
      assert value in Enum.map(options.(prefix <> registered <> "("), & &1.label)
    end

    [change, _rest] = String.split(@source, "normalize_title(field: :title)", parts: 2)
    assert [%{label: "field", insertText: "field: "}] = options.(change <> "normalize_title(")
  end
end
