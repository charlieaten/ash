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

  test "a domain interface transforms a custom input using a named host function" do
    source = """
    spark 1
    domain SparkExamples.InterfaceInput do
      resources do
        resource SparkExamples.InterfaceInput.Post do
          define :publish do
            action :create
            args [:input]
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
      end
      actions do
        defaults [create: [:title]]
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
