# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.FragmentTest do
  use ExUnit.Case, async: false

  test "generated fragments merge through Spark before resources and domain interfaces compile" do
    consumers = """
    spark 1
    resource SparkExamples.Fragment.Post do
        domain SparkExamples.Fragment
        storage ets
        use_options fragments: [SparkExamples.Fragment.State]
        dsl do
            use_options do fragments [SparkExamples.Fragment.Fields, SparkExamples.Fragment.Fields] end
            actions do
                create :publish do accept [:title] end
            end
        end
    end
    domain SparkExamples.Fragment do
        dsl do
            use_options do fragments [SparkExamples.Fragment.Interface] end
            resources do
                resource SparkExamples.Fragment.Post do
                    define :publish
                end
            end
        end
    end
    """

    fragments = """
    spark 1
    fragment SparkExamples.Fragment.Interface for domain do
        resources do
            resource SparkExamples.Fragment.Post do
                define :read_posts, action: read
            end
        end
    end

    fragment SparkExamples.Fragment.Fields for resource do
        attributes do
            uuid_primary_key :id
            attribute :title, :string, allow_nil?: false
        end
        actions do defaults [read] end
    end

    fragment SparkExamples.Fragment.State for resource do
        attributes do attribute :status, :atom, default: draft end
    end
    """

    modules =
      [{"consumers.spark", consumers}, {"fragments.spark", fragments}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_fragments.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Fragment
    assert Ash.Domain.Info.resources(domain) == [SparkExamples.Fragment.Post]
    assert {:ok, %{status: :draft}} = apply(domain, :publish, [%{title: "Shared"}])
    assert {:ok, [%{title: "Shared"}]} = apply(domain, :read_posts, [])
  end

  test "nested resource fragments generate equivalent code interfaces on each consumer" do
    path = Path.join([__DIR__, "fixtures", "shared_interfaces.spark"])
    resources = [SparkExamples.SharedInterface.Article, SparkExamples.SharedInterface.Note]

    modules =
      [{path, File.read!(path)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_shared_interfaces.ex")

    on_exit(fn ->
      Enum.each(resources, &Ash.DataLayer.Ets.stop/1)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for resource <- resources do
      assert {:ok, %{title: "visible"}} = apply(resource, :publish, ["visible"])
      assert {:ok, %{title: "hidden"}} = apply(resource, :publish, ["hidden"])
      assert {:ok, [%{title: "visible"}]} = apply(resource, :browse, [])
      assert {:ok, "visible!"} = apply(resource, :render, ["visible"])
    end
  end

  test "nested resource policy fragments authorize writes and filter reads on each consumer" do
    path = Path.join([__DIR__, "fixtures", "shared_policies.spark"])
    resources = [SparkExamples.SharedPolicy.Article, SparkExamples.SharedPolicy.Note]

    modules =
      [{path, File.read!(path)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_shared_policies.ex")

    on_exit(fn ->
      Enum.each(resources, &Ash.DataLayer.Ets.stop/1)

      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for resource <- resources do
      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.create(resource, %{title: "denied"}, actor: %{role: :member})

      for title <- ["visible", "hidden"] do
        assert %{title: ^title} = Ash.create!(resource, %{title: title}, actor: %{role: :admin})
      end

      assert [%{title: "visible", secret: %Ash.ForbiddenField{field: :secret}}] =
               Ash.read!(resource, actor: %{role: :member})

      for role <- [:moderator, :admin] do
        assert [%{title: "visible", secret: "internal"}] =
                 Ash.read!(resource, actor: %{role: role})
      end
    end
  end

  test "nested domain fragments can namespace interfaces for implicitly registered resources" do
    fixture = Path.join([__DIR__, "fixtures", "domain_interfaces.spark"])

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_domain_interfaces.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    domain = SparkExamples.Interface
    resource = SparkExamples.Interface.Post

    assert Enum.sort(Ash.Domain.Info.resources(domain)) ==
             [SparkExamples.Interface.Draft, resource]

    post = Enum.find(Ash.Domain.Info.resource_references(domain), &(&1.resource == resource))
    assert Enum.map(post.definitions, & &1.name) == [:publish, :render]

    assert {:ok, %{title: "Spark"}} = apply(Module.concat(domain, Posts), :publish, ["Spark"])
    assert {:ok, "Spark!"} = apply(Module.concat(domain, Formatting), :render, ["Spark", "!"])
    assert {:ok, "Spark!"} = apply(Module.concat(domain, Formatting), :render, ["Spark"])
    assert {:ok, "Spark?"} = apply(Module.concat(resource, Local), :render, ["Spark", "?"])
  end

  def input_title(input), do: Map.fetch!(input, :title)

  test "a domain interface transforms a host input and rejects explicitly excluded inputs" do
    source = """
    spark 1
    domain SparkExamples.InterfaceInput do
      resources do
        resource SparkExamples.InterfaceInput.Post do
          define :publish do
            action :create
            args [:input]
            exclude_inputs [:internal]
            custom_input :input, :map do
              transform to: :title, using: implementation("input_title")
            end
          end
        end
      end
    end

    resource SparkExamples.InterfaceInput.Post do
      domain SparkExamples.InterfaceInput
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true, allow_nil?: false
        attribute :internal, :string
      end
      actions do
        defaults [create: [:title, :internal]]
      end
    end
    """

    modules =
      [{"interface_input.spark", source}]
      |> Ash.SparkFile.compile!(bindings: %{"input_title" => &__MODULE__.input_title/1})
      |> Code.compile_string("generated_interface_input.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{title: "Spark"}} =
             apply(SparkExamples.InterfaceInput, :publish, [%{title: "Spark"}])

    assert_raise ArgumentError, ~r/Input\(s\) `internal` not accepted/, fn ->
      apply(SparkExamples.InterfaceInput, :publish, [%{title: "Spark"}, %{internal: "private"}])
    end
  end

  test "nested fragments can be compiled before their consumer batch" do
    fixture = Path.join([__DIR__, "fixtures", "domain_interfaces.spark"])
    [consumers, fragments] = String.split(File.read!(fixture), "\nfragment ", parts: 2)
    consumer_source = String.replace(consumers, ", SparkExamples.Interface.BlogInterfaces]", "]")
    fragment_source = "spark 1\nfragment " <> fragments

    compiled_fragments =
      [{"domain_fragments.spark", fragment_source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_domain_fragments.ex")

    on_exit(fn ->
      Enum.each(compiled_fragments, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    compiled_consumers =
      [{"domain_consumers.spark", consumer_source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_domain_consumers.ex")

    on_exit(fn ->
      Enum.each(compiled_consumers, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{title: "From separate batches"}} =
             apply(SparkExamples.Interface.Posts, :publish, ["From separate batches"])
  end

  test "fragments also attach to signal modules" do
    source = """
    spark 1

    signals SparkExamples.Fragment.Events do
        use_options do fragments [SparkExamples.Fragment.SharedEvents] end
    end

    fragment SparkExamples.Fragment.SharedEvents for signals do
        signals do
            signal :published do
                argument :title, :string, allow_nil?: false
            end
        end
    end

    """

    modules =
      [{"fragments.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_fragment_hosts.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{name: :published} =
             Ash.Signals.Info.signal(SparkExamples.Fragment.Events, :published)
  end

  test "a signal inherited through two branches generates one payload type" do
    source = """
    spark 1
    typed_struct SparkExamples.Fragment.SignalEnvelope do
        typed_struct do
            field :payload, SparkExamples.Fragment.BranchedEvents.Published, allow_nil?: false
        end
    end
    signals SparkExamples.Fragment.BranchedEvents do
        use_options fragments: [SparkExamples.Fragment.Left, SparkExamples.Fragment.Right]
    end
    fragment SparkExamples.Fragment.Left for signals do
        use_options fragments: [SparkExamples.Fragment.Publication]
    end
    fragment SparkExamples.Fragment.Right for signals do
        use_options fragments: [SparkExamples.Fragment.Publication]
    end
    fragment SparkExamples.Fragment.Publication for signals do
        signals do
            signal :published do
                argument :title, :string, allow_nil?: false
            end
        end
    end
    """

    modules =
      [{"branched_signals.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_branched_signals.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    events = SparkExamples.Fragment.BranchedEvents
    payload_type = SparkExamples.Fragment.BranchedEvents.Published

    assert [%{name: :published, struct: ^payload_type}] = Ash.Signals.Info.signals(events)

    attrs = %{title: "Fragment payload", signal_id: Ash.UUIDv7.generate()}

    assert {:ok, %{payload: %{__struct__: ^payload_type, title: "Fragment payload"}}} =
             apply(SparkExamples.Fragment.SignalEnvelope, :new, [%{payload: attrs}])
  end

  test "typed structs inherit nested fields and their constraints from fragments" do
    source = """
    spark 1
    typed_struct SparkExamples.Fragment.Receipt do
        use_options fragments: [SparkExamples.Fragment.ReceiptFields]
    end
    typed_struct SparkExamples.Fragment.DetailedReceipt do
        use_options fragments: [SparkExamples.Fragment.ReceiptFields]
        typed_struct do field :note, :string, default: "Printed" end
    end
    fragment SparkExamples.Fragment.ReceiptFields for typed_struct do
        use_options fragments: [SparkExamples.Fragment.ReceiptTitle]
        typed_struct do field :copies, :integer, default: 1 end
    end
    fragment SparkExamples.Fragment.ReceiptTitle for typed_struct do
        typed_struct do field :title, SparkExamples.Fragment.Title, allow_nil?: false end
    end
    new_type SparkExamples.Fragment.Title do
        subtype_of :string
        constraints [min_length: 3]
    end
    """

    modules =
      [{"typed_struct_fragments.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_typed_struct_fragments.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    receipt = SparkExamples.Fragment.Receipt
    assert function_exported?(receipt, :handle_change, 3)
    assert {:ok, %{title: "Blog", copies: 1}} = apply(receipt, :new, [%{title: "Blog"}])
    assert {:error, _} = apply(receipt, :new, [%{title: "Hi"}])

    assert {:ok, %{title: "Blog", copies: 1, note: "Printed"}} =
             apply(SparkExamples.Fragment.DetailedReceipt, :new, [%{title: "Blog"}])
  end

  test "Reactor fragments add native and Ash steps and can compose forward-declared Reactors" do
    source = """
    spark 1
    reactor SparkExamples.Fragment.Workflow do
        use_options fragments: [SparkExamples.Fragment.WorkflowSteps]
        input :title
        return :payload
    end
    fragment SparkExamples.Fragment.WorkflowSteps for reactor do
        action :confirmed, SparkExamples.Fragment.WorkflowResource do
            inputs %{title: input(:title)}
        end
        compose :payload, SparkExamples.Fragment.Payload do
            argument :title, result(:confirmed)
        end
    end
    reactor SparkExamples.Fragment.Payload do
        use_options fragments: [SparkExamples.Fragment.PayloadSteps]
        input :title
        return :data
    end
    fragment SparkExamples.Fragment.PayloadSteps for reactor do
        collect :data do argument :title, input(:title) end
    end
    resource SparkExamples.Fragment.WorkflowResource do
        domain SparkExamples.Fragment.Flows
        actions do
            action :confirm, :string do
                primary? true
                argument :title, :string, allow_nil?: false
                run implementation(confirm_title)
            end
        end
    end
    """

    sources = [{"reactor_fragments.spark", source}]
    options = [bindings: %{"confirm_title" => &__MODULE__.confirm_title/2}]
    assert Ash.SparkFile.Diagnostics.check(sources, options) == []

    modules =
      sources
      |> Ash.SparkFile.compile!(options)
      |> Code.compile_string("generated_reactor_fragments.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{title: "Confirmed Blog"}} =
             Reactor.run(SparkExamples.Fragment.Workflow, %{title: "Blog"})
  end

  def confirm_title(input, _context),
    do: {:ok, "Confirmed " <> Ash.ActionInput.get_argument(input, :title)}

  test "wrong fragment hosts underline each attachment and reject generation" do
    sources = [
      {"reactor.spark",
       """
       spark 1
       alias SparkExamples.Fragment.Fields, as: Fields
       reactor SparkExamples.Fragment.Host do
           use_options fragments: [SparkExamples.Fragment.Good, Fields]
           return :payload
       end
       """},
      {"fragments.spark",
       """
       spark 1
       fragment SparkExamples.Fragment.Good for reactor do
           use_options do
               fragments [
                   SparkExamples.Fragment.Fields
               ]
           end
           collect :payload do argument :title, value("Blog") end
       end
       fragment SparkExamples.Fragment.Fields for typed_struct do
           typed_struct do field :title, :string end
       end
       """}
    ]

    diagnostics = Ash.SparkFile.Diagnostics.check(sources)

    tokens =
      Enum.map(diagnostics, fn diagnostic ->
        %{
          file: file,
          line: line,
          column: first,
          end_column: last,
          severity: :error,
          message: message
        } = diagnostic

        assert message ==
                 "SparkExamples.Fragment.Fields is a typed_struct fragment and cannot attach to reactor."

        text = sources |> List.keyfind(file, 0) |> elem(1)
        token = Enum.at(String.split(text, "\n"), line - 1) |> binary_part(first, last - first)
        {file, token}
      end)

    assert tokens == [
             {"fragments.spark", "SparkExamples.Fragment.Fields"},
             {"reactor.spark", "Fields"}
           ]

    assert_raise CompileError, ~r/is a typed_struct fragment and cannot attach to reactor/, fn ->
      Ash.SparkFile.compile!(sources)
    end
  end

  defmodule NativeSignals do
    use Spark.Dsl.Fragment, of: Ash.Signals

    signals do
      signal :published
    end
  end

  test "compiled Elixir fragments must also match the attachment host" do
    source = """
    spark 1
    reactor SparkExamples.Fragment.NativeFlow do
        use_options fragments: [#{inspect(NativeSignals)}]
        collect :payload do argument :title, value("Blog") end
        return :payload
    end
    """

    assert [%{line: 3, column: first, end_column: last, severity: :error, message: message}] =
             Ash.SparkFile.Diagnostics.check([{"native_fragment.spark", source}])

    assert message =~ "is a signals fragment and cannot attach to reactor"

    assert binary_part(Enum.at(String.split(source, "\n"), 2), first, last - first) ==
             inspect(NativeSignals)
  end

  test "unknown and non-fragment references report each invalid attachment" do
    source = """
    spark 1
    alias SparkExamples.Fragment.Missing, as: Missing
    reactor SparkExamples.Fragment.FlowMissing do
        use_options fragments: [Missing, SparkExamples.Fragment.Ordinary, Enum]
        collect :payload do argument :title, value("Blog") end
        return :payload
    end
    typed_struct SparkExamples.Fragment.Ordinary do
        typed_struct do field :title, :string end
    end
    """

    diagnostics = Ash.SparkFile.Diagnostics.check([{"missing.spark", source}])

    assert Enum.map(diagnostics, & &1.message) == [
             "Unknown reactor fragment SparkExamples.Fragment.Missing.",
             "SparkExamples.Fragment.Ordinary is a module, but it is not a Spark fragment.",
             "Enum is a module, but it is not a Spark fragment."
           ]

    assert Enum.map(diagnostics, fn %{line: line, column: first, end_column: last} ->
             source |> String.split("\n") |> Enum.at(line - 1) |> binary_part(first, last - first)
           end) == ["Missing", "SparkExamples.Fragment.Ordinary", "Enum"]

    assert_raise CompileError, ~r/Ordinary is a module, but it is not a Spark fragment/, fn ->
      Ash.SparkFile.compile!([{"missing.spark", source}])
    end
  end

  test "an invalid fragment header does not also mark its attachment as unknown" do
    sources = [
      {"consumer.spark",
       """
       spark 1
       reactor SparkExamples.Fragment.EditingConsumer do
           use_options fragments: [SparkExamples.Fragment.Editing]
           return :payload
       end
       """},
      {"editing.spark",
       """
       spark 1
       fragment SparkExamples.Fragment.Editing for wrong_host do
           collect :payload do argument :message, value("Editing") end
       end
       """}
    ]

    assert [%{file: "editing.spark", message: message}] = Ash.SparkFile.Diagnostics.check(sources)
    assert message =~ "expected 'fragment ModuleName for"
  end

  test "generation defers an unloaded native fragment until Elixir compiles the consumer" do
    source = """
    spark 1
    reactor SparkExamples.Fragment.LateWorkflow do
        use_options fragments: [SparkExamples.Fragment.NativeLateSteps]
        return :result
    end
    """

    refute Code.ensure_loaded?(SparkExamples.Fragment.NativeLateSteps)
    generated = Ash.SparkFile.compile!([{"late_fragment.spark", source}])

    modules =
      Code.compile_string("""
      defmodule SparkExamples.Fragment.NativeLateSteps do
        use Spark.Dsl.Fragment, of: Reactor
        collect :result do
          argument :message, value("Compiled later")
        end
      end

      #{generated}
      """)

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert {:ok, %{message: "Compiled later"}} =
             Reactor.run(SparkExamples.Fragment.LateWorkflow, %{})
  end

  test "circular fragment attachments report the Spark source" do
    source = """
    spark 1
    fragment First for resource do use_options do fragments [Second] end end
    fragment Second for resource do use_options do fragments [First] end end
    """

    error =
      assert_raise CompileError, ~r/circular fragment attachment: First -> Second -> First/, fn ->
        Ash.SparkFile.compile!([{"fragment_cycle.spark", source}])
      end

    assert error.file == "fragment_cycle.spark"
    assert error.line == 2
  end

  test "a compiled fragment cannot close a cycle into the current batch" do
    first =
      "spark 1\nfragment SparkExamples.Fragment.Compiled for resource do use_options fragments: [SparkExamples.Fragment.Current] end"

    modules =
      [{"compiled_fragment.spark", first}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_precompiled_fragment.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    second =
      "spark 1\nfragment SparkExamples.Fragment.Current for resource do use_options fragments: [SparkExamples.Fragment.Compiled] end"

    error =
      assert_raise CompileError,
                   ~r/circular fragment attachment through a compiled fragment/,
                   fn ->
                     Ash.SparkFile.compile!([{"current_fragment.spark", second}])
                   end

    assert error.file == "current_fragment.spark"
    assert error.line == 2
  end

  test "only known hosts can declare fragments" do
    assert_raise CompileError, ~r/expected 'fragment ModuleName for/, fn ->
      Ash.SparkFile.compile!([{"bad.spark", "spark 1\nfragment Bad for custom do end"}])
    end
  end
end
