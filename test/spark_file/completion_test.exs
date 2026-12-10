# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.CompletionTest do
  use ExUnit.Case, async: true

  alias Ash.SparkFile.Completion
  alias Ash.SparkFile.Completion.Compiled

  defmodule LocalExtension do
    @section %Spark.Dsl.Section{
      name: :ranking,
      describe: "Configures ranking for this resource.",
      sections: [
        %Spark.Dsl.Section{
          name: :output,
          describe: "Controls how the rank is presented.",
          schema: [format: [type: {:in, [:decimal, :percent]}, doc: "The output format."]]
        }
      ],
      schema: [threshold: [type: :integer], processor: [type: {:fun, 3}]]
    }
    @attribute Ash.Resource.Dsl.sections()
               |> Enum.find(&(&1.name == :attributes))
               |> Map.fetch!(:entities)
               |> Enum.find(&(&1.name == :attribute))
    @patch %Spark.Dsl.Patch.AddEntity{
      section_path: [:attributes],
      entity: %{@attribute | name: :ranking_field}
    }

    use Spark.Dsl.Extension, sections: [@section], dsl_patches: [@patch]
  end

  defmodule UnavailableExtension do
    use Spark.Dsl.Extension,
      sections: [],
      add_extensions: [Ash.SparkFile.UninstalledCompletionDependency]
  end

  defmodule ReferenceExtension do
    defmodule Reference do
      defstruct [:relationship, :on_delete, __spark_metadata__: nil]
    end

    @reference %Spark.Dsl.Entity{
      name: :reference,
      args: [:relationship],
      schema: [
        relationship: [type: :atom, required: true],
        on_delete: [type: {:one_of, [:delete, :restrict]}]
      ],
      target: Reference
    }

    @postgres %Spark.Dsl.Section{
      name: :postgres,
      sections: [%Spark.Dsl.Section{name: :references, entities: [@reference]}]
    }

    use Spark.Dsl.Extension, sections: [@postgres]
  end

  defmodule CompiledFragment do
    use Spark.Dsl.Fragment, of: Ash.Resource, extensions: [LocalExtension]
  end

  defmodule CompiledFields do
    use Spark.Dsl.Fragment, of: Ash.Resource

    attributes do
      attribute :fragment_title, :string, public?: true
      attribute :fragment_hidden, :string, writable?: false, sortable?: false
    end

    relationships do
      belongs_to :fragment_org, Ash.Test.Flow.Org, attribute_writable?: true
    end

    pipelines do
      pipeline :compiled do
        validate present(:fragment_title)
      end
    end

    actions do
      defaults [:read]
      read :fragment_list

      read :with_required_argument do
        argument :term, :string, allow_nil?: false
        argument :internal, :boolean, public?: false
      end
    end
  end

  defmodule CompiledAggregateTypes do
    use Spark.Dsl.Fragment, of: Ash.Resource

    aggregates do
      first :fragment_visible, :comments, :visible
      count :fragment_count, :comments
    end
  end

  defmodule CompiledForeignKey do
    use Spark.Dsl.Fragment, of: Ash.Resource

    relationships do
      belongs_to :saved, Ash.Test.Flow.Org,
        source_attribute: :saved_flag,
        attribute_type: :boolean
    end
  end

  defmodule CompiledCalculation do
    use Ash.Resource, data_layer: :embedded

    calculations do
      calculate :label, :string, expr(^arg(:locale)) do
        argument :locale, :string, default: "en"
      end
    end
  end

  test "completion sees extensions selected by the current declaration" do
    prefix = """
    spark 1
    resource Example.Post do
        use_options extensions: [#{inspect(LocalExtension)}]
    """

    assert "ranking" in labels(prefix <> "    ")
    assert "threshold" in labels(prefix <> "    ranking do\n        ")
    assert "ranking_field" in labels(prefix <> "    attributes do\n        ")
    refute "ranking" in labels("spark 1\nresource Example.Other do\n    ")
  end

  test "reference completion uses resource relationships when the extension declares that argument" do
    prefix = """
    spark 1
    resource Example.CommentLike do
      use_options do extensions [#{inspect(ReferenceExtension)}] end

      postgres do
        references do
    """

    relationships = """
        end
      end
      relationships do
        belongs_to :user, Example.User
        belongs_to :comment, Example.Comment
      end
      attributes do attribute :note, :string end
    end
    """

    for spelling <- ["", ":"] do
      cursor = prefix <> "      reference " <> spelling
      document = cursor <> if(spelling == "", do: ":user", else: "user") <> "\n" <> relationships

      assert Enum.map(Completion.items(cursor, [], %{}, fn -> [] end, document), & &1.label) ==
               [":comment", ":user"]
    end

    for spelling <- ["", ":"] do
      assert labels(prefix <> "      reference :user, on_delete: " <> spelling) ==
               [":delete", ":restrict"]
    end

    unavailable =
      "spark 1\nresource Example.CommentLike do\n  postgres do references do reference :"

    assert labels(unavailable) == []
  end

  test "completion follows extension selections through fragments and later options" do
    source = """
    spark 1
    fragment Example.RankSettings for resource do
        use_options do extensions [#{inspect(LocalExtension)}] end
    end
    fragment Example.Local for resource do
        use_options fragments: [Example.RankSettings]
    end
    resource Example.Post do
        ranking do threshold 10 end
        use_options fragments: [Example.Local]
    end
    """

    prefix = """
    spark 1
    resource Example.Post do
        ranking do
    """

    assert "threshold" in (Completion.items(prefix <> "        ", [], %{}, fn -> [source] end)
                           |> Enum.map(& &1.label))

    for fragment <- ["Example.Local", inspect(CompiledFragment)] do
      prefix = "spark 1\nresource Example.Post do\n    use_options fragments: [#{fragment}]\n    "

      assert "ranking" in (Completion.items(prefix, [], %{}, fn -> [source] end)
                           |> Enum.map(& &1.label))
    end
  end

  test "top-level suggestions see later use options in the current editor buffer" do
    prefix = "spark 1\nresource Example.Post do\n    "

    document = prefix <> "use_options extensions: [#{inspect(LocalExtension)}]\nend"
    sources = fn -> flunk("The current editor buffer has the needed extension options") end

    assert "ranking" in Enum.map(Completion.items(prefix, [], %{}, sources, document), & &1.label)
  end

  test "fields from locally selected extensions complete inside expressions" do
    source = """
    spark 1
    resource Example.Post do
        use_options extensions: [#{inspect(LocalExtension)}]
        attributes do
            ranking_field :rank, :integer
        end
        actions do
            read :list do
                filter expr(
    """

    assert ["rank"] == item_labels(Completion.items(source), 5)
  end

  test "completes nested sections of the top-level Reactor DSL" do
    prefix = "spark 1\nreactor Example.Workflow do\n  "

    assert %{
             documentation: "Middleware to be added to the Reactor",
             insertText: "middlewares do\n\t$0\nend"
           } =
             Enum.find(Completion.items(prefix), &(&1.label == "middlewares"))

    assert %{documentation: "Name a middleware to be added to the Reactor."} =
             Enum.find(
               Completion.items(prefix <> "middlewares do\n    "),
               &(&1.label == "middleware")
             )

    assert "description" in labels(
             prefix <> "middlewares do\n    middleware Example.Middleware do\n      "
           )
  end

  test "suggests the declarations in an unfinished core DSL block" do
    assert "resource" in labels("spark 1\n")
    assert "attributes" in labels("spark 1\nresource Example.Post do\n")
    assert "attribute" in labels("spark 1\nresource Example.Post do\n  attributes do\n    ")

    assert "pagination" in labels(
             "spark 1\nresource Example.Post do\n  actions do\n    read :list do\n      "
           )
  end

  test "suggests core types when the next positional argument is a type" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    attribute :title, "
    items = Completion.items(prefix)
    assert %{insertText: ":string"} = Enum.find(items, &(&1.label == "string"))
    assert %{insertTextFormat: 2} = Enum.find(items, &(&1.label == "array"))
    refute "allow_nil?" in Enum.map(items, & &1.label)
  end

  test "type positions include project declarations without requiring successful compilation" do
    prefix = """
    spark 1
    enum Example.Local values: [draft]
    resource Example.Post do
      attributes do
    """

    declarations = fn ->
      [
        """
        spark 1
        # enum Example.Comment values: [draft]
        new_type Example.Title subtype_of: :string
        typed_struct Example.Payload do
          typed_struct do
        """,
        """
        spark 1
        enum Example.Local values: [published]
        resource Example.Literal do
          resource do
            description \"\"\"
        enum Example.InsideString values: [draft]
            \"\"\"
          end
        end
        """
      ]
    end

    items = Completion.items(prefix <> "    attribute :title, ", [], %{}, declarations)
    labels = Enum.map(items, & &1.label)
    assert "string" in labels

    assert %{label: "Example.Title", insertText: "Example.Title"} in Enum.map(
             items,
             &Map.take(&1, [:label, :insertText])
           )

    assert "Example.Payload" in labels
    assert Enum.count(labels, &(&1 == "Example.Local")) == 1
    refute "Example.Comment" in labels
    refute "Example.InsideString" in labels

    subtype_items =
      Completion.items("spark 1\nnew_type Example.Title subtype_of: ", [], %{}, declarations)

    assert "Example.Payload" in Enum.map(subtype_items, & &1.label)
    refute "Example.Title" in Enum.map(subtype_items, & &1.label)

    assert "attribute" in Enum.map(
             Completion.items(prefix <> "    ", [], %{}, fn ->
               flunk("Types should only be loaded for type positions")
             end),
             & &1.label
           )
  end

  test "completes inline use options and named types" do
    resource = "spark 1\nresource Example.Post do\n    "
    assert "domain" in labels(resource <> "use_options ")
    assert "boolean" not in labels(resource <> "use_options ")
    assert "string" in labels("spark 1\nnew_type Example.Label subtype_of: ")
    assert "values" in labels("spark 1\nenum Example.State ")

    sources = fn ->
      [
        "spark 1\nnew_type Example.Label subtype_of: :string\nenum Example.State values: [:draft]"
      ]
    end

    items =
      Completion.items(resource <> "attributes do\n        attribute :name, ", [], %{}, sources)

    assert Enum.any?(items, &(&1.label == "Example.Label"))
    assert Enum.any?(items, &(&1.label == "Example.State"))
  end

  test "explicit extension options suggest available providers for their host role" do
    resource = "spark 1\nresource Example.ExtensionOptions do\n    "
    domain = "spark 1\ndomain Example.ExtensionOptions do\n    "
    configured = [resource: [LocalExtension, UnavailableExtension, Ash.DataLayer.Ets]]

    names = fn text -> Completion.items(text, configured) |> Enum.map(& &1.label) end
    local = inspect(LocalExtension)

    assert names.(resource <> "use_options extensions: [") == [local]
    assert names.(resource <> "use_options do\n  extensions [") == [local]
    assert names.(resource <> "use_options extensions: [#{local}, ") == []
    assert names.(domain <> "use_options extensions: [") == []
    assert names.(resource <> "use_options authorizers: [") == ["Ash.Policy.Authorizer"]
    assert names.(domain <> "use_options do\n  authorizers [") == ["Ash.Policy.Authorizer"]
    assert names.(resource <> "use_options notifiers: [") == ["Ash.Notifier.PubSub"]

    assert names.(resource <> "use_options do\n  data_layer ") ==
             [":embedded", "Ash.DataLayer.Ets", "Ash.DataLayer.Mnesia", "Ash.DataLayer.Simple"]

    assert "attribute" in names.(resource <> "attributes do\n")
  end

  test "completes canonical argument options inline and inside a block" do
    action = "spark 1\nresource Example.Post do\n  actions do\n    create :create do\n      "

    calculation =
      "spark 1\nresource Example.Post do\n  calculations do\n    calculate :title, :string, expr(arg(:prefix)) do\n      "

    for owner <- [action, calculation] do
      inline = owner <> "argument :prefix, :string, "
      items = Completion.items(inline)
      assert %{insertText: "allow_nil?: "} = Enum.find(items, &(&1.label == "allow_nil?"))
      assert "allow_nil?" not in labels(inline <> "allow_nil?: true, ")
      assert ["false", "true"] == labels(inline <> "allow_nil?: ")
      assert "allow_nil?" in labels(owner <> "argument :prefix, :string do\n        ")
    end
  end

  test "completes options around an optional action return type" do
    actions = "spark 1\nresource Example.Post do\n  actions do\n    "

    assert "description" in labels(actions <> "action :greet, ")
    assert "returns" in labels(actions <> "action :greet, ")
    assert "string" in labels(actions <> "action :greet, returns: ")
    assert ["false", "true"] == labels(actions <> ~s|action :greet, "public?": |)
    assert "public?" in labels(actions <> "action :greet, :string do\n      ")
  end

  test "generic action signal mappings complete fields of the declared result" do
    project = """
    spark 1
    typed_struct Example.Published do
      typed_struct do
        field :title, :string
        field :headline, :string
      end
    end
    signals Example.Events do
      signals do signal :published do argument :title, :string end end
    end
    """

    prefix = fn action ->
      """
      spark 1
      resource Example.Article do
        storage embedded
        attributes do attribute :local_only, :string end
        actions do
          #{action} do
      """ <> "      emit Example.Events, :published, fields: ["
    end

    labels = fn source, document ->
      Completion.items(source, [], %{}, fn -> [project] end, document) |> Enum.map(& &1.label)
    end

    result = prefix.("action :send, Example.Published")
    assert labels.(result <> "title: :", nil) == [":headline", ":title"]
    assert labels.(result, nil) == ["title", ":title"]

    result = prefix.("action :preview, :map")
    assert labels.(result <> "title: :", nil) == []
    with_key = result <> "title: :"

    document =
      with_key <>
        "excerpt]\n      constraints fields: [excerpt: [type: :string]]\n    end\n  end\nend"

    assert labels.(with_key, document) == [":excerpt"]
  end

  test "completes calculation options around an optional implementation" do
    calculations = "spark 1\nresource Example.Post do\n  calculations do\n    "

    assert "calculation" in labels(calculations <> "calculate :score, :integer, ")
    assert "public?" in labels(calculations <> "calculate :score, :integer, ")
    assert "public?" in labels(calculations <> "calculate :score, :integer, expr(1), ")
    assert "argument" in labels(calculations <> "calculate :score, :integer, expr(1) do\n      ")
  end

  test "completes policies and checks in their respective nested scopes" do
    policies = "spark 1\nresource Example.Post do\n  policies do\n    "
    group = policies <> "policy_group action_type(:read) do\n      "
    nested = group <> "policy_group [actor_present()] do\n        "
    policy = nested <> "policy do\n          "

    assert "bypass" in labels(policies)
    assert "policy_group" in labels(group)
    assert "policy" in labels(nested)
    refute "authorize_if" in labels(nested)
    assert "authorize_if" in labels(policy)
    assert "forbid_unless" in labels(policy)
    refute "field_policy" in labels(policy)
  end

  test "pipeline arguments come from the actions that run the current step" do
    fragment = """
    spark 1
    fragment Example.SharedSteps for resource do
      pipelines do
        pipeline :review do
    """

    project = """
    spark 1
    fragment Example.NestedSteps for resource do
      use_options fragments: [Example.SharedSteps]
      actions do
        update :edit do
          argument :common, :string
          argument :writer_only, :integer
          pipe_through [:review]
        end
      end
    end

    resource Example.Post do
      use_options fragments: [Example.NestedSteps]
      actions do
        read :list do
          argument :common, :string
          argument :reader_only, :integer
          pipe_through :review
        end
      end
    end

    resource Example.Comment do
      use_options fragments: [Example.SharedSteps]
      actions do
        update :publish do
          argument :common, :string
          argument :writer_only, :integer
          argument :publish_only, :integer
          pipe_through :review
        end
        update :unrelated do
          argument :unused, :string
        end
      end
    end
    """

    labels = fn suffix ->
      Completion.items(fragment <> suffix, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("    validate argument_equals(") == [":common"]
    assert labels.("    change manage_relationship(") == [":common", ":writer_only"]
    assert labels.("    prepare build(filter: expr(arg(:") == ["common", "reader_only"]
    assert labels.(~s|    prepare build(filter: expr(string_split(title, " ", trim?: arg(:|) == []
    assert labels.("    prepare build(filter: expr(string_length(arg(:") == ["common"]
    assert labels.("    validate argument_in(") == [":common"]

    prefix =
      """
      spark 1
      resource Example.Direct do
        pipelines do
          pipeline :review do
      """ <> "      validate argument_equals("

    document =
      prefix <>
        """

            end
          end
          actions do
            update :revise do
              argument :common, :string
              pipe_through :review
            end
          end
        end
        """

    assert Completion.items(prefix, [], %{}, fn -> [document] end, document)
           |> Enum.map(& &1.label) == [":common"]
  end

  test "pipeline completions use callers that can pass the invocation and step guards" do
    source = """
    spark 1
    resource Example.GuardedPipeline do
      pipelines do
        pipeline :search do
          prepare build(filter: expr(arg(:query))) do
            where STEP_GUARD
          end
        end
      end

      actions do
        read :find do
          argument :query, :string
          pipe_through :search
        end

        read :browse do
          argument :browse_only, :string
          pipe_through :search, where: INVOCATION_GUARD
        end
      end
    end
    """

    for {invocation, step, expected} <- [
          {"action_is(:find)", "present(:id)", ["query"]},
          {"negate(action_is(:browse))", "present(:id)", ["query"]},
          {"all([action_is([:find, :preview]), present(:id)])", "present(:id)", ["query"]},
          {"any([action_is(:find), present(:id)])", "present(:id)", []},
          {"Custom.action_is(:find)", "present(:id)", []},
          {"present(:id)", "action_is(:find)", ["query"]},
          {"present(:id)", "action_is(:browse)", ["browse_only"]},
          {"action_is(:find)", "action_is(:browse)", []}
        ] do
      document =
        source
        |> String.replace("INVOCATION_GUARD", invocation)
        |> String.replace("STEP_GUARD", step)

      [before, _] = String.split(document, "arg(:", parts: 2)

      assert Completion.items(before <> "arg(:", [], %{}, fn -> [document] end, document)
             |> Enum.map(& &1.label) == expected
    end
  end

  test "fragment actions complete pipelines common to their resource hosts" do
    fragment = """
    spark 1
    fragment Example.SharedActions for resource do
      actions do
        create :publish do
          pipe_through [:own, :shared]
        end
      end
      pipelines do
        pipeline :own, description: "Declared alongside the action."
      end
    end
    """

    hosts = """
    spark 1
    resource Example.First do
      use_options fragments: [Example.SharedActions]
      pipelines do
        pipeline :shared, description: "First implementation."
        pipeline :first_only, description: "Only on the first host."
      end
    end

    resource Example.Second do
      use_options fragments: [Example.Outer]
      pipelines do
        pipeline :second_only, description: "Only on the second host."
      end
    end

    fragment Example.Outer for resource do
      use_options fragments: [Example.SharedActions]
      pipelines do
        pipeline :shared, description: "Second implementation."
      end
    end
    """

    [before, _] = String.split(fragment, ":shared", parts: 2)

    complete = fn sources ->
      Completion.items(before, [], %{}, fn -> sources end, fragment)
      |> Enum.map(& &1.label)
    end

    assert complete.([hosts]) == [":shared"]
    assert complete.([]) == []
  end

  test "pipe_through completes pipelines from the resource and its attached fragments" do
    prefix = """
    spark 1
    resource Example.Post do
      use_options fragments: [Example.First, #{inspect(CompiledFields)}]
      actions do
        create :publish do
    """

    suffix = """
        end
      end
      pipelines do
        pipeline :local do
          change set_attribute(:status, :published)
        end
      end
    end
    """

    sources = fn ->
      [
        """
        spark 1
        fragment Example.First for resource do
          use_options fragments: [Example.Second]
        end

        fragment Example.Second for resource do
          pipelines do
            pipeline :inherited do
              validate present(:title)
            end
          end
        end

        resource Example.Other do
          pipelines do
            pipeline :unrelated do
              validate present(:title)
            end
          end
        end
        """
      ]
    end

    names = fn value ->
      source = prefix <> "      pipe_through " <> value
      Completion.items(source, [], %{}, sources, source <> "\n" <> suffix) |> Enum.map(& &1.label)
    end

    assert names.("") == [":compiled", ":inherited", ":local"]
    assert names.(":") == [":compiled", ":inherited", ":local"]
    assert names.("[") == [":compiled", ":inherited", ":local"]
    assert names.("[:local, ") == [":compiled", ":inherited"]
  end

  defmodule CompiledSignals do
    use Ash.Signals

    signals do
      signal :archived do
        argument :reason, :atom, constraints: [one_of: [:expired, :deleted]]
      end
    end
  end

  test "emission and listener completion use their own signal module and attached fragments" do
    source = """
    spark 1
    signals Example.Events do
      use_options fragments: [Example.MoreEvents]
      signals do
        signal :published
      end
    end

    fragment Example.MoreEvents for signals do
      signals do
        signal :edited
      end
    end

    signals Example.OtherEvents do
      signals do signal :unrelated end
    end

    resource Example.Post do
      alias Example.Events, as: Events
    """

    names = fn suffix ->
      source |> Kernel.<>(suffix) |> Completion.items() |> Enum.map(& &1.label)
    end

    create = "  actions do\n    create :publish do\n      emit "
    assert "Example.Events" in names.(create)
    assert inspect(CompiledSignals) in names.(create)
    assert names.(create <> "Events, :") == [":edited", ":published"]
    assert names.(create <> inspect(CompiledSignals) <> ", ") == [":archived"]

    from = "  signals_in do\n    from "
    assert "Example.Events" in names.(from)
    assert names.(from <> "Events do\n      on :") == [":edited", ":published"]
    assert names.(from <> "Example.OtherEvents do\n      on ") == [":unrelated"]
  end

  test "suggests project resources in relationship and domain-registration slots" do
    sources = fn ->
      [
        """
        spark 1
        resource Example.Author do
            domain Example.Blog
        end
        resource Example.PostTag do
            domain Example.Blog
        end
        domain Example.Explicit do
        end
        enum Example.Status values: [draft]
        """
      ]
    end

    resource = "spark 1\nresource Example.Post do\n  relationships do\n    "

    for suffix <- [
          "belongs_to :author, ",
          "has_many :tags, ",
          "many_to_many :tags, Example.Tag, through: ",
          "many_to_many :tags, Example.Tag do\n      through "
        ] do
      items = Completion.items(resource <> suffix, [], %{}, sources)

      assert %{insertText: "Example.Author"} =
               Enum.find(items, &(&1.label == "Example.Author"))

      labels = Enum.map(items, & &1.label)
      assert "Example.PostTag" in labels
      assert "__MODULE__" in labels
      refute "Example.Explicit" in labels
      refute "Example.Status" in labels
    end

    items =
      Completion.items(
        "spark 1\ndomain Example.Blog do\n  resources do\n    resource ",
        [],
        %{},
        sources
      )

    labels = Enum.map(items, & &1.label)
    assert "Example.Author" in labels
    refute "__MODULE__" in labels
  end

  test "suggests module aliases in the scope and kind of the completion slot" do
    sources = fn ->
      [
        """
        spark 1
        resource Example.Author do
          domain Example.Blog
        end
        alias Example, as: Catalog
        enum Catalog.Status values: [:draft]
        """
      ]
    end

    declarations = """
    spark 1
    alias Example, as: Blog

    resource Example.Post do
      alias Example.Author, as: Writer
      alias Example.Blog, as: Publishing
      alias Example.Status, as: State
      alias Ash.Type.String, as: Text
      alias Other.Namespace, as: Example

      relationships do
    """

    relationship = Completion.items(declarations <> "    belongs_to :author, ", [], %{}, sources)

    assert %{label: "Writer", insertText: "Writer"} =
             Enum.find(relationship, &(&1.label == "Writer"))

    names = Enum.map(relationship, & &1.label)
    assert "Blog.Author" in names
    assert "Elixir.Example.Author" in names
    refute "Example.Author" in names
    refute "State" in names
    refute "Text" in names
    refute "Publishing" in names

    domain = String.replace(declarations, "relationships do\n", "domain ")
    domains = Completion.items(domain, [], %{}, sources) |> Enum.map(& &1.label)
    assert "Publishing" in domains
    assert "Elixir.Example.Blog" in domains
    refute "Writer" in domains

    attributes = String.replace(declarations, "relationships do", "attributes do")
    types = Completion.items(attributes <> "    attribute :state, ", [], %{}, sources)
    assert %{label: "State", insertText: "State"} = Enum.find(types, &(&1.label == "State"))
    assert %{label: "Text", insertText: "Text"} = Enum.find(types, &(&1.label == "Text"))
    refute Enum.any?(types, &(&1.label in ["Writer", "Catalog.Status"]))

    other_resource =
      declarations <>
        """
          end
        end

        resource Example.Other do
          relationships do
            belongs_to :author,
        """

    names = Completion.items(other_resource, [], %{}, sources) |> Enum.map(& &1.label)
    assert "Blog.Author" in names
    assert "Example.Author" in names
    refute "Writer" in names
    refute "Elixir.Example.Author" in names
  end

  test "suggests resource fields in expressions across local and fragment declarations" do
    source = """
    spark 1
    resource Example.Post do
        domain Example
        use_options fragments: [Example.Fields]
        use_options do
            fragments [Example.Summary]
        end
        attributes do
            attribute :title, :string, public?: true, allow_nil?: false
            timestamps()
        end
        relationships do
            belongs_to :author, Example.Author
        end
        calculations do
            calculate :display, :string, expr(title)
        end
        aggregates do
            count :authors, :author
        end
    end
    fragment Example.Fields for resource do
        attributes do attribute :published?, :boolean end
    end
    fragment Example.Summary for resource do
        attributes do attribute :summary, :string end
    end
    resource Example.Author do
        domain Example
        attributes do attribute :name, :string end
        relationships do belongs_to :profile, Example.Profile end
    end
    resource Example.Profile do
        domain Example
        attributes do attribute :timezone, :string end
    end
    """

    sources = fn -> [source] end

    prefix =
      "spark 1\nalias Ash.Expr, as: E\nresource Example.Post do\n  actions do\n    read :list do\n      argument :owner, :atom\n      "

    candidates = fn suffix -> Completion.items(prefix <> suffix, [], %{}, sources) end

    assert item_labels(candidates.("filter expr("), 5) == [
             "author",
             "author_id",
             "authors",
             "display",
             "inserted_at",
             "published?",
             "summary",
             "title",
             "updated_at"
           ]

    assert [%{label: "name", insertText: "name"}, %{label: "profile"}, %{label: "profile_id"}] =
             Enum.filter(candidates.("filter expr(author."), &(&1.kind == 5))

    assert [%{label: "timezone", insertText: "timezone"}] =
             Enum.filter(candidates.("filter expr(author.profile."), &(&1.kind == 5))

    assert [%{label: "name"}, %{label: "profile"}, %{label: "profile_id"}] =
             Enum.filter(candidates.("filter expr(exists(author, "), &(&1.kind == 5))

    assert candidates.("filter expr ") == candidates.("filter expr(")
    assert candidates.("filter Ash.Expr.expr author.") == candidates.("filter expr(author.")

    assert candidates.("filter Elixir.Ash.Expr.expr author.") ==
             candidates.("filter expr(author.")

    assert candidates.("filter E.expr author.") == candidates.("filter expr(author.")
    assert candidates.("filter E.expr do: author.") == candidates.("filter expr(author.")
    assert candidates.("filter E.expr do\n        author.") == candidates.("filter expr(author.")
    assert candidates.("filter expr do: ") == candidates.("filter expr(")

    local_fields = [
      ":author_id",
      ":authors",
      ":display",
      ":inserted_at",
      ":published?",
      ":summary",
      ":title",
      ":updated_at"
    ]

    for spelling <- ["ref(", "^ref(:", "^E.ref("] do
      assert Enum.map(candidates.("filter expr(" <> spelling), & &1.label) == local_fields
    end

    assert [%{label: ":author", insertText: ":author"}] = candidates.("filter expr(ref([")
    assert [%{label: ":profile"}] = candidates.("filter expr(ref([:author, :")

    assert [%{label: ":name"}, %{label: ":profile_id"}] =
             candidates.("filter expr(ref([:author], ")

    assert [%{label: ":timezone"}] =
             candidates.("filter expr(^Ash.Expr.ref([:author, :profile], ")

    assert [] == candidates.("filter expr(ref([:missing], ")
    assert [] == candidates.("filter expr(ref([arg(:owner)], ")
    assert [%{label: ":owner"}] = candidates.("filter expr(ref([arg(")

    atomic = fn suffix ->
      Completion.items(
        "spark 1\nresource Example.Post do\n  actions do\n    update :save do\n" <>
          "      change atomic_update(:title, expr(" <> suffix,
        [],
        %{},
        sources
      )
    end

    for spelling <- ["atomic_ref(", "^Ash.Expr.atomic_ref(:"] do
      assert Enum.map(atomic.(spelling), & &1.label) ==
               local_fields -- [":authors", ":display"]
    end

    assert [] == candidates.("filter expr(parent(")
    assert [] == candidates.("filter expr(actor.")
    assert [] == candidates.("filter expr(missing.")
  end

  test "Reactor slots complete source and compiled Reactor modules" do
    project = """
    spark 1
    reactor Example.Workflow do
      input :title
      collect :result do argument :title, input(title) end
      return result
    end
    resource Example.Post do
      attributes do uuid_primary_key :id end
    end
    """

    compiled = fn ->
      %{reactor: fn -> ["Example.CompiledWorkflow"] end, resource: ["Example.CompiledPost"]}
    end

    labels = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [project] end, nil, compiled)
      |> Enum.map(& &1.label)
    end

    action = """
    spark 1
    resource Example.Publisher do
      actions do
        action :publish, :map do
    """

    for call <- [
          "reactor(",
          "Ash.Resource.Actions.Implementation.Builtins.reactor(",
          "Elixir.Ash.Resource.Actions.Implementation.Builtins.reactor("
        ] do
      assert labels.(action <> "      run " <> call) ==
               ["Example.CompiledWorkflow", "Example.Workflow"]
    end

    for step <- ["compose", "recurse"] do
      assert labels.("spark 1\nreactor Example.Parent do\n  #{step} :child, ") ==
               ["Example.CompiledWorkflow", "Example.Workflow"]
    end
  end

  test "Reactor templates and returns complete names in the active scope" do
    prefix = """
    spark 1
    reactor Example.Workflow do
      input :title
      collect :payload do argument :title, input(title) end
    """

    labels = fn line, suffix ->
      prefix = prefix <> line

      Completion.items(prefix, [], %{}, fn -> [] end, prefix <> suffix)
      |> Enum.map(& &1.label)
    end

    assert labels.("  collect :other do argument :title, input(:", ") end\nend\n") == [":title"]

    assert labels.(
             "  collect :consumer do argument :title, result(:",
             ") end\n  collect :later do argument :title, input(title) end\nend\n"
           ) == [":later", ":payload"]

    assert labels.("  return ", "\nend\n") == [":payload"]

    map =
      "  map :each do\n    source input(title)\n" <>
        "    collect :mapped do argument :value, element(:"

    assert labels.(map, ") end\n    return mapped\n  end\nend\n") == [":each"]

    assert labels.(
             "  map :each do\n    source input(title)\n" <>
               "    collect :mapped do argument :value, element(each) end\n    return ",
             "\n  end\nend\n"
           ) == [":mapped"]
  end

  test "transactions complete enclosing references and local return values" do
    prefix = """
    spark 1
    reactor Example.Workflow do
      input :title
      collect :outer do argument :title, input(title) end
      transaction :save, Example.Post do
        collect :local do argument :title, input(title) end
    """

    assert labels(prefix <> "    collect :read do argument :value, input(:") == [":title"]

    assert labels(prefix <> "    collect :read do argument :value, result(:") ==
             [":local", ":outer"]

    assert labels(prefix <> "    return :") == [":local"]

    inline = """
    spark 1
    reactor Example.Workflow do
      transaction :save, Example.Post, return: :
    """

    prefix = String.trim_trailing(inline)
    document = prefix <> "local do\n    collect :local do end\n  end\nend\n"

    assert Enum.map(Completion.items(prefix, [], %{}, fn -> [] end, document), & &1.label) ==
             [":local"]
  end

  test "wait_for completes visible step dependencies and omits selected list entries" do
    prefix = """
    spark 1
    reactor Example.Dependencies do
      input :title
      collect :outer do argument :title, input(title) end
      collect :other do argument :title, input(title) end
      step :next, Reactor.Step.ReturnAllArguments do
    """

    assert labels(prefix <> "    wait_for :") == [":other", ":outer"]
    assert labels(prefix <> "    wait_for [:outer, :") == [":other"]

    group = """
    spark 1
    reactor Example.Group do
      collect :outer do argument :title, value("Spark") end
      group :isolated do
        collect :local do argument :title, value("Spark") end
        step :next, Reactor.Step.ReturnAllArguments do
    """

    assert labels(group <> "      wait_for :") == [":local"]
  end

  test "switch references complete in the selected branch only" do
    prefix = """
    spark 1
    reactor Example.Switch do
      input :title
      collect :outer do argument :title, input(title) end
      switch :choose do
        on input(title)
        matches? implementation(first) do
          collect :branch_one do argument :title, input(title) end
          return branch_one
        end
        default do
          collect :branch_two do argument :title, input(title) end
    """

    labels = fn line ->
      Completion.items(prefix <> line, [], %{}, fn -> [] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("      collect :consumer do argument :title, result(:") ==
             [":branch_two", ":outer"]

    assert labels.("      return :") == [":branch_two", ":outer"]
  end

  test "compose and recurse arguments complete unused inputs from the child Reactor" do
    project = """
    spark 1
    reactor Example.Payload do
      input :title
      input :locale
      collect :result do argument :title, input(title) end
      return result
    end
    """

    for step <- ["compose", "recurse"] do
      prefix = """
      spark 1
      alias Example.Payload, as: Child
      reactor Example.Parent do
        input :unrelated
        #{step} :child, Child do
          argument :title, input(unrelated)
          argument :
      """

      prefix = String.trim_trailing(prefix)

      assert Completion.items(prefix, [], %{}, fn -> [project] end)
             |> Enum.map(& &1.label) == [":locale"]
    end

    prefix = """
    spark 1
    reactor Example.Parent do
      compose :child, Example.Payload do
        argument
    """

    prefix = String.trim_trailing(prefix) <> " "
    document = prefix <> "\n    argument :locale, value(:en)\n  end\nend\n"

    assert Completion.items(prefix, [], %{}, fn -> [project] end, document)
           |> Enum.map(& &1.label) == [":title"]
  end

  test "fragment attachments complete matching source and compiled hosts" do
    project = """
    spark 1
    fragment Example.Fields for typed_struct do
      typed_struct do field :title, :string end
    end
    fragment Example.First for reactor do
      collect :result do argument :value, value(1) end
    end
    fragment Example.Second for reactor do
      collect :other do argument :value, value(2) end
    end
    """

    compiled = fn -> %{fragment: fn :reactor -> ["Example.Compiled", "Example.Fields"] end} end

    labels = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [project] end, nil, compiled)
      |> Enum.map(& &1.label)
    end

    root = "spark 1\nalias Example.First, as: First\nreactor Example.Flow do\n  "

    assert labels.(root <> "use_options fragments: [First, ") ==
             ~w(Example.Compiled Example.Second)

    fragment = "spark 1\nfragment Example.First for reactor do\n  use_options do\n    "
    assert labels.(fragment <> "fragments [") == ~w(Example.Compiled Example.Second)
  end

  test "custom expression arguments suggest fields compatible with their native signatures" do
    project = """
    spark 1
    new_type Example.PublicTitle do
      subtype_of :string
    end
    resource Example.Author do
      storage embedded
      attributes do
        attribute :name, :string
        attribute :followers, :integer
      end
    end
    """

    resource = """
    spark 1
    resource Example.Article do
      storage embedded
      attributes do
        attribute :title, Example.PublicTitle
        attribute :views, :integer
      end
      relationships do
        belongs_to :author, Example.Author
      end
      calculations do
        calculate :rank, :float, expr(
    """

    items = fn expression ->
      prefix = String.trim_trailing(resource) <> expression
      Completion.items(prefix, [], %{}, fn -> [project] end)
    end

    fields = fn expression ->
      for %{kind: 5, label: label} <- items.(expression), do: label
    end

    assert "title" in fields.("jaro_distance(")
    refute "views" in fields.("jaro_distance(")
    refute "rank" in fields.("jaro_distance(")

    assert "title" in fields.(~s|jaro_distance("Edition", |)
    refute "views" in fields.(~s|jaro_distance("Edition", |)
    refute "title" in fields.("jaro_distance(views, ")

    assert fields.("jaro_distance(author.") == ["name"]
    assert "name" in fields.("author.jaro_distance(")
    refute "followers" in fields.("author.jaro_distance(")

    assert "views" in fields.("jaro_distance(fragment(")
    assert Enum.any?(items.("jaro_distance("), &(&1.label == "string_length" and &1.kind == 3))

    assert "title" in fields.("string_length(")
    refute "views" in fields.("string_length(")
    assert "name" in fields.("author.string_length(")
    refute "followers" in fields.("author.string_length(")
    refute "views" in fields.(~s|string_length("Edition", |)
  end

  test "expression completion narrows signatures using nested expression result types" do
    source = """
    spark 1
    resource Example.NestedArgument do
      storage embedded
      attributes do
        attribute :title, :string
        attribute :precision, :integer
      end
      relationships do
        belongs_to :detail, Example.Detail
      end
      calculations do
        calculate :precision_value, :integer, expr(precision) do
          argument :mode, :atom, default: :standard
        end
        calculate :title_value, :string, expr(title) do
          argument :mode, :atom, default: :standard
        end
        calculate :score, :integer, expr(
    """

    detail = """
    spark 1
    resource Example.Detail do
      storage embedded
      attributes do
        attribute :label, :string
        attribute :weight, :integer
      end
    end
    """

    labels = fn expression ->
      Completion.items(String.trim_trailing(source) <> expression, [], %{}, fn -> [detail] end)
      |> Enum.map(& &1.label)
    end

    for first <- [
          "string_length(title)",
          "call(:string_length, title)",
          "title |> string_length()",
          "detail.string_length(label)",
          "string_length(string_downcase(title))",
          "string_length(title) + 1",
          "precision_value(mode: :standard)",
          "string_length(string_join(string_split(title, \" \"), \"-\"))",
          "type(fragment(\"integer_sql\"), :integer)",
          "length(type(fragment(\"array_sql\"), {:array, :integer}))"
        ] do
      assert ":precision" in labels.("round(" <> first <> ", ref(:")
      assert ":day" in labels.("ago(" <> first <> ", :")
    end

    for first <- [
          "string_downcase(title)",
          "call(:string_downcase, title)",
          "title |> string_downcase()",
          "detail.string_downcase(label)",
          "title_value(mode: :standard)",
          "type(fragment(\"text_sql\"), :string)"
        ] do
      refute ":precision" in labels.("round(" <> first <> ", ref(:")
      refute ":day" in labels.("ago(" <> first <> ", :")
    end

    refute "trim?" in labels.("string_split(string_length(title), \" \", ")

    assert ":weight" in labels.("exists(detail, round(parent(string_length(title)), ref(:")
    refute ":weight" in labels.("exists(detail, round(parent(string_downcase(title)), ref(:")

    assert ":precision" in labels.("round(fragment(\"unknown_type\"), ref(:")
    assert ":day" in labels.("ago(fragment(\"unknown_type\"), :")
  end

  test "expression signatures use action, calculation, and generated lookup argument types" do
    root = """
    spark 1
    resource Example.ArgumentTypes do
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :slug, :string
        attribute :version, :integer
      end
    """

    for {declaration, allowed?} <- [
          {"actions do\n    read :by_slug do\n      get_by [:slug]\n      filter ", false},
          {"actions do\n    read :by_version do\n      get_by [:version]\n      filter ", true},
          {"actions do\n    read :filtered do\n      argument :count, :string\n      filter ",
           false},
          {"actions do\n    read :filtered do\n      argument :count, :integer\n      filter ",
           true},
          {"calculations do\n    calculate :date, :utc_datetime, ", false}
        ] do
      argument =
        cond do
          declaration =~ "by_slug" -> "arg(:slug)"
          declaration =~ "by_version" -> "arg.version"
          true -> "arg(\"count\")"
        end

      prefix = root <> "  " <> declaration <> "expr(ago(" <> argument <> ", :"

      suffix =
        if declaration =~ "calculate",
          do: "day)) do\n      argument :count, :string\n    end\n  end\nend\n",
          else: "day) > now())\n    end\n  end\nend\n"

      document = prefix <> suffix

      labels =
        Completion.items(prefix, [], %{}, fn -> [] end, {document, byte_size(prefix)})
        |> Enum.map(& &1.label)

      assert ":day" in labels == allowed?, declaration
    end
  end

  test "expression arguments are typed in each effective change or pipeline caller" do
    source = """
    spark 1
    resource Example.ArgumentCallers do
      storage ets

      attributes do
        uuid_primary_key :id
        attribute :points, :integer
        attribute :precision, :integer
      end

      SECTION

      actions do
        create :publish do
          argument :scale, :integer
          INVOCATION
        end
        update :edit do
          argument :scale, OTHER_TYPE
          INVOCATION
        end
      end
    end
    """

    change = "change set_attribute(:points, expr(round(arg(:scale), ref(:CURSORprecision))))"

    for section <- [:global, :pipeline] do
      {definition, invocation} =
        case section do
          :global ->
            {"changes do\n    " <> change <> "GUARD\n  end", ""}

          :pipeline ->
            {"pipelines do\n    pipeline :round do\n      " <> change <> "GUARD\n    end\n  end",
             "pipe_through :round"}
        end

      for {type, guard, expected?} <- [
            {":float", "", true},
            {":string", "", false},
            {":string", ", where: [action_is(:publish)]", true}
          ] do
        document =
          source
          |> String.replace("SECTION", definition)
          |> String.replace("INVOCATION", invocation)
          |> String.replace("OTHER_TYPE", type)
          |> String.replace("GUARD", guard)

        [prefix, suffix] = String.split(document, "CURSOR")

        labels =
          Completion.items(prefix, [], %{}, fn -> [] end, {prefix <> suffix, byte_size(prefix)})
          |> Enum.map(& &1.label)

        assert ":precision" in labels == expected?, inspect({section, type, guard})
      end
    end
  end

  test "expression functions complete declared keyword arguments" do
    prefix = """
    spark 1
    resource Example.Author do
      attributes do
        attribute :display_name, :string
        attribute :strip_spaces, :boolean
      end
    end
    resource Example.Post do
      attributes do
        attribute :title, :string
        attribute :strip, :boolean
      end
      relationships do
        belongs_to :author, Example.Author
      end
      calculations do
    """

    for call <- [
          ~s|string_split(title, " ", |,
          ~s|string_split(title, " ", [|,
          "title |> string_split(\" \", "
        ] do
      source = prefix <> "    calculate :words, {:array, :string}, expr(" <> call

      assert %{label: "trim?", insertText: "trim?: ", documentation: doc} =
               Enum.find(Completion.items(source), &(&1.label == "trim?"))

      assert doc =~ "trim empty strings"

      assert Completion.items(source <> "trim?: ") |> Enum.map(& &1.label) ==
               ["true", "false", "author", "strip"]

      assert Completion.items(source <> "trim?: author.") |> Enum.map(& &1.label) ==
               ["strip_spaces"]

      assert Completion.items(source <> "trim?: ref(:") |> Enum.map(& &1.label) == [":strip"]

      assert Completion.items(source <> "trim?: ref([:author], :") |> Enum.map(& &1.label) ==
               [":strip_spaces"]

      assert Completion.items(source <> "trim?: ref([:") |> Enum.map(& &1.label) ==
               [":author"]

      refute Enum.any?(Completion.items(source <> "trim?: true, "), &(&1.label == "trim?"))
    end

    source = prefix <> ~s|    calculate :matched, :boolean, expr(contains(title, |
    refute Enum.any?(Completion.items(source), &(&1.label == "trim?"))

    source = prefix <> "    calculate :size, :integer, expr(string_length(ref(:"
    assert Enum.map(Completion.items(source), & &1.label) == [":title"]

    actions = String.replace(prefix, "  calculations do", "  actions do")
    source = actions <> ~s|    read :matches do
      filter expr(exists(author, string_split(display_name, " ", trim?: parent(ref(:|
    assert Enum.map(Completion.items(source), & &1.label) == [":strip"]

    source = actions <> ~s|    update :split do
      change atomic_update(:title, expr(string_split(title, " ", trim?: atomic_ref(:|
    assert Enum.map(Completion.items(source), & &1.label) == [":strip"]
  end

  test "argument completion uses the surrounding expression type and declaration scope" do
    source = """
    spark 1
    resource Example.TypedArguments do
      attributes do
        attribute :title, :string
      end
      actions do
        read :find do
          argument :bool, :boolean
          argument :word, :string
          filter expr(string_split(title, " ", trim?: arg(:bool)) != [])
        end
      end
      calculations do
        calculate :words, {:array, :string}, expr(string_split(title, " ", trim?: arg(:keep))) do
          argument :keep, :boolean
          argument :ignore, :integer
        end
      end
    end
    """

    labels = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [source] end, source)
      |> Enum.map(& &1.label)
    end

    [action, _] = String.split(source, "arg(:bool)", parts: 2)
    assert labels.(action <> "arg(:") == ["bool"]
    assert labels.(action <> "arg.") == ["bool"]
    assert labels.(action <> ~s(arg(:")) == ["bool"]

    [calculation, _] = String.split(source, "arg(:keep)", parts: 2)
    assert labels.(calculation <> "arg(:") == ["keep"]

    [unconstrained, _] = String.split(source, "string_split(title,", parts: 2)
    assert labels.(unconstrained <> "arg(:") == ["bool", "word"]
  end

  test "expression arguments complete enums and constrained literals in direct and piped calls" do
    resource = """
    spark 1
    resource Example.ChoiceAudit do
      storage embedded
      attributes do
        attribute :title, :string
        attribute :views, :integer
        attribute :recorded_at, :utc_datetime_usec
      end
      calculations do
        calculate :result, :term, expr(
    """

    items = fn expression ->
      Completion.items(String.trim_trailing(resource) <> expression)
    end

    literals = fn expression ->
      Enum.sort(for %{kind: 12, label: label} <- items.(expression), do: label)
    end

    for expression <- [
          "string_length(title, ",
          "string_length(title, :",
          "title |> string_length(",
          "title |> string_length(:",
          "call(:string_length, title, :",
          "title |> call(:string_length, :"
        ] do
      assert literals.(expression) == [":bytes", ":codepoints", ":graphemes"]
    end

    assert literals.("string_length(views, :") == []
    assert literals.("views |> string_length(:") == []

    duration_units =
      Ash.Type.DurationName.values() |> Enum.map(&inspect/1) |> Enum.sort()

    assert literals.("datetime_add(recorded_at, 1, :") == duration_units
    assert literals.("recorded_at |> datetime_add(1, :") == duration_units

    assert Enum.any?(items.("recorded_at |> datetime_add("), &(&1.label == "views"))
    refute Enum.any?(items.("recorded_at |> datetime_add("), &(&1.label == "title"))
  end

  test "expression completion uses the types of portable literals" do
    prefix = """
    spark 1
    resource Example.TypedLiteralExpressions do
      storage embedded
      attributes do
        attribute :precision, :integer
        attribute :label, :string
      end
      calculations do
        calculate :result, :float, expr(
    """

    labels = fn expression ->
      prefix
      |> Kernel.<>(expression)
      |> Completion.items()
      |> Enum.map(& &1.label)
    end

    assert labels.(~s|round(decimal("1.2"), ref(:|) == [":precision"]
    assert labels.(~s/decimal("1.2") |> round(ref(:/) == [":precision"]

    for date <- [~s|date("2026-12-04")|, ~s|^date("2026-12-04")|, "~D[2026-12-04]"] do
      assert labels.("round(" <> date <> ", ref(:") == []
      assert labels.(date <> " |> round(ref(:") == []
    end
  end

  test "expression comparisons complete finite field values and omit selected membership values" do
    resource = """
    spark 1
    resource Example.ComparisonPost do
      storage embedded
      attributes do
        attribute :status, :atom, constraints: [one_of: [:draft, :published]]
        attribute :active, :boolean
        attribute :phase, Example.ComparisonPhase
        attribute :state, Example.ComparisonState
      end
      relationships do
        belongs_to :author, Example.ComparisonAuthor
      end
      calculations do
        calculate :result, :boolean, expr(
    """

    inventory = fn ->
      [
        """
        spark 1
        enum Example.ComparisonState values: [queued, "in progress", :"ready-to-send": [label: "Ready"]]
        new_type Example.ComparisonPhase do
          subtype_of :atom
          constraints [one_of: [:review, :copy_edit]]
        end
        resource Example.ComparisonAuthor do
          attributes do
            attribute :state, Example.ComparisonState
          end
        end
        """
      ]
    end

    items = fn suffix ->
      Completion.items(String.trim_trailing(resource) <> suffix, [], %{}, inventory)
    end

    literals = fn suffix ->
      Enum.sort(for %{label: label, kind: 12} <- items.(suffix), do: label)
    end

    assert literals.("status == :") == [":draft", ":published"]
    assert literals.("ref(:status) != :") == [":draft", ":published"]
    assert literals.("status in [:draft, :") == [":published"]
    assert literals.("active == ") == ["false", "true"]
    assert literals.("phase == :") == [":copy_edit", ":review"]
    assert literals.("state == ") == [~s("in progress"), ~s(:"ready-to-send"), ":queued"]
    assert literals.("author.state == :") == [~s(:"ready-to-send"), ":queued"]
    assert literals.("ref([:author], :state) == :") == [~s(:"ready-to-send"), ":queued"]
    assert literals.("exists(author, parent(status) == :") == [":draft", ":published"]

    for expression <- ["status == ", "status in ["] do
      assert Enum.any?(items.(expression), &(&1.label == "phase" and &1.kind == 5))
    end
  end

  test "structured filter values follow predicate and field visibility rules" do
    source = """
    spark 1
    resource Example.StructuredChoices do
      attributes do
        attribute :status, :atom, public?: true, constraints: [one_of: [:draft, :published]]
        attribute :secret, :boolean
        attribute :simple, :boolean, public?: true, filterable?: :simple_equality
      end
      relationships do
        belongs_to :author, Example.FilterAuthorChoices, public?: true
      end
      actions do
        read :search do
    """

    inventory = fn ->
      [
        """
        spark 1
        resource Example.FilterAuthorChoices do
          attributes do
            attribute :active, :boolean, public?: true
          end
        end
        """
      ]
    end

    literals = fn suffix ->
      items = Completion.items(source <> suffix, [], %{}, inventory)
      Enum.sort(for %{label: label, kind: 12} <- items, do: label)
    end

    assert literals.("filter [status: :") == [":draft", ":published"]
    assert literals.("filter status: [eq: :") == [":draft", ":published"]
    assert literals.("filter [status: [in: [:draft, :") == [":published"]
    assert literals.("filter [status: [is_nil: ") == []
    assert literals.("filter [simple: [eq: ") == ["false", "true"]
    assert literals.("filter [simple: [not_eq: ") == []
    assert literals.("filter [secret: ") == ["false", "true"]
    assert literals.("prepare build(filter_input: [secret: ") == []
    assert literals.("prepare build(filter_input: [or: [[author: [active: ") == ["false", "true"]
  end

  test "Reactor completion follows nested fragment attachments across files" do
    project = """
    spark 1
    fragment Example.Shared for reactor do
      input :title
      collect :payload do argument :title, input(:title) end
    end
    fragment Example.Nested for reactor do
      use_options fragments: [Example.Shared]
    end
    reactor Example.Child do
      use_options fragments: [Example.Nested]
      return :payload
    end
    """

    labels = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    root = "spark 1\nreactor Example.Workflow do\n  use_options fragments: [Example.Nested]\n  "
    assert labels.(root <> "return ") == [":payload"]
    assert labels.(root <> "collect :local do argument :value, input(:") == [":title"]

    fragment =
      "spark 1\nfragment Example.More for reactor do\n" <>
        "  use_options fragments: [Example.Nested]\n  "

    assert labels.(fragment <> "collect :local do argument :value, result(:") == [":payload"]
    assert labels.(fragment <> "compose :child, Example.Child do\n    argument :") == [":title"]
  end

  test "temporal relationship keys complete each configured period from source and fragments" do
    project = """
    spark 1
    resource Example.Contract do
      use_options fragments: [Example.ContractHistory]
      attributes do uuid_primary_key :id end
    end
    fragment Example.ContractHistory for resource do
      temporal do attribute :contract_period end
    end
    resource Example.Plain do
      attributes do uuid_primary_key :id end
    end
    """

    prefix = """
    spark 1
    resource Example.Snapshot do
      temporal do attribute :record_period end
      relationships do
    """

    labels = fn editing ->
      Completion.items(prefix <> editing, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("has_many :contracts, Example.Contract, temporal_keys: ") ==
             ["{:record_period, :contract_period}"]

    assert labels.("has_many :contracts, Example.Contract, temporal_keys: {:") == [
             ":record_period"
           ]

    assert labels.("has_many :contracts, Example.Contract do\n temporal_keys {:record_period, :") ==
             [":contract_period"]

    assert labels.("has_one :parent, Example.Plain, temporal_keys: {:record_period, ") == ["nil"]

    assert labels.("has_one :native, Ash.Test.Temporal.VersionedNote, temporal_keys: ") ==
             ["{:record_period, :valid_at}"]

    assert labels.("has_one :unknown, Example.Missing, temporal_keys: ") == []

    prefix_without_period = """
    spark 1
    resource Example.AfterCursor do
      relationships do
        has_many :contracts, Example.Contract, temporal_keys:
    """

    # A resource declaration after the cursor is still part of the active buffer.
    prefix_without_period = String.trim_trailing(prefix_without_period) <> " "

    document =
      prefix_without_period <>
        "\n  end\n  temporal do strategy :context end\nend\n"

    assert Completion.items(prefix_without_period, [], %{}, fn -> [project] end, document)
           |> Enum.map(& &1.label) == ["{:valid_at, :contract_period}"]
  end

  test "expression completion documents native functions in local and dotted scopes" do
    prefix = """
    spark 1
    resource Example.Post do
      attributes do attribute :title, :string end
      relationships do belongs_to :previous, __MODULE__ end
      calculations do
        calculate :visible, :boolean, expr(
    """

    for scope <- ["", "previous."] do
      functions =
        prefix
        |> Kernel.<>(scope)
        |> Completion.items()
        |> Map.new(&{&1.label, &1})

      assert %{kind: 3, documentation: contains_docs, detail: contains_signatures} =
               functions["contains"]

      assert contains_docs =~ "first string contains the second"
      assert contains_signatures =~ "contains(:string, :string)"
      assert contains_signatures =~ "contains(:ci_string, :ci_string)"
      assert %{detail: "now()", insertText: "now()"} = functions["now"]
      assert %{detail: "fragment(…)"} = functions["fragment"]
      assert %{detail: options} = functions["string_split"]
      assert options =~ "[trim?: :boolean"
    end
  end

  test "function hover resolves the inner call without changing typed keyword completion" do
    prefix = """
    spark 1
    resource Example.Words do
      attributes do
        attribute :title, :string
        attribute :trimmed?, :boolean
      end
      relationships do belongs_to :previous, __MODULE__ end
      calculations do
        calculate :words, {:array, :string}, expr(
    """

    keyword_value = prefix <> ~s|string_split(title, " ", trim?: |
    keyword_items = Completion.items(keyword_value)
    assert item_labels(keyword_items, 5) == ["previous", "trimmed?"]
    assert item_labels(keyword_items, 3) == []

    for receiver <- ["", "previous."] do
      assert [%{label: "contains", detail: signatures, documentation: docs}] =
               Completion.items(
                 keyword_value <> receiver <> "contains(",
                 [],
                 %{},
                 fn -> [] end,
                 nil,
                 fn -> %{} end,
                 [],
                 "contains"
               )

      assert signatures =~ "contains(:string, :string)"
      assert docs =~ "first string contains the second"
    end
  end

  test "dotted expression calls preserve the enclosing query parent" do
    prefix = """
    spark 1
    resource Example.Post do
      attributes do
        attribute :title, :string
        attribute :compact?, :boolean
      end
      relationships do belongs_to :author, Example.Author end
      actions do
        read :list do
          filter expr(
    """

    project = """
    spark 1
    resource Example.Author do
      attributes do
        attribute :title, :integer
        attribute :nickname, :string
        attribute :active?, :boolean
      end
      relationships do belongs_to :profile, Example.Profile end
    end
    resource Example.Profile do
      attributes do attribute :name, :string end
    end
    """

    fields = fn expression ->
      items = Completion.items(prefix <> expression, [], %{}, fn -> [project] end)
      for %{kind: 5, label: label} <- items, do: label
    end

    assert fields.("author.profile.contains(parent(ref(:") == []
    assert fields.("exists(author, profile.contains(parent(ref(:") == [":title"]
    assert fields.("exists(author, profile.contains(parent(ref(:title)), ref(:") == [":name"]
    assert fields.("exists(author, profile.contains(ref(:") == [":name"]

    split = ~s|exists(author, profile.string_split("text", " ", trim?: parent(ref(:|
    assert fields.(split) == [":compact?"]
  end

  test "an earlier field reference narrows later expression argument completion" do
    prefix = """
    spark 1
    alias Ash.Expr, as: E
    resource Example.Post do
      attributes do
        attribute :title, :string
        attribute :views, :integer
      end
      relationships do
        belongs_to :author, Example.Author
      end
      actions do
        read :list do
          filter expr(
    """

    project = """
    spark 1
    resource Example.Author do
      attributes do
        attribute :name, :string
        attribute :rating, :integer
      end
    end
    """

    fields = fn suffix ->
      items = Completion.items(prefix <> suffix, [], %{}, fn -> [project] end)
      for %{kind: 5, label: label} <- items, do: label
    end

    for bad_reference <- ["views", "ref(:views)", "^E.ref(:views)", "ref([:author], :rating)"] do
      assert fields.("contains(" <> bad_reference <> ", ref(:") == []
    end

    assert fields.("contains(ref([:author], :name), ref(:") == [":title"]
    assert fields.("contains(ref(:unknown), ref(:") == [":title"]
    assert fields.("exists(author, contains(parent(ref(:views)), ref(:") == []
    assert fields.("exists(author, contains(parent(ref(:title)), ref(:") == [":name"]

    [root, _actions] = String.split(prefix, "  actions do", parts: 2)
    update = root <> "  actions do\n    update :save do\n      change atomic_update(:title, expr("
    assert Completion.items(update <> "contains(atomic_ref(:views), ref(:") == []

    assert [%{label: ":title"}] =
             Completion.items(update <> "contains(atomic_ref(:title), ref(:")
  end

  test "atomic_set completes record-local fields for checked create expressions" do
    declaration = """
    spark 1
    resource Example.Post do
      alias Ash.Resource.Change.Builtins, as: Change
      use_options fragments: [#{inspect(CompiledAggregateTypes)}]

      attributes do
        attribute :points, :integer
        attribute :title, :string
      end

      relationships do
        has_many :children, Example.Child
        has_many :comments, Example.Child
      end

      aggregates do
        count :child_count, :children
        count :global_count, Example.Child
      end

      calculations do
        calculate :doubled, :integer, expr(points * 2)
      end
    """

    project = """
    spark 1
    resource Example.Child do
      attributes do attribute :score, :integer end
    end
    """

    prefix = fn type ->
      declaration <>
        "  actions do\n    #{type} :save do\n      change Change.atomic_set(:points, expr("
    end

    labels = fn type, suffix ->
      Completion.items(prefix.(type) <> suffix, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    for label <- ["points", "title", "doubled", "global_count"] do
      assert label in labels.("create", "")
    end

    for label <- ["children", "child_count", "fragment_count", "fragment_visible"] do
      refute label in labels.("create", "")
      assert label in labels.("update", "")
    end

    assert labels.("create", "children.") == []
    assert "score" in labels.("update", "children.")
    refute "children" in labels.("create", "exists(")
    assert "Example.Child" in labels.("create", "exists(")
    assert "children" in labels.("update", "exists(")
    assert labels.("create", "ref(:") == [":doubled", ":global_count", ":points", ":title"]
    assert labels.("create", "atomic_ref(:") == [":points", ":title"]
    refute ":child_count" in labels.("create", "is_nil(ref(:")
    assert ":child_count" in labels.("update", "is_nil(ref(:")

    partial = prefix.("create") <> "ref(:"
    document = partial <> "points)), cast_atomic?: false)\n    end\n  end\nend\n"
    cursor_end = byte_size(partial) + byte_size("points")

    unrestricted =
      Completion.items(partial, [], %{}, fn -> [project] end, {document, cursor_end})
      |> Enum.map(& &1.label)

    assert ":child_count" in unrestricted

    partial = prefix.("create")
    document = partial <> "(points + 1)), cast_atomic?: false)\n    end\n  end\nend\n"

    unrestricted =
      Completion.items(partial, [], %{}, fn -> [project] end, {document, byte_size(partial)})
      |> Enum.map(& &1.label)

    assert "children" in unrestricted

    for {guarded, allows_related?} <- [
          {"), where: [action_is(:edit)]", true},
          {") do\n        where [action_is(:edit)]\n      end", true},
          {"), where: [action_is(:save)]", false},
          {"), where: [any([action_is(:edit), present(:points)])]", false},
          {"), where: [all([action_is(:edit), present(:points)])]", true}
        ] do
      document =
        partial <>
          "points)" <> guarded <> "\n    end\n    update :edit\n  end\nend\n"

      suggestions =
        Completion.items(partial, [], %{}, fn -> [project] end, {document, byte_size(partial)})
        |> Enum.map(& &1.label)

      assert "children" in suggestions == allows_related?
    end
  end

  test "atomic_set pipeline completion follows its effective callers" do
    fragment = """
    spark 1
    fragment Example.InsertSteps for resource do
      attributes do
        attribute :points, :integer
      end

      relationships do
        belongs_to :parent, Example.Parent
      end

      aggregates do
        first :parent_points, :parent, :points
      end

      pipelines do
        pipeline :set_points do
          change atomic_set(:points, expr(CURSORpoints + 1))
        end
      end
    end
    """

    consumers = """
    spark 1
    resource Example.Parent do
      attributes do attribute :points, :integer end
    end

    fragment Example.Replacement for resource do
      pipelines do
        pipeline :set_points do
          change set_attribute(:points, 1)
        end
      end
    end

    resource Example.Writer do
      use_options fragments: [Example.InsertSteps]
      actions do
        create :insert do pipe_through :set_points end
        read :lookup do pipe_through :set_points end
      end
    end

    resource Example.Editor do
      use_options fragments: [Example.InsertSteps, Example.Replacement]
      actions do
        update :edit do pipe_through :set_points end
      end
    end
    """

    labels = fn source, project ->
      [prefix, suffix] = String.split(source, "CURSOR")
      document = prefix <> suffix

      Completion.items(prefix, [], %{}, fn -> [project] end, document)
      |> Enum.map(& &1.label)
    end

    create_only = labels.(fragment, consumers)
    assert "points" in create_only
    assert "parent_id" in create_only
    refute "parent" in create_only
    refute "parent_points" in create_only

    [prefix, _suffix] = String.split(fragment, "CURSOR")

    partial =
      Completion.items(prefix, [], %{}, fn -> [consumers] end)
      |> Enum.map(& &1.label)

    assert "points" in partial
    refute "parent" in partial

    uncertain =
      String.replace(
        consumers,
        "[Example.InsertSteps]",
        "[Example.InsertSteps, Example.MissingFragment]"
      )

    assert "parent" in labels.(fragment, uncertain)

    shared =
      String.replace(
        consumers,
        "[Example.InsertSteps, Example.Replacement]",
        "[Example.InsertSteps]"
      )

    assert "parent" in labels.(fragment, shared)
    assert "parent_points" in labels.(fragment, shared)

    guarded =
      String.replace(
        fragment,
        "expr(CURSORpoints + 1))",
        "expr(CURSORpoints + 1)) do where [action_is(:insert)] end"
      )

    refute "parent" in labels.(guarded, shared)

    unchecked = String.replace(fragment, "+ 1))", "+ 1), cast_atomic?: false)")
    assert "parent" in labels.(unchecked, consumers)

    local =
      String.replace(
        fragment,
        "fragment Example.InsertSteps for resource",
        "resource Example.Local"
      )

    local =
      String.replace_suffix(local, "end\n", """
        actions do
          create :insert do pipe_through :set_points end
        end
      end
      """)

    refute "parent" in labels.(local, consumers)
    assert "parent" in labels.(fragment, "")
  end

  test "resource-wide change expressions follow on options and action guards" do
    source = """
    spark 1
    resource Example.Post do
      attributes do
        attribute :points, :integer
      end

      relationships do
        belongs_to :parent, Example.Post
      end

      aggregates do
        first :parent_points, :parent, :points
      end

      changes do
        change atomic_set(:points, expr(CURSORpoints + 1)), on: [:create]
      end

      actions do
        create :insert do
          argument :delta, :integer
          argument :insert_only, :integer
        end
        create :publish do
          argument :delta, :integer
        end
        update :edit do
          argument :revision, :integer
        end
      end
    end
    """

    labels = fn source, head ->
      [prefix, suffix] = String.split(source, "CURSOR")

      suffix =
        if head == "arg(:", do: String.replace_prefix(suffix, "points", "delta)"), else: suffix

      prefix = prefix <> head
      document = prefix <> suffix

      Completion.items(prefix, [], %{}, fn -> [] end, {document, byte_size(prefix)})
      |> Enum.map(& &1.label)
    end

    assert "points" in labels.(source, "")
    refute "parent" in labels.(source, "")
    refute "parent_points" in labels.(source, "")
    assert "delta" in labels.(source, "arg(:")
    refute "insert_only" in labels.(source, "arg(:")
    refute "revision" in labels.(source, "arg(:")

    mixed = String.replace(source, ", on: [:create]", "")
    assert "parent" in labels.(mixed, "")
    assert labels.(mixed, "arg(:") == []

    guarded = String.replace(source, "on: [:create]", "where: [action_is(:insert)]")
    refute "parent" in labels.(guarded, "")
    assert labels.(guarded, "arg(:") == ["delta", "insert_only"]

    unchecked = String.replace(source, "+ 1))", "+ 1), cast_atomic?: false)")
    assert "parent" in labels.(unchecked, "")
    assert "delta" in labels.(unchecked, "arg(:")
  end

  test "aggregate completion uses the built-in and related result types" do
    resource = """
    spark 1
    resource Example.Post do
      use_options fragments: [#{inspect(CompiledAggregateTypes)}]
      relationships do has_many :comments, Example.Comment end
      aggregates do
        count :tally, :comments
        exists :published, :comments
        first :visible, :comments, :visible
        first :headline, :comments, :headline
        first :global, Example.Comment, :visible
        first :reviewed, :comments, :has_editor
        list :headlines, :comments, :headline
        list :flags, :comments, :visible
      end
    """

    project = """
    spark 1
    resource Example.Comment do
      attributes do
        attribute :visible, :boolean
        attribute :headline, :string
      end
      relationships do belongs_to :editor, Example.Editor end
      aggregates do exists :has_editor, :editor end
    end
    """

    options = ~s|string_split("text", " ", trim?: |
    expr = "  calculations do\n    calculate :value, :term, expr("

    label = fn suffix ->
      for %{kind: 5, label: label} <-
            Completion.items(resource <> suffix, [], %{}, fn -> [project] end),
          do: label
    end

    assert label.(expr <> options <> "ref(:") ==
             [":fragment_visible", ":global", ":published", ":reviewed", ":visible"]

    assert label.(expr <> "string_join(ref(:") == [":headlines"]

    lookup = """
      actions do
        read :lookup do
          get_by [:tally, :visible, :headline]
          filter expr(#{options}arg(:
    """

    prefix = resource <> String.trim_trailing(lookup)
    assert [%{label: "visible"}] = Completion.items(prefix, [], %{}, fn -> [project] end)
  end

  test "expression completion includes generated belongs_to fields and their types" do
    resource = """
    spark 1
    fragment Example.ManualField for resource do
      attributes do attribute :manual_key, :string end
    end
    fragment Example.ForeignKeys for resource do
      relationships do
        belongs_to :linked, Example.Flags, source_attribute: :linked_flag, attribute_type: :boolean
        belongs_to :manual, Example.Author, source_attribute: :manual_key, attribute_type: :boolean
      end
    end
    resource Example.Entry do
      use_options fragments: [Example.ManualField, Example.ForeignKeys, #{inspect(CompiledForeignKey)}]
      attributes do
        uuid_primary_key :id
      end
      relationships do
        belongs_to :author, Example.Author
        belongs_to :skipped, Example.Author, define_attribute?: false
      end
    """

    labels = fn suffix ->
      for %{kind: 5, label: label} <- Completion.items(resource <> suffix), do: label
    end

    expression = "  calculations do\n    calculate :value, :term, expr("
    assert "author_id" in labels.(expression)
    assert ":author_id" in labels.(expression <> "ref(:")
    refute ":skipped_id" in labels.(expression <> "ref(:")

    option = ~s|string_split("label", " ", trim?: |
    assert labels.(expression <> option <> "ref(:") == [":linked_flag", ":saved_flag"]

    lookup = """
      actions do
        read :lookup do
          get_by [:linked_flag, :saved_flag, :manual_key]
          filter expr(#{option}arg(:
    """

    assert Enum.map(Completion.items(resource <> String.trim_trailing(lookup)), & &1.label) == [
             "linked_flag",
             "saved_flag"
           ]
  end

  test "temporal fields generated by Ash use their native types in completion" do
    resource = """
    spark 1
    resource Example.Event do
      temporal do
        recorded_at :written_at
      end
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
    """

    calculation = resource <> "  calculations do\n    calculate :flag, :boolean, expr("

    labels = fn prefix ->
      for %{kind: 5, label: label} <- Completion.items(prefix), do: label
    end

    assert labels.(calculation <> "range_overlaps(") == ["valid_at"]
    assert ":written_at" in labels.(calculation <> "ref(:")
    assert ":valid_at" in labels.(calculation <> "ref(:")

    accepted = labels.(resource <> "  actions do\n    create :new do\n      accept [:")
    assert ":title" in accepted
    refute ":valid_at" in accepted
    refute ":written_at" in accepted
  end

  test "temporal field completion merges options from attached fragments" do
    project = """
    spark 1
    fragment Example.History for resource do
      temporal do
        recorded_at :written_at
      end
    end
    """

    resource = """
    spark 1
    resource Example.Event do
      use_options fragments: [Example.History]
      temporal do
        attribute :event_period
      end
      attributes do
        attribute :written_at, :string
      end
      calculations do
    """

    labels = fn expression ->
      Completion.items(
        resource <> "calculate :result, :boolean, expr(" <> expression,
        [],
        %{},
        fn ->
          [project]
        end
      )
      |> Enum.flat_map(fn
        %{kind: 5, label: label} -> [label]
        _ -> []
      end)
    end

    assert labels.("range_overlaps(") == ["event_period"]
    assert "written_at" in labels.("string_split(")
    refute ":valid_at" in labels.("ref(:")
  end

  test "generated get_by arguments complete using the types of their lookup fields" do
    source = """
    spark 1
    fragment Example.LookupFields for resource do
      attributes do
        attribute :flag, :boolean
      end
    end

    resource Example.LookupTypes do
      use_options fragments: [Example.LookupFields]
      attributes do
        uuid_primary_key :id
        attribute :slug, :string
      end
      calculations do
        calculate :enabled, :boolean, expr(flag)
      end
      actions do
        read :lookup do
          get_by [:slug, :flag, :enabled]
          filter expr(string_split(slug, " ", trim?: arg(:flag)) != [])
        end
      end
    end
    """

    [prefix, _] = String.split(source, "arg(:flag)", parts: 2)

    assert Enum.map(
             Completion.items(prefix <> "arg(:", [], %{}, fn -> [source] end, source),
             & &1.label
           ) ==
             ["enabled", "flag"]
  end

  test "pipeline argument completion checks generated lookup types for every consumer" do
    source = """
    spark 1
    fragment Example.LookupPipeline for resource do
      pipelines do
        pipeline :lookup do
          prepare build(filter: expr(string_split(slug, " ", trim?: arg(:mixed)) != []))
        end
      end
      actions do
        read :lookup do
          get_by [:slug, :shared, :mixed]
          pipe_through :lookup
        end
      end
    end

    resource Example.LookupFirst do
      use_options fragments: [Example.LookupPipeline]
      attributes do
        attribute :slug, :string
        attribute :shared, :boolean
        attribute :mixed, :boolean
      end
    end

    resource Example.LookupSecond do
      use_options fragments: [Example.LookupPipeline]
      attributes do
        attribute :slug, :string
        attribute :shared, :boolean
        attribute :mixed, :string
      end
    end
    """

    [prefix, _] = String.split(source, "arg(:mixed)", parts: 2)

    assert Enum.map(
             Completion.items(prefix <> "arg(:", [], %{}, fn -> [source] end, source),
             & &1.label
           ) ==
             ["shared"]
  end

  test "read lookup fields and generated arguments complete in their native scopes" do
    prefix = """
    spark 1
    resource Example.Lookup do
      storage embedded
      attributes do
        uuid_primary_key :id
        attribute :slug, :string, filterable?: :simple_equality
        attribute :locale, :string
        attribute :internal, :string, filterable?: false
      end
      calculations do
        calculate :lower_slug, :string, expr(string_downcase(slug))
      end
      relationships do
        belongs_to :author, Example.Author, define_attribute?: false
      end
      actions do
        read :all
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix) |> Enum.map(& &1.label) |> Enum.sort()
    end

    for suffix <- ["read :lookup do\nget_by :", "read :lookup, get_by: :"] do
      assert labels.(suffix) == ~w(:id :locale :lower_slug :slug)
    end

    for suffix <- ["read :lookup do\nget_by [:slug, :", "read :lookup, get_by: [:slug, :"] do
      assert labels.(suffix) == ~w(:id :locale :lower_slug)
    end

    assert labels.("read :lookup do\nget_by [:slug, :locale]\nfilter expr(arg(:") ==
             ~w(locale slug)

    assert labels.("read :lookup, get_by: :slug do\nfilter expr(arg(:") == ["slug"]

    project = fn ->
      [prefix <> "read :lookup, get_by: :slug\n  end\nend"]
    end

    interface = """
    spark 1
    domain Example.Lookups do
      resources do
        resource Example.Lookup do
          define :lookup, args: [
    """

    assert Enum.map(Completion.items(interface, [], %{}, project), & &1.label) == [":slug"]

    aggregate = """
    spark 1
    resource Example.Post do
      storage embedded
      aggregates do
        count :lookup_count, Example.Lookup, read_action: :
    """

    labels =
      Enum.map(
        Completion.items(aggregate |> String.trim_trailing(), [], %{}, project),
        & &1.label
      )

    assert ":all" in labels
    refute ":lookup" in labels
  end

  test "multitenancy attribute completion uses resource and fragment attributes" do
    prefix = """
    spark 1
    resource Example.TenantPost do
      use_options fragments: [Example.TenantFields]
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do calculate :summary, :string, expr(title) end
      multitenancy do
        strategy :attribute
    """

    fragment = """
    spark 1
    fragment Example.TenantFields for resource do
      attributes do attribute :organization_id, :integer end
    end
    """

    for spelling <- ["    attribute ", "    attribute :"] do
      assert Completion.items(prefix <> spelling, [], %{}, fn -> [fragment] end)
             |> Enum.map(& &1.label) == [":id", ":organization_id", ":title"]
    end
  end

  test "action input completions use defaults, accepted attributes, and upsert field tuples" do
    prefix = """
    spark 1
    resource Example.Post do
      use_options fragments: [Example.Inputs]
      attributes do
        attribute :title, :string
        attribute :body, :string, public?: true
        attribute :slug, :string, public?: true, writable?: false
      end
      actions do
    """

    project =
      prefix <>
        """
            create :publish do
              accept [:title]
            end
            update :revise
          end
        end
        fragment Example.Inputs for resource do
          actions do
            default_accept :*
          end
        end
        """

    items = fn editing ->
      Completion.items(prefix <> editing, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert items.("    default_accept [:") == [":body", ":title"]
    assert items.("    defaults [:read, create: [:body, :") == [":title"]
    refute ":body" in items.("    defaults [:read, :")
    assert items.("    create :publish do\n      require_attributes [:") == [":title"]
    assert items.("    update :revise, allow_nil_input: [:") == [":body"]

    assert items.("    create :publish do\n      upsert_fields {:replace, [:title, :") ==
             [":body", ":slug"]

    assert items.("    create :publish, upsert_fields: {:replace_all_except, [:body, ") ==
             [":slug", ":title"]
  end

  test "completes attribute lists in action options and identity keys" do
    prefix = """
    spark 1
    resource Example.Post do
        use_options fragments: [Example.Fields]
    """

    source =
      prefix <>
        """
            attributes do
                attribute :title, :string
                attribute :slug, :string, writable?: false
                timestamps()
            end
            relationships do
                belongs_to :author, Example.Author
                belongs_to :editor, Example.Author, source_attribute: :last_editor, attribute_writable?: true
                belongs_to :owner, Example.Author, define_attribute?: false
            end
            calculations do calculate :display, :string, expr(title) end
        end

        fragment Example.Fields for resource do
            attributes do attribute :status, :string end
            identities do identity :by_status, :status end
        end
        """

    candidates = fn suffix ->
      prefix
      |> Kernel.<>(suffix)
      |> Completion.items([], %{}, fn -> [source] end)
      |> Enum.map(& &1.label)
    end

    assert candidates.("actions do\n    create :publish do\n      accept [:title, ") ==
             [":author_id", ":last_editor", ":status"]

    assert candidates.("actions do\n    create :publish, accept: [") ==
             [":author_id", ":last_editor", ":status", ":title"]

    assert candidates.("actions do\n    create :publish, accept: [:title, ") ==
             [":author_id", ":last_editor", ":status"]

    assert ":display" in candidates.("identities do\n    identity :unique, ")
    assert ":title" in candidates.("identities do\n    identity :unique, [")

    assert candidates.("identities do\n    identity :unique, [:title, ") ==
             [
               ":author_id",
               ":display",
               ":inserted_at",
               ":last_editor",
               ":slug",
               ":status",
               ":updated_at"
             ]

    assert candidates.("actions do\n    create :save do\n      upsert_identity ") == [
             ":by_status"
           ]

    assert candidates.("actions do\n    create :save, upsert_identity: :") == [":by_status"]

    assert candidates.("actions do\n    create :publish do\n      change custom(:tag, names: [") ==
             []
  end

  test "relationship keys complete from the source, destination, or join resource" do
    prefix = """
    spark 1
    alias Example.Links.PostTag, as: Link
    resource Example.Post do
      attributes do uuid_primary_key :post_key end
      relationships do
        has_many :tag_links, Link, destination_attribute: :post_id
    """

    project = """
    spark 1
    resource Example.Tag do
      attributes do uuid_primary_key :tag_key end
      calculations do calculate :label, :string, expr("tag") end
    end
    resource Example.Links.PostTag do
      relationships do belongs_to :post, Example.Post end
      attributes do attribute :tag_reference, :uuid end
    end
    """

    labels = fn suffix, rest ->
      source = prefix <> suffix
      document = source <> rest

      source
      |> Completion.items([], %{}, fn -> [project] end, document)
      |> Enum.map(& &1.label)
    end

    assert labels.("    has_one :tag, Example.Tag, source_attribute: :", "post_key\n  end\nend") ==
             [":post_key"]

    assert labels.("    belongs_to :tag, Example.Tag, source_attribute: :", "") ==
             [":post_key"]

    assert labels.(
             "    has_many :tags, Example.Tag do\n      destination_attribute ",
             "\n    end\n  end\nend"
           ) ==
             [":tag_key"]

    assert labels.(
             "    many_to_many :tags, Example.Tag do\n      source_attribute_on_join_resource :",
             "post_id\n      through Link\n    end\n  end\nend"
           ) == [":post_id", ":tag_reference"]

    assert labels.(
             "    many_to_many :tags, Example.Tag, join_relationship: :tag_links, destination_attribute_on_join_resource: ",
             ":tag_reference\n  end\nend"
           ) == [":post_id", ":tag_reference"]

    assert labels.("    has_many :tags, Unknown.Tag, destination_attribute: :", "\n  end\nend") ==
             []
  end

  test "relationship read actions and arguments complete from the destination" do
    project = """
    spark 1
    resource Example.Comment do
      use_options fragments: [Example.CommentReads]
      actions do
        create :save
        read :all do
          primary? true
          argument :default_limit, :integer
        end
      end
    end
    fragment Example.CommentReads for resource do
      actions do
        read :recent do
          argument :min_priority, :integer, allow_nil?: false
          argument :tag, :string
          argument :private_input, :integer, public?: false
        end
      end
    end
    """

    prefix = """
    spark 1
    alias Example.Comment, as: Comment
    resource Example.Post do
      actions do read :local end
      relationships do
    """

    labels = fn current, following ->
      cursor = prefix <> current
      document = cursor <> following <> "\n  end\nend"

      Completion.items(cursor, [], %{}, fn -> [project] end, document)
      |> Enum.map(& &1.label)
    end

    assert labels.("    has_many :comments, Comment, read_action: :", "recent") == [
             ":all",
             ":recent"
           ]

    assert labels.("    has_many :comments, Comment do\n      read_action ", ":recent\n    end") ==
             [":all", ":recent"]

    assert labels.(
             "    has_many :comments, Comment, read_action: :recent, read_action_arguments: %{",
             "}"
           ) == ["min_priority", "tag"]

    assert labels.(
             "    has_many :comments, Comment do\n      read_action_arguments %{min_priority: 3, ",
             "}\n      read_action :recent\n    end"
           ) == ["tag"]

    assert labels.("    has_many :comments, Comment, read_action_arguments: %{", "}") ==
             ["default_limit"]

    nested = """
        has_many :comments, Comment, read_action: :recent
        has_many :forwarded, Comment, through: [:comments]
    """

    assert labels.(
             nested <>
               "    has_many :visible, Comment, through: [:forwarded], read_action_arguments: %{",
             "}"
           ) == ["min_priority", "tag"]

    implicit = """
        has_many :comments, Comment
        has_many :forwarded, Comment, through: [:comments]
    """

    assert labels.(
             implicit <>
               "    has_many :visible, Comment, through: [:forwarded], read_action_arguments: %{",
             "}"
           ) == ["default_limit"]
  end

  defmodule CompiledRelationshipReadValues do
    use Spark.Dsl.Fragment, of: Ash.Resource

    actions do
      read :compiled_view do
        argument :mode, :atom, constraints: [one_of: [:compact, :full]]
      end
    end
  end

  test "relationship read argument values follow the selected action and destination types" do
    project = """
    spark 1
    enum Example.State values: [:draft, :published]
    resource Example.Comment do
      use_options fragments: [Example.CommentReads, #{inspect(CompiledRelationshipReadValues)}]
      attributes do attribute :active?, :boolean end
      actions do
        read :all do
          primary? true
          argument :enabled?, :boolean
        end
        read :by_activity do get_by [:active?] end
      end
    end
    fragment Example.CommentReads for resource do
      actions do
        read :recent do
          argument :state, Example.State
          argument :labels, {:array, :atom}, constraints: [items: [one_of: [:top, :pinned]]]
          argument :enabled?, :boolean, public?: false
        end
      end
    end
    """

    prefix = """
    spark 1
    alias Example.Comment, as: Comment
    resource Example.Post do
      relationships do
    """

    values = fn source, suffix ->
      cursor = prefix <> source
      document = cursor <> suffix <> "\n  end\nend"

      Completion.items(cursor, [], %{}, fn -> [project] end, document)
      |> Enum.map(& &1.label)
    end

    inline = "    has_many :comments, Comment, "
    block = "    has_many :comments, Comment do\n      "

    assert values.(inline <> "read_action: :recent, read_action_arguments: %{state: :", "draft}") ==
             [":draft", ":published"]

    assert values.(
             block <> "read_action_arguments %{labels: [:",
             "top]}\n      read_action :recent\n    end"
           ) == [":top", ":pinned"]

    assert values.(inline <> "read_action_arguments: %{enabled?: ", "false}") ==
             ["true", "false"]

    assert values.(
             inline <> "read_action: :recent, read_action_arguments: %{enabled?: ",
             "false}"
           ) ==
             []

    assert values.(
             inline <> "read_action: :by_activity, read_action_arguments: %{:active? => ",
             "false}"
           ) ==
             ["true", "false"]

    assert values.(
             inline <> "read_action: :compiled_view, read_action_arguments: %{mode: :",
             "compact}"
           ) ==
             [":compact", ":full"]
  end

  test "listener mappings complete action inputs and signal fields in separate slots" do
    prefix = """
    spark 1
    resource Example.Article do
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :hidden, :string
      end
      actions do
        read :by_title do argument :search, :string end
        update :store do
          accept [:title]
          argument :tag, :string
        end
      end
      signals_in do
        from Example.Events do
    """

    project = """
    spark 1
    signals Example.Events do
      use_options fragments: [Example.RenameEvents]
    end
    fragment Example.RenameEvents for signals do
      signals do
        signal :renamed do
          argument :new_title, :string
          argument :tag, :string
        end
      end
    end
    """

    listen = prefix <> "      on :renamed, :handle_rename, action: :store, read_action: :by_title"

    items = fn suffix -> Completion.items(listen <> suffix, [], %{}, fn -> [project] end) end
    labels = fn suffix -> Enum.map(items.(suffix), & &1.label) end

    assert labels.(", inputs: [") == ["tag", "title", ":tag"]
    assert labels.(", inputs: [:") == [":tag"]
    assert labels.(", inputs: [:tag, ") == ["title"]
    assert labels.(", inputs: [title: :") == [":new_title", ":signal_id", ":tag"]
    assert labels.(", inputs: [{:") == [":tag", ":title"]
    assert labels.(", inputs: [{:tag, :tag}, {:") == [":title"]
    assert labels.(", inputs: [{:title, :") == [":new_title", ":signal_id", ":tag"]
    assert labels.(", args: [{:search, :") == [":new_title", ":signal_id", ":tag"]
    assert labels.(", get_by: [{:title, :") == [":new_title", ":signal_id", ":tag"]
    assert labels.(", args: [") == ["search"]
    assert labels.(", args: [search: ") == [":new_title", ":signal_id", ":tag"]
    assert labels.(", get_by: [") == ["hidden", "id", "title"]
    assert labels.(", get_by: [title: :") == [":new_title", ":signal_id", ":tag"]

    default_actions =
      String.replace(
        prefix,
        "    read :by_title",
        "    defaults [create: [:title]]\n    read :by_title"
      )

    default_listener = default_actions <> "      on :renamed, :create, inputs: ["
    assert [%{label: "title"}] = Completion.items(default_listener, [], %{}, fn -> [project] end)

    before_override = prefix <> "      on :renamed, :handle_rename, inputs: ["
    document = before_override <> "title: :new_title], action: :store\n    end\n  end\nend"

    assert ["tag", "title", ":tag"] ==
             before_override
             |> Completion.items([], %{}, fn -> [project] end, document)
             |> Enum.map(& &1.label)
  end

  test "a shared signal listener fragment completes keys that work in all consuming resources" do
    prefix = """
    spark 1
    fragment Example.Listener for resource do
      signals_in do
        from Example.Events do
    """

    bridge = """
    spark 1
    fragment Example.Bridge for resource do
      use_options fragments: [Example.Listener]
    end
    """

    consumer = fn name, fragment, extra ->
      """
      spark 1
      resource Example.#{name} do
        storage ets
        use_options fragments: [Example.#{fragment}]
        attributes do
          uuid_primary_key :id
          attribute :title, :string, public?: true
          attribute :#{extra}, :string, public?: true
        end
        actions do
          read :alternative do argument :alternate, :string end
          read :lookup do
            primary? true
            argument :query, :string
            argument :#{extra}, :string
          end
          update :store do accept [:title, :#{extra}] end
          create :create do accept [:title] end
        end
      end
      """
    end

    project = [
      bridge,
      consumer.("First", "Listener", "subtitle"),
      consumer.("Second", "Bridge", "summary")
    ]

    labels = fn declaration ->
      Completion.items(prefix <> "      on :edited, " <> declaration, [], %{}, fn -> project end)
      |> Enum.map(& &1.label)
    end

    assert labels.(":store, inputs: [") == ["title"]
    assert labels.(":store, args: [") == ["query"]
    assert labels.(":store, get_by: [") == ["id", "title"]
    assert labels.(":store do\n        read_action :alternative\n        args [") == ["alternate"]
    assert labels.(":create, inputs: [") == ["title"]
    assert labels.(":create, args: [") == []
    assert labels.(":create, get_by: [") == []
  end

  test "listener action completion distinguishes targets from lookup actions across fragments" do
    prefix = """
    spark 1
    fragment Example.Handlers for resource do
      signals_in do
        from Example.Events do
    """

    project = """
    spark 1
    resource Example.Log do
      storage ets
      use_options fragments: [Example.Handlers, Example.LogActions]
      actions do
        defaults [:destroy]
        create :record
        read :by_title
      end
    end
    fragment Example.LogActions for resource do
      actions do
        action :notify do
          argument :event, :term
          argument :events, {:array, :term}
        end
        update :store
      end
    end
    """

    labels = fn declaration, document ->
      Completion.items(prefix <> declaration, [], %{}, fn -> [project] end, document)
      |> Enum.map(& &1.label)
    end

    targets = [":destroy", ":notify", ":record", ":store"]
    assert labels.("      on :edited, :handle, action: :", nil) == targets
    assert labels.("      on :edited, :handle do\n        action ", nil) == targets
    assert labels.("      on :edited, :store, read_action: :", nil) == [":by_title"]
    assert labels.("      on :edited, :record, read_action: :", nil) == []
    assert labels.("      on :edited, :notify, read_action: :", nil) == []
    assert labels.("      on :edited, :notify, argument: :", nil) == [":event", ":events"]

    assert labels.("      on :edited, :handle, action: :notify, batch?: true, argument: :", nil) ==
             [":events"]

    assert labels.("      on :edited, :record, argument: :", nil) == []
    assert labels.("      on :edited, :destroy do\n        read_action ", nil) == [":by_title"]

    before_target = "      on :edited, :record, read_action: :"
    document = prefix <> before_target <> "by_title, action: :store\n    end\n  end\nend"
    assert labels.(before_target, document) == [":by_title"]

    before_batch = "      on :edited, :notify do\n        argument :"

    document =
      prefix <> before_batch <> "events\n        batch? true\n      end\n    end\n  end\nend"

    assert labels.(before_batch, document) == [":events"]

    assert labels.("      on :edited, :notify, ", nil) ==
             ["action", "argument", "batch?", "delivery", "description"]

    assert labels.("      on :edited, :record do\n        ", nil) ==
             ["action", "delivery", "description", "inputs"]

    assert labels.("      on :edited, :handler, action: :store, ", nil) ==
             ["args", "delivery", "description", "get_by", "inputs", "read_action"]

    keyword_list = "      on :edited, :destroy, ["

    assert labels.(keyword_list, nil) ==
             ["action", "args", "delivery", "description", "get_by", "inputs", "read_action"]

    assert labels.("      on :edited, :unknown, ", nil) ==
             [
               "action",
               "args",
               "argument",
               "batch?",
               "delivery",
               "description",
               "get_by",
               "inputs",
               "read_action"
             ]

    before_target = "      on :edited, :record do\n        "
    document = prefix <> before_target <> "action :notify\n      end\n    end\n  end\nend"

    assert labels.(before_target, document) ==
             ["action", "argument", "batch?", "delivery", "description"]
  end

  test "emit phase completion follows the selected signal, including fragment declarations" do
    declarations = """
    spark 1
    signals Example.Events do
      use_options fragments: [Example.EventDefinitions]
    end
    fragment Example.EventDefinitions for signals do
      signals do
        signal :created
        signal :queued do
          phase :after_transaction
        end
      end
    end
    """

    prefix =
      "spark 1\nresource Example.Post do\n  actions do\n    create :publish do\n      emit Example.Events, "

    candidates = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, fn -> [declarations] end)
      |> Enum.map(& &1.label)
    end

    assert candidates.(":queued, phase: :") == [":after_transaction"]
    assert candidates.(":queued do\n        phase ") == [":after_transaction"]
    assert candidates.(":created, phase: ") == [":after_action"]

    assert candidates.(":unknown, phase: ") ==
             [":before_action", ":after_action", ":after_transaction"]
  end

  test "signal mappings complete payload keys and record attributes in separate slots" do
    prefix = """
    spark 1
    resource Example.Article do
      attributes do attribute :title, :string end
      relationships do belongs_to :author, Example.Author end
      calculations do calculate :summary, :string, expr(title) end
      actions do
        update :edit do
    """

    project = """
    spark 1
    signals Example.Events do
      use_options fragments: [Example.RenameEvents]
      signals do signal :deleted do argument :reason, :string end end
    end
    fragment Example.RenameEvents for signals do
      signals do
        signal :renamed do
          argument :new_title, :string
          argument :author_id, :uuid
        end
      end
    end
    """

    emit = "      emit Example.Events, :renamed"

    complete = fn suffix ->
      Completion.items(prefix <> emit <> suffix, [], %{}, fn -> [project] end)
    end

    names = fn suffix -> Enum.map(complete.(suffix), & &1.label) end

    assert %{insertText: "new_title: "} =
             Enum.find(complete.(", fields: ["), &(&1.label == "new_title"))

    assert names.(", fields: [:") == [":author_id"]
    assert names.(", fields: [new_title: :") == [":author_id", ":title"]
    assert names.(", fields: [{:") == [":author_id", ":new_title"]
    assert names.(", fields: [{:new_title, :") == [":author_id", ":title"]
    assert names.(", fields: [{:new_title, :title}, {:") == [":author_id"]
    assert names.(" do\n        fields [{:new_title, :") == [":author_id", ":title"]
    assert names.(", fields: [new_title: :title, ") == ["author_id", ":author_id"]
    assert names.(", values: [") == ["author_id", "new_title"]
    assert names.(" do\n        fields [new_title: ") == [":author_id", ":title"]
    assert names.(" do\n        values [") == ["author_id", "new_title"]
  end

  test "signal values complete finite literals using the selected field and array depth" do
    prefix = """
    spark 1
    resource Example.Article do
      actions do
        create :publish do
    """

    project = """
    spark 1
    enum Example.State values: [:draft, :published]
    signals Example.Events do
      use_options fragments: [Example.Publication]
    end
    fragment Example.Publication for signals do
      signals do
        signal :published do
          argument :featured, :boolean
          argument :state, Example.State
          argument :states, {:array, Example.State}
          argument :source, :atom do
            constraints [one_of: [:user, :import]]
          end
        end
      end
    end
    """

    labels = fn header ->
      Completion.items(prefix <> "      emit " <> header, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    emit = "Example.Events, :published"
    assert labels.(emit <> ", values: [featured: ") == ["true", "false", "arg", "actor"]
    assert labels.(emit <> ", values: [state: :") == [":draft", ":published"]
    assert labels.(emit <> ", values: [states: [") == [":draft", ":published", "arg", "actor"]
    assert labels.(emit <> ", values: [states: ") == ["arg", "actor"]
    assert labels.(emit <> " do\n        values [source: :") == [":user", ":import"]
    assert labels.(emit <> ", values: [unknown: ") == ["arg", "actor"]

    assert labels.("#{inspect(CompiledSignals)}, :archived, values: [reason: :") ==
             [":expired", ":deleted"]
  end

  test "signal payload templates complete arguments from the emitting action" do
    prefix = """
    spark 1
    resource Example.Article do
      attributes do attribute :title, :string end
      relationships do belongs_to :author, Example.Author end
      calculations do calculate :summary, :string, expr(title) end
      actions do
        create :other do
          argument :unrelated, :string
        end
    """

    for action <- ["update", "destroy"] do
      action_prefix = prefix <> "    #{action} :edit do\n      argument :reason, :string\n"
      emit = action_prefix <> "      emit Example.Events, :edited"

      assert [
               %{label: "arg", insertText: "arg(${1::argument})"},
               %{label: "actor", insertText: "actor(${1::key})"},
               %{label: "previous", insertText: "previous(${1::field})"}
             ] = Completion.items(emit <> ", values: [old_title: ")

      for values <- [", values: [old_title: ", " do\n        values [old_title: "] do
        assert labels(emit <> values <> "previous(:") == [":author_id", ":title"]
        assert labels(emit <> values <> "arg(") == [":reason"]
        assert labels(emit <> values <> "arg(:") == ["reason"]
      end

      refute "previous" in labels(action_prefix <> "      change ")
    end

    for action <- ["create", "action"] do
      emit = prefix <> "    #{action} :publish do\n      emit Example.Events, :edited"
      assert labels(emit <> ", values: [old_title: ") == ["arg", "actor"]
      refute ":title" in labels(emit <> ", values: [old_title: previous(")
    end
  end

  test "suggests structured filter fields, relationship scopes, and predicates" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do
            attribute :title, :string
            attribute :status, :atom
        end
        relationships do
            belongs_to :author, Example.Author
        end
    """

    sources = fn ->
      [
        prefix <> "end",
        """
        spark 1
        resource Example.Author do
            attributes do
                uuid_primary_key :id
                attribute :name, :string
            end
        end
        """
      ]
    end

    items = fn suffix -> Completion.items(prefix <> suffix, [], %{}, sources) end
    labels = fn suffix -> Enum.map(items.(suffix), & &1.label) end
    read = "    actions do\n      read :list do\n        "

    for suffix <- [
          read <> "filter ",
          read <> "filter [",
          read <> "filter %{",
          read <> "filter [or: [[status: :draft], [",
          "    actions do\n      read :list, filter: [",
          "    resource do\n      base_filter [",
          "    resource base_filter: ["
        ] do
      assert %{kind: 5, insertText: "title: "} = Enum.find(items.(suffix), &(&1.label == "title"))
      assert "author_id" in labels.(suffix)
      assert "or" in labels.(suffix)
    end

    for suffix <- [
          read <> "filter author: [",
          read <> "filter [author: [",
          read <> "filter %{\"author\" => %{",
          "    relationships do\n      belongs_to :author, Example.Author do\n        filter ["
        ] do
      assert "name" in labels.(suffix)
      refute "title" in labels.(suffix)
    end

    predicates = labels.(read <> "filter [author: [id: [")
    assert "eq" in predicates
    assert "eq" in labels.(read <> "filter status: [")
    assert "in" in predicates
    assert "is_nil" in predicates
    refute "name" in predicates

    assert "search" in labels.(read <> "argument :search, :string\n        filter [title: arg(:")

    assert [] == labels.(read <> "filter [status: [in: [")
    assert [] == labels.(read <> "filter [missing: [")
    refute "eq" in labels.(read <> "prepare build(sort: [")
  end

  test "input filter completion respects public fields, relationship visibility, and filterability" do
    source = """
    spark 1
    resource Example.FilterSource do
      attributes do attribute :own_field, :string end
      calculations do
    """

    inventory = fn ->
      [
        """
        spark 1
        resource Example.FilterPost do
          use_options fragments: [#{inspect(CompiledFields)}]
          attributes do
            attribute :title, :string, public?: true
            attribute :internal, :string
            attribute :disabled, :string, public?: true, filterable?: false
            attribute :key, :string, public?: true, filterable?: :simple_equality
            timestamps(public?: true)
          end
          relationships do
            belongs_to :author, Example.FilterAuthor, public?: true
            belongs_to :editor, Example.FilterAuthor, attribute_public?: true
          end
        end

        resource Example.FilterAuthor do
          attributes do
            attribute :name, :string, public?: true
            attribute :private_email, :string
          end
        end
        """
      ]
    end

    items = fn query ->
      prefix =
        source <> "calculate :value, :term, expr(count(Example.FilterPost, query: [" <> query

      Completion.items(prefix, [], %{}, inventory) |> Enum.map(& &1.label)
    end

    for query <- ["filter_input: [", "filter_input: [or: [[title: \"one\"], ["] do
      assert items.(query) ==
               ~w(and or not is_nil author author_id editor_id fragment_title inserted_at key title updated_at)
    end

    assert items.(~s|filter_input: %{"author" => %{ |) ==
             ~w(and or not is_nil name)

    assert [] == items.("filter_input: [editor: [")
    assert [] == items.("filter_input: [disabled: [")
    assert [] == items.("filter_input: [fragment_hidden: [")
    assert "eq" in items.("filter_input: [fragment_title: [")
    assert items.("filter_input: [key: [") == ["eq", "equals"]
    assert "not" in items.("filter_input: [title: [")
    assert "eq" in items.("filter_input: [title: [not: [")
    assert "internal" in items.("filter: [")
    refute "disabled" in items.("filter: [")
  end

  test "calculation calls in expressions complete unfilled arguments in their resource scope" do
    source = """
    spark 1
    resource Example.CalculationPost do
      attributes do attribute :body, :string end
      relationships do
        belongs_to :author, Example.CalculationAuthor
        belongs_to :compiled, #{inspect(CompiledCalculation)}
      end
      calculations do
        calculate :render, :string, expr(body) do
          argument :locale, :string
          argument :suffix, :string
        end

        calculate :"display.name", :string, expr(body) do
          argument :case?, :boolean
        end
    """

    sources = fn ->
      [
        source <> "end\nend\n",
        """
        spark 1
        resource Example.CalculationAuthor do
          attributes do attribute :name, :string end
          calculations do
            calculate :render, :string, expr(name) do
              argument :delimiter, :string
            end
          end
        end
        """
      ]
    end

    items = fn value ->
      Completion.items(source <> "calculate :result, :string, expr(" <> value, [], %{}, sources)
    end

    assert Enum.map(items.("render("), & &1.label) == ["locale", "suffix"]
    assert [%{label: "suffix", insertText: "suffix: "}] = items.(~s|render(locale: "en", |)
    assert [%{label: "suffix"}] = items.(~s|render([locale: "en", |)
    refute "suffix" in Enum.map(items.(~s|render(%{"locale" => "en", |), & &1.label)
    assert [%{label: "delimiter"}] = items.("author.render(")
    assert [%{label: "locale"}] = items.("compiled.label(")
    assert [%{label: "delimiter"}] = items.("call(:author.render, ")
    assert [%{label: "case?", insertText: "case?: "}] = items.(~s|call(:"display.name", |)
    assert "body" in Enum.map(items.("string_trim("), & &1.label)
    assert "body" in Enum.map(items.("render(suffix: "), & &1.label)
  end

  test "sorts suggest sortable fields and directions in the correct resource" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do
            attribute :title, :string
            attribute :status, :atom, sortable?: false
        end
        relationships do
            belongs_to :author, Example.Author
            belongs_to :hidden_author, Example.Author, sortable?: false
        end
    """

    sources = fn ->
      [
        prefix <> "end",
        """
        spark 1
        resource Example.Author do
            attributes do
                attribute :name, :string
            end
        end
        """
      ]
    end

    suggestions = fn suffix -> Completion.items(prefix <> suffix, [], %{}, sources) end
    labels = fn suffix -> Enum.map(suggestions.(suffix), & &1.label) end
    read = "    actions do\n      read :list do\n        "
    related = "    relationships do\n      belongs_to :author, Example.Author do\n        "
    calculate = "    calculations do\n      calculate :counted, :integer, expr("

    for suffix <- [
          read <> "stable_sort ",
          read <> "stable_sort [",
          read <> "pagination keyset?: true, stable_sort: [",
          read <> "pagination do\n          stable_sort [",
          read <> "prepare build(sort: [",
          "    actions do\n      read :list, stable_sort: ["
        ] do
      assert "title" in labels.(suffix)
      assert "author_id" in labels.(suffix)
      refute "status" in labels.(suffix)
      refute "author" in labels.(suffix)
    end

    for suffix <- [
          related <> "sort [",
          related <> "default_sort [",
          "    relationships do\n      belongs_to :hidden_author, Example.Author, sortable?: false do\n        sort [",
          read <> "prepare build(sort: [:author.",
          calculate <> "count(author, query: [sort: [",
          calculate <> "count(Example.Author, query: [sort: ["
        ] do
      assert labels.(suffix) == ["name"], suffix
    end

    assert [] == labels.(read <> "prepare build(sort: [:hidden_author.")

    for suffix <- [
          read <> "stable_sort [title: ",
          read <> "prepare build(sort: [{:title, ",
          related <> "default_sort [name: ",
          calculate <> "count(author, query: [sort: [name: "
        ] do
      directions = labels.(suffix)
      assert ":asc" in directions
      assert ":desc_nils_first" in directions
      refute "title" in directions
    end
  end

  test "through paths complete each hop on the resource reached so far" do
    prefix = """
    spark 1
    resource Example.ThroughTag do
      attributes do attribute :label, :string end
    end
    resource Example.ThroughLink do
      relationships do
        belongs_to :tag, Example.ThroughTag
        belongs_to :post, Example.ThroughPost
      end
    end
    resource Example.ThroughPost do
      relationships do
        has_many :links, Example.ThroughLink
    """

    labels = fn rest -> Enum.map(Completion.items(prefix <> rest), & &1.label) end

    assert labels.("    has_many :tags, Example.ThroughTag, through: [:") == [":links"]

    assert labels.("    has_one :tag, Example.ThroughTag do\n      through [:links, :") ==
             [":post", ":tag"]

    assert labels.("    has_many :tags, Example.ThroughTag, through: [:links, :post, :") ==
             [":links"]

    assert labels.("    has_many :tags, Example.ThroughTag, through: [:missing, :") == []
  end

  test "through completion excludes a hop whose expansion comes back to the declaration" do
    prefix = """
    spark 1
    resource Example.RecursiveThrough do
      relationships do
        has_one :physical, __MODULE__, no_attributes?: true
        has_one :valid, __MODULE__, through: [:physical, :physical]
        has_one :indirect, __MODULE__, through: [:another]
        has_one :another, __MODULE__, through: [:current]
    """

    labels = fn rest -> Enum.map(Completion.items(prefix <> rest), & &1.label) end

    assert labels.("    has_one :current, __MODULE__, through: [:") ==
             [":physical", ":valid"]

    assert labels.("    has_one :current, __MODULE__, through: [:valid, :") ==
             [":physical", ":valid"]
  end

  test "quoted sort inputs complete public fields and preserve the surrounding string" do
    source = fn options ->
      """
      spark 1
      resource Example.QuotedSort.Post do
        domain Example.QuotedSort
        storage ets
        attributes do
          uuid_primary_key :id
          attribute :title, :string, public?: true
          attribute :subtitle, :string, public?: true
          attribute :private_title, :string
          attribute :unsortable, :string, public?: true, sortable?: false
        end
        relationships do
          belongs_to :author, __MODULE__, public?: true
          belongs_to :private_author, __MODULE__
          has_many :comments, __MODULE__, public?: true, destination_attribute: :author_id
        end
        #{options}
      end
      """
    end

    complete = fn statement ->
      contents = source.(statement)
      {offset, width} = :binary.match(contents, "▏")
      prefix = binary_part(contents, 0, offset)

      contents =
        prefix <> binary_part(contents, offset + width, byte_size(contents) - offset - width)

      items = Completion.items(prefix, [], %{}, fn -> [contents] end, {contents, offset, offset})
      {contents, items}
    end

    replacement = fn contents, item ->
      %{range: %{start: first, end: last}, newText: text} = item.textEdit
      assert first.line == last.line
      line = Enum.at(String.split(contents, "\n"), first.line)
      {String.slice(line, first.character, last.character - first.character), text}
    end

    {contents, items} =
      complete.(
        ~s|actions do read :list do prepare build(sort_input: "title,++sub▏title,id") end end|
      )

    assert {"subtitle", "subtitle"} =
             replacement.(contents, Enum.find(items, &(&1.label == "subtitle")))

    assert {"subtitle", "author."} =
             replacement.(contents, Enum.find(items, &(&1.label == "author")))

    names = Enum.map(items, & &1.label)
    assert "title" in names
    refute Enum.any?(~w(private_title unsortable comments private_author), &(&1 in names))

    {contents, items} =
      complete.(~s"""
      actions do defaults [:read] end
      code_interface do
        define :index, action: :read, default_options: [query: [sort_input: ["title", "--author.sub▏title"]]]
      end
      """)

    assert {"subtitle", "subtitle"} =
             replacement.(contents, Enum.find(items, &(&1.label == "subtitle")))

    refute Enum.any?(items, &(&1.label == "private_title"))

    {contents, items} =
      complete.(~s|actions do read :list do prepare build(sort_input: "au▏thor.title") end end|)

    assert {"author", "author"} =
             replacement.(contents, Enum.find(items, &(&1.label == "author")))

    {contents, items} =
      complete.(~s|actions do read :list do prepare build(sort_input: "--ti▏|)

    assert {"ti", ~s(title")} =
             replacement.(contents, Enum.find(items, &(&1.label == "title")))

    {contents, items} =
      complete.(
        ~S|actions do read :list do prepare build(sort_input: "title,+s\u0075b▏title") end end|
      )

    assert %{filterText: ~S(s\u0075btitle)} =
             escaped = Enum.find(items, &(&1.label == "subtitle"))

    assert {~S(s\u0075btitle), "subtitle"} = replacement.(contents, escaped)
  end

  test "sorts complete calculation inputs in nested and related resource scopes" do
    source = """
    spark 1
    resource Example.SortPost do
      attributes do attribute :title, :string end
      relationships do
        belongs_to :author, Example.SortAuthor
        has_many :authors, Example.SortAuthor
      end
      calculations do
        calculate :rank, :integer, expr(0), public?: true do
          argument :weight, :integer
          argument :increment, :integer
        end
        calculate :private_rank, :integer, expr(0) do
          argument :weight, :integer
        end
        calculate :hidden_rank, :integer, expr(0), sortable?: false do
          argument :weight, :integer
        end
      end
    """

    related = """
    spark 1
    resource Example.SortAuthor do
      attributes do attribute :name, :string end
      calculations do
        calculate :rank, :integer, expr(0) do
          argument :factor, :integer
        end
      end
    end
    """

    labels = fn rest ->
      Completion.items(source <> rest, [], %{}, fn -> [related] end)
      |> Enum.map(& &1.label)
    end

    read = "    actions do\n      read :list do\n        "
    assert labels.(read <> "prepare build(sort: [rank: {%{") == ["increment", "weight"]
    assert labels.(read <> "prepare build(sort: [rank: {[weight: 1, ") == ["increment"]
    assert labels.(read <> ~s|prepare build(default_sort: [{:"author.rank", {%{|) == ["factor"]
    assert ":desc" in labels.(read <> "prepare build(sort: [rank: {[weight: 1], :")
    assert labels.(read <> "prepare build(sort: [hidden_rank: %{") == []
    assert labels.(read <> "prepare build(sort: [title: %{") == []
    assert labels.(read <> ~s|prepare build(sort: [{:"authors.rank", {%{|) == []
    assert labels.(read <> "prepare build(sort_input: [rank: %{") == ["increment", "weight"]
    assert labels.(read <> "prepare build(sort_input: [private_rank: %{") == []
    assert labels.(read <> ~s|prepare build(sort_input: [{:"author.rank", {%{|) == []
    assert labels.(read <> "prepare build(load: [rank: %{") == ["as", "increment", "weight"]

    target = "    relationships do\n      belongs_to :author, Example.SortAuthor do\n        "
    assert labels.(target <> "sort [rank: {%{") == ["factor"]

    assert labels.(read <> "pagination do\n          stable_sort [rank: {[") ==
             ["increment", "weight"]
  end

  test "calculation loads complete arguments and fields in the destination resource" do
    source = """
    spark 1
    resource Example.LoadChild do
      attributes do attribute :title, :string end
      calculations do
        calculate :label, :string, expr(title) do
          argument :suffix, :string
          argument :locale, :string
        end
      end
    end

    resource Example.LoadParent do
      attributes do attribute :title, :string end
      relationships do has_many :children, Example.LoadChild end
    """

    labels = fn rest -> Enum.map(Completion.items(source <> rest), & &1.label) end
    read = "    actions do\n      read :list do\n        "

    assert labels.(read <> "prepare build(load: [children: [label: %{") == [
             "as",
             "locale",
             "suffix"
           ]

    assert labels.(read <> ~s|prepare build(load: [children: [label: {%{suffix: "!", |) ==
             ["as", "locale"]

    assert labels.(read <> "prepare build(strict_load: [children: [:label, :") == [":title"]

    calculation = "    calculations do\n      calculate :summary, :string, Example.BuildSummary"
    assert labels.(calculation <> ", load: [children: [label: [") == ["as", "locale", "suffix"]

    assert labels.(calculation <> " do\n        load [children: [label: %{") ==
             ["as", "locale", "suffix"]
  end

  test "completes action argument names from both sides of the cursor" do
    prefix = """
    spark 1
    alias Ash.Expr, as: E
    resource Example.Post do
        dsl do
            actions do
                read :list do
                    argument :search, :string
    """

    sources = fn ->
      [
        "spark 1\nresource Example.Unrelated do\nend",
        prefix <>
          """
                      filter expr(title == arg(:search))
                      argument :"with-dash", :string
                  end
                  read :other do argument :irrelevant, :string end
              end
          end
          end
          """
      ]
    end

    suggestions = fn suffix ->
      Completion.items(prefix <> "                    filter expr(" <> suffix, [], %{}, sources)
    end

    assert [
             %{label: ":search", insertText: ":search"},
             %{label: ~s|:"with-dash"|, insertText: ~s|:"with-dash"|}
           ] = suggestions.("^arg(")

    assert [
             %{label: "search", insertText: "search"},
             %{label: "with-dash", insertText: "with-dash"}
           ] = suggestions.(~s|arg("|)

    assert suggestions.(~s|^Ash.Expr.arg("|) == suggestions.(~s|arg("|)

    assert suggestions.("^Ash.Expr.arg(") == suggestions.("^arg(")
    assert suggestions.("^E.arg(") == suggestions.("^arg(")

    assert [%{label: "search", insertText: "search"}] = suggestions.("arg.")

    assert [%{label: ":search"}, %{label: ~s|:"with-dash"|}] =
             suggestions.("exists(comments, arg(")

    assert [] == suggestions.("actor(")
  end

  test "calculation argument completion uses the owning calculation" do
    prefix = """
    spark 1
    resource Example.Entry do
      calculations do
        calculate :adjust, :integer, expr(points + arg(
    """

    sources = fn ->
      [
        prefix <>
          """
            :factor)) do
                argument :factor, :integer
            end
            calculate :another, :integer, expr(1) do
                argument :unrelated, :integer
            end
          end
          end
          """
      ]
    end

    assert [%{label: ":factor", insertText: ":factor"}] =
             Completion.items(String.trim_trailing(prefix), [], %{}, sources)

    assert [] ==
             Completion.items(
               "spark 1\nresource Example.Entry do\n  resource do\n    base_filter expr(arg("
             )
  end

  test "completes resource fields inside native expression blocks" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        actions do
            read :list do
                filter expr do
    """

    assert item_labels(Completion.items(prefix <> "                "), 5) == ["title"]
  end

  test "core expression functions and incoming upsert fields have contextual completion" do
    prefix = """
    spark 1
    resource Example.Entry do
      attributes do
        attribute :title, :string
        attribute :today, :date
      end
      calculations do calculate :summary, :string, expr(title) end
      actions do
    """

    read = prefix <> "    read :list do\n      filter expr("
    block = prefix <> "    create :save do\n      upsert_condition expr("
    inline = prefix <> "    create :save, upsert_condition: expr("

    suggestions = fn source, name ->
      Enum.filter(Completion.items(source), &(&1.kind == 3 and &1.label == name))
    end

    assert [%{insertText: "today()"}] = suggestions.(read, "today")
    assert "today" in item_labels(Completion.items(read), 5)
    assert [%{insertText: "contains($0)"}] = suggestions.(read, "contains")
    assert [] == suggestions.(read, "upsert_conflict")
    assert [] == Completion.items(read <> "upsert_conflict(")

    for source <- [block, inline] do
      assert [%{insertText: "upsert_conflict($0)"}] = suggestions.(source, "upsert_conflict")

      assert item_labels(Completion.items(source <> "upsert_conflict("), 5) == [
               ":title",
               ":today"
             ]
    end
  end

  test "relationship filter suggestions distinguish the destination and its parent" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do
            attribute :title, :string, public?: true
        end
        relationships do
            has_many :comments, Example.Comment do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :text, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        """
      ]
    end

    candidates = fn suffix ->
      Completion.items(prefix <> "        filter expr(" <> suffix, [], %{}, sources)
      |> item_labels(5)
    end

    assert candidates.("") == ["author", "author_id", "text"]
    assert "title" in candidates.("parent(")
    refute "text" in candidates.("parent(")
    assert candidates.("exists(author, ") == ["name"]
    assert candidates.("exists(author, parent(") == ["author", "author_id", "text"]
    assert "title" in candidates.("exists(author, parent(parent(")
  end

  test "aggregate filters and join filters distinguish their parent scopes" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        aggregates do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :text, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        """
      ]
    end

    related = prefix <> "        count :reviewers, [:comments, :author] do\n            "
    unrelated = prefix <> "        count :matching, Example.Author do\n            "

    candidates = fn text ->
      Completion.items(text, [], %{}, sources) |> item_labels(5)
    end

    assert candidates.(related <> "filter expr(") == ["name"]
    assert "title" in candidates.(related <> "filter expr(parent(")
    refute "text" in candidates.(related <> "filter expr(parent(")

    assert candidates.(related <> "join_filter :comments, expr(") == [
             "author",
             "author_id",
             "text"
           ]

    assert candidates.(related <> "join_filter [:comments, :author], expr(parent(") == [
             "author",
             "author_id",
             "text"
           ]

    assert "title" in candidates.(
             related <> "join_filter [:comments, :author], expr(parent(parent("
           )

    functions = fn text ->
      Completion.items(text, [], %{}, sources) |> Enum.filter(&(&1.label == "parent"))
    end

    assert [%{detail: "parent(expression)", documentation: doc}] =
             functions.(related <> "join_filter [:comments, :author], expr(")

    assert doc =~ "the resource before that relationship hop"

    assert [%{label: "parent"}] =
             functions.(related <> "join_filter [:comments, :author], expr(parent(")

    assert [] = functions.(related <> "filter expr(parent(")
    assert [] = functions.(prefix <> "calculations do calculate :caption, :string, expr(")

    assert candidates.(unrelated <> "filter expr(") == ["name"]
    assert "title" in candidates.(unrelated <> "filter expr(source(")
  end

  test "exists uses one parent scope for a multi-hop target" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        actions do
            read :list do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :text, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        """
      ]
    end

    for expr <- [
          "exists(comments.author, ",
          "exists([:comments, :author], ",
          "exists(~w(comments author)a, ",
          "comments.exists(author, ",
          "exists(Example.Author, "
        ] do
      candidates = fn suffix ->
        Completion.items(prefix <> "    filter expr(" <> expr <> suffix, [], %{}, sources)
        |> item_labels(5)
      end

      assert candidates.("") == ["name"]
      assert "title" in candidates.("parent(")
      refute "text" in candidates.("parent(")
    end
  end

  test "path-based exists completes targets on its receiver" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do
            has_many :comments, Example.Comment
            belongs_to :editor, Example.Author
        end
        actions do
            read :list do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :body, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
            relationships do belongs_to :team, Example.Team end
        end
        resource Example.Team do
            attributes do attribute :team_name, :string end
        end
        """
      ]
    end

    labels = fn expression ->
      Completion.items(prefix <> "        filter expr(" <> expression, [], %{}, sources)
      |> Enum.map(& &1.label)
    end

    assert labels.("comments.exists(") == ["author"]
    assert labels.("comments.exists(:") == [":author"]
    assert labels.("comments.exists([") == [":author"]
    assert labels.("comments.exists(author.") == ["team"]
    assert labels.("comments.exists([:author, ") == [":team"]
    assert labels.("comments.author.exists(") == ["team"]
    assert labels.("exists(comments, author.exists(") == ["team"]
    assert "team_name" in labels.("comments.author.exists(team, ")
    assert labels.("unknown.exists(") == []
  end

  test "declared aggregates complete targets, fields, join paths, and eligible read actions" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        dsl do
            aggregates do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            use_options fragments: [Example.CommentReads]
            attributes do attribute :body, :string end
            relationships do belongs_to :author, Example.Author end
            actions do
                defaults [read]
                read :with_required_argument do
                    argument :search, :string, allow_nil?: false
                end
                read :with_default do
                    argument :search, :string, allow_nil?: false, default: ""
                end
                read :with_block_default do
                    argument :search, :string do
                        allow_nil? false
                        default "any"
                    end
                end
                create :new_comment
            end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
            actions defaults: [read]
        end
        fragment Example.CommentReads for resource do
            actions do read :approved end
        end
        """
      ]
    end

    items = fn suffix -> Completion.items(prefix <> suffix, [], %{}, sources) end
    labels = fn suffix -> Enum.map(items.(suffix), & &1.label) end

    assert "comments" in labels.("count :total, ")
    assert "Example.Comment" in labels.("count :total, ")
    refute "Example.CommentReads" in labels.("count :total, ")
    refute "author" in labels.("count :total, comments.")
    assert labels.("count :total, [:comments, ") == [":author"]

    for suffix <- [
          "first :first_body, :comments, ",
          "count :total, :comments, field: ",
          "count :total, :comments do\n  field "
        ] do
      assert ":body" in labels.(suffix)
      assert ":author_id" in labels.(suffix)
      refute ":title" in labels.(suffix)
      refute ":author" in labels.(suffix)
    end

    assert labels.("first :author, [:comments, :author], ") == [":name"]
    assert labels.("first :some_author, Example.Author, ") == [":name"]
    assert "integer" in labels.("custom :position, :comments, ")
    refute ":body" in labels.("custom :position, :comments, ")
    assert "filter" in labels.("count :total, :comments do\n  ")
    refute "sort" in labels.("count :total, :comments do\n  ")
    assert "sort" in labels.("first :first_body, :comments, :body do\n  ")

    assert labels.("count :total, [:comments, :author] do\n  join_filter ") == ["comments"]

    assert labels.("count :total, [:comments, :author] do\n  join_filter [:comments, ") ==
             [":author"]

    refute "author" in labels.("count :total, [:comments, :author] do\n  join_filter comments.")

    for suffix <- [
          "count :total, :comments, read_action: ",
          "count :total, :comments do\n  read_action "
        ] do
      assert labels.(suffix) == [":approved", ":read", ":with_block_default", ":with_default"]
    end

    assert labels.("count :total, Example.Author, read_action: ") == [":read"]

    assert Completion.items(
             "spark 1\nresource Example.Post do\n  relationships do has_many :comments, Example.Comment end\n  calculations do\n    calculate :total, :integer, expr(count(comments, read_action: ",
             [],
             %{},
             sources
           )
           |> Enum.map(& &1.label) == [
             ":approved",
             ":read",
             ":with_block_default",
             ":with_default"
           ]
  end

  test "suggests compiled Ash resources and uses their fields, relationships, and actions" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do
            belongs_to :author, Ash.Test.Flow.User
        end
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, fn -> [] end, nil, fn ->
        Compiled.project_names([:ash])
      end)
      |> Enum.map(& &1.label)
    end

    expression = "    actions do\n      read :list do\n        filter expr("
    assert "first_name" in labels.(expression <> "author.")
    assert "org" in labels.(expression <> "author.")

    assert Completion.items(prefix <> expression <> "author.org.") |> item_labels(5) ==
             ["id", "name", "users"]

    assert "first_name" in labels.(
             "    actions do\n      read :list do\n        filter [author: ["
           )

    assert "first_name" in labels.(
             "    actions do\n      read :list do\n        prepare build(sort: [:author."
           )

    aggregate = "    aggregates do\n      count :authors, "
    assert ":first_name" in labels.(aggregate <> "Ash.Test.Flow.User, field: ")
    assert ":org_id" in labels.(aggregate <> ":author, field: ")
    assert labels.(aggregate <> ":author, read_action: ") == [":read"]
    assert labels.(aggregate <> "Ash.Test.Flow.Org, read_action: ") == [":read"]

    assert "Ash.Test.Flow.User" in labels.("    relationships do\n      belongs_to :editor, ")
    assert "Ash.Test.Flow.User" in labels.(aggregate)

    assert "Ash.Test.Flow.Domain" in Enum.map(
             Completion.items(
               "spark 1\nresource Example.New do\n  domain ",
               [],
               %{},
               fn -> [] end,
               nil,
               fn ->
                 Compiled.project_names([:ash])
               end
             ),
             & &1.label
           )
  end

  test "completion uses inherited fields and eligible read actions from compiled fragments" do
    prefix = """
    spark 1
    resource Example.Post do
        use_options fragments: [#{inspect(CompiledFields)}]
        attributes do attribute :title, :string end
    """

    labels = fn suffix -> labels(prefix <> suffix) end
    expression = "    actions do\n      read :list do\n        filter expr("

    assert "fragment_title" in labels.(expression)
    assert "title" in labels.(expression)

    assert Completion.items(prefix <> expression <> "fragment_org.") |> item_labels(5) ==
             ["id", "name", "users"]

    filter = "    actions do\n      read :list do\n        filter ["
    assert "fragment_org_id" in labels.(filter)

    accept = "    actions do\n      create :publish, accept: ["
    assert ":fragment_title" in labels.(accept)
    assert ":fragment_org_id" in labels.(accept)
    refute ":fragment_hidden" in labels.(accept)

    sort = "    actions do\n      read :list do\n        prepare build(sort: ["
    assert "fragment_title" in labels.(sort)
    refute "fragment_hidden" in labels.(sort)

    aggregate = "    aggregates do\n      count :total, "
    assert labels.(aggregate <> "Example.Post, read_action: ") == [":fragment_list", ":read"]
    assert labels.(aggregate <> inspect(CompiledFields) <> ", read_action: ") == []
  end

  test "module completion uses relative spelling after the enclosing module prefix" do
    sources = fn ->
      [
        """
        spark 1
        resource Example.Post.Relations.Note do
            storage embedded
        end
        resource Example.Other.Note do
            storage embedded
        end
        typed_struct Example.Post.Fields.Details do
            typed_struct do field :title, :string end
        end
        typed_struct Example.Other.Details do
            typed_struct do field :title, :string end
        end
        """
      ]
    end

    prefix = "spark 1\nresource Example.Post do\n"
    items = fn suffix -> Completion.items(prefix <> suffix, [], %{}, sources) end

    assert [%{label: "__MODULE__.Relations.Note", insertText: "__MODULE__.Relations.Note"}] =
             items.("  relationships do\n    belongs_to :note, __MODULE__.")

    assert Enum.any?(items.("  relationships do\n    belongs_to :note, "), fn item ->
             item.label == "Example.Post.Relations.Note"
           end)

    assert Enum.map(items.("  attributes do\n    attribute :details, __MODULE__."), & &1.label) ==
             [
               "__MODULE__.Fields.Details",
               "__MODULE__.Relations.Note"
             ]

    assert items.("__MODULE__.") == []
  end

  test "completion follows relative destinations in source fragments" do
    prefix = """
    spark 1
    resource Example.Post do
        use_options fragments: [__MODULE__.Fields]
        actions do
            read :list do
                filter expr(note.
    """

    sources = fn ->
      [
        """
        spark 1
        fragment Example.Post.Fields for resource do
            relationships do belongs_to :note, __MODULE__.Note end
        end
        resource Example.Post.Fields.Note do
            attributes do attribute :body, :string end
        end
        """
      ]
    end

    assert Completion.items(String.trim_trailing(prefix), [], %{}, sources)
           |> item_labels(5) == ["body"]
  end

  test "live Spark fragment source takes precedence over a compiled fragment" do
    sources = fn ->
      [
        """
        spark 1
        fragment #{inspect(CompiledFields)} for resource do
            attributes do attribute :current_title, :string end
            actions do read :current_read end
        end
        """
      ]
    end

    prefix = """
    spark 1
    resource Example.Post do
        use_options fragments: [#{inspect(CompiledFields)}]
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, sources) |> Enum.map(& &1.label)
    end

    assert item_labels(
             Completion.items(
               prefix <> "    actions do\n      read :list do\n        filter expr(",
               [],
               %{},
               sources
             ),
             5
           ) == ["current_title"]

    assert labels.("    aggregates do\n      count :total, Example.Post, read_action: ") == [
             ":current_read"
           ]
  end

  test "live Spark source takes precedence over a compiled module of the same name" do
    sources = fn ->
      [
        """
        spark 1
        resource Ash.Test.Flow.User do
            attributes do attribute :current_name, :string end
            actions do read :current_read end
        end
        """
      ]
    end

    prefix = """
    spark 1
    resource Example.Post do
        relationships do belongs_to :author, Ash.Test.Flow.User end
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, sources) |> Enum.map(& &1.label)
    end

    assert Completion.items(
             prefix <> "    actions do\n      read :list do\n        filter expr(author.",
             [],
             %{},
             sources
           )
           |> item_labels(5) == ["current_name"]

    assert labels.("    aggregates do\n      count :total, :author, read_action: ") == [
             ":current_read"
           ]
  end

  test "inline aggregate completion knows targets, field values, and option keys" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        calculations do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :body, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        fragment Example.Fields for resource do
            attributes do attribute :hidden, :string end
        end
        """
      ]
    end

    items = fn expression ->
      Completion.items(
        prefix <> "calculate :result, :term, expr(" <> expression,
        [],
        %{},
        sources
      )
    end

    labels = fn expression -> Enum.map(items.(expression), & &1.label) end

    for expression <- ["count(", "exists("] do
      assert Enum.any?(
               items.(expression),
               &(&1.label == "comments" and &1.insertText == "comments")
             )

      assert "Example.Author" in labels.(expression)
      refute "Example.Fields" in labels.(expression)
      refute "title" in labels.(expression)
    end

    assert labels.("count(comments.") == ["author"]
    assert labels.("count([:comments, ") == [":author"]
    assert labels.("count([comments, ") == [":author"]
    assert labels.("exists(comments.") == ["author"]

    assert ":body" in labels.("first(comments, field: ")
    assert ":author_id" in labels.("first(comments, field: ")
    refute ":author" in labels.("first(comments, field: ")
    refute ":title" in labels.("first(comments, field: ")
    assert labels.("first(Example.Author, field: ") == [":name"]
    assert labels.("first([comments, author], field: ") == [":name"]

    options = labels.("count(comments, uniq?: true, ")
    assert "field" in options
    assert "filter" in options
    assert "query" in options
    refute "uniq?" in options
    refute "path" in options
    refute "implementation" in options
    assert "implementation" in labels.("custom_aggregate(comments, ")
    refute "expr" in labels.("count(comments, field: :body, ")
    refute "expr_type" in labels.("count(comments, field: :body, ")
    assert "expr_type" in labels.("sum(comments, expr: expr(body), ")

    for type <- ["", "{:", "{:array, :"] do
      assert ":integer" in labels.("sum(comments, expr_type: " <> type)
    end

    assert labels.("first([:comments, :author], join_filters: %{[:comments] => expr(") ==
             ["author", "author_id", "body"]

    assert labels.("first([:comments, :author], join_filters: %{comments: expr(") ==
             ["author", "author_id", "body"]

    assert labels.("first([:comments, :author], join_filters: %{[:comments, :author] => expr(") ==
             ["name"]

    assert items.(
             "first([:comments, :author], join_filters: %{[:comments, :author] => expr(parent("
           )
           |> item_labels(5) == ["author", "author_id", "body"]

    refute "filter" in labels.("count(comments, query: [], ")

    query_options = items.("count(comments, query: [")

    assert %{kind: 10, insertText: "filter: "} =
             Enum.find(query_options, &(&1.label == "filter"))

    assert "sort" in Enum.map(query_options, & &1.label)
    refute "limit" in Enum.map(query_options, & &1.label)
    refute "offset" in Enum.map(query_options, & &1.label)
    refute "load" in Enum.map(query_options, & &1.label)
    refute "field" in Enum.map(query_options, & &1.label)

    assert labels.("count(comments, uniq?: ") == ["false", "true"]
    assert labels.("count(comments, multitenancy: ") == [":bypass"]
  end

  test "inline aggregate filters and expressions complete in the target resource and its parent" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        calculations do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :body, :string end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        """
      ]
    end

    for {target, expected} <- [{"comments", "body"}, {"Example.Author", "name"}],
        filter <- [
          "expr: expr(",
          "filter: expr(",
          "query: [filter: expr(",
          "query: [filter: expr do\n"
        ] do
      source = prefix <> "calculate :matches, :integer, expr(count(#{target}, #{filter}"

      candidates = fn suffix ->
        Completion.items(source <> suffix, [], %{}, sources) |> Enum.map(& &1.label)
      end

      assert candidates.("") == [expected]
      assert "title" in candidates.("parent(")
      refute expected in candidates.("parent(")
    end
  end

  test "prepared query aggregates complete the target and its parent in nested filters" do
    source = File.read!(Path.join(__DIR__, "fixtures/prepared_aggregate.spark"))
    start = "query: [filter: expr("
    [prefix, related, _unrelated] = String.split(source, start)

    for prefix <- [prefix <> start, prefix <> start <> related <> start] do
      labels = fn prefix ->
        Completion.items(prefix, [], %{}, fn -> [source] end, source)
        |> Enum.map(& &1.label)
      end

      assert "label" in labels.(prefix)
      refute "title" in labels.(prefix)
      assert "title" in labels.(prefix <> "label == parent(")
      refute "label" in labels.(prefix <> "label == parent(")
    end

    [prefix, _] = String.split(source, "query: [", parts: 2)
    options = Completion.items(prefix <> "query: [", [], %{}, fn -> [source] end, source)
    names = Enum.map(options, & &1.label)
    assert "filter" in names
    refute "limit" in names
    refute "offset" in names
  end

  test "structured filters inside inline aggregates suggest keys from the aggregate target" do
    prefix = """
    spark 1
    resource Example.Post do
        attributes do attribute :title, :string end
        relationships do has_many :comments, Example.Comment end
        calculations do
    """

    sources = fn ->
      [
        """
        spark 1
        resource Example.Comment do
            attributes do attribute :body, :string end
            relationships do belongs_to :author, Example.Author end
        end
        resource Example.Author do
            attributes do attribute :name, :string end
        end
        """
      ]
    end

    items = fn expression ->
      Completion.items(
        prefix <> "calculate :matches, :integer, expr(" <> expression,
        [],
        %{},
        sources
      )
    end

    for {target, expected} <- [{"comments", "body"}, {"Example.Author", "name"}],
        filter <- ["filter: [", "query: [filter: [", "query: [filter: %{"] do
      candidates = items.("count(#{target}, #{filter}")

      insertion = expected <> ": "

      assert %{kind: 5, insertText: ^insertion} =
               Enum.find(candidates, &(&1.label == expected))

      refute Enum.any?(candidates, &(&1.label == "title"))
    end

    for expression <- [
          "count(comments, query: [filter: [author: [",
          "first(Example.Author, field: :name, query: [filter: [",
          "count(comments, query: [filter: %{\"author\" => %{",
          "count(comments, filter: [or: [[body: \"visible\"], [author: [",
          "exists(comments, count(author, filter: ["
        ] do
      labels = Enum.map(items.(expression), & &1.label)
      assert "name" in labels
      refute "body" in labels
      refute "title" in labels
    end

    labels = Enum.map(items.("count(comments, filter: [body: ["), & &1.label)
    assert "eq" in labels
    refute "body" in labels

    assert [] == items.("count(comments, query: [filter: [body: [in: [")
    assert [] == items.("count(comments, query: [unknown: [")
  end

  test "suggests explicit and inferred domains in resource domain options" do
    sources = fn ->
      [
        """
        spark 1
        resource Example.Author do
          dsl do domain Example.Inferred end
        end
        domain Example.Explicit do
        end
        """
      ]
    end

    prefix = "spark 1\nresource Example.Post do\n  "

    for suffix <- ["domain ", "use_options domain: ", "use_options do\n    domain "] do
      items = Completion.items(prefix <> suffix, [], %{}, sources)
      names = Enum.map(items, & &1.label)
      assert "Example.Inferred" in names
      assert "Example.Explicit" in names
      refute "Example.Author" in names
    end
  end

  test "completes previously defined module attributes in declarations and expressions" do
    prefix = """
    spark 1
    resource Example.Previous do
      @out_of_scope true
    end

    resource Example.Post do
      @title "Draft"
      @max_length 10
    """

    for suffix <- [
          "  @other @",
          "  attributes do\n    attribute :title, :string, default: @",
          "  calculations do\n    calculate :remaining, :integer, expr(^@",
          "  calculations do\n    calculate :remaining, :integer, expr(@"
        ] do
      assert [
               %{label: "@max_length", insertText: "max_length"},
               %{label: "@title", insertText: "title"}
             ] = Completion.items(prefix <> suffix)
    end
  end

  test "completion skips programmatic query arguments" do
    source = """
    spark 1
    resource Example.Post do
      attributes do attribute :title, :string end
      calculations do
        calculate :summary, :string, Example.Calculation, load: [comments: Ash.Query.build(Example.Post,
    """

    assert [] == Completion.items(source)
  end

  test "suggests Ash types in cast expressions and auto for inferred calculations" do
    root = """
    spark 1
    resource Example.Post do
        attributes do attribute :points, :integer end
    """

    sources = fn -> ["spark 1\nenum Example.Status values: [draft]"] end
    calculations = root <> "    calculations do\n        "
    fields = calculations <> "calculate :result, :term, expr("

    for suffix <- [
          "type(points, ",
          "type(points, :",
          "type(points, {:array, :",
          "points |> type(",
          "points |> type({:array, {:array, ",
          "if(points > 0, type(points, "
        ] do
      items = Completion.items(fields <> suffix, [], %{}, sources)
      assert %{kind: 22, insertText: ":integer"} = Enum.find(items, &(&1.label == ":integer"))

      assert %{insertTextFormat: 2, insertText: "{:array, ${1::string}}"} =
               Enum.find(items, &(&1.label == ":array"))

      assert Enum.any?(
               items,
               &(&1.label == "Example.Status" and &1.insertText == "Example.Status")
             )

      refute Enum.any?(items, &(&1.label in ["points", "integer", ":auto"]))
    end

    sort =
      root <>
        "    actions do\n        read :list do\n" <>
        "            prepare build(sort: ["

    for suffix <- [
          "Ash.Expr.calc(points, type: :",
          "Ash.Sort.expr_sort(points, :",
          "Ash.Sort.expr_sort(points, {:",
          "Ash.Sort.expr_sort(points, {:array, :"
        ] do
      assert ":integer" in labels(sort <> suffix)
      refute "points" in labels(sort <> suffix)
    end

    assert "points" in labels(sort <> "Ash.Sort.expr_sort(")
    assert labels(sort <> "Elixir.Ash.Sort.expr_sort(") == labels(sort <> "Ash.Sort.expr_sort(")

    assert "points" in labels(fields <> "type(")
    assert ":integer" not in labels(fields <> "type(")
    assert "auto" in labels(calculations <> "calculate :result, ")
    refute "auto" in labels(calculations <> "calculate :result, (array, ")
    refute "auto" in labels(root <> "    attributes do\n        attribute :title, ")
  end

  test "completes declarations and types inside grouped inline blocks" do
    root = "spark 1\nresource Example.Post do\n"

    assert "attribute" in labels(root <> "    attributes(do: (uuid_primary_key :id; ")
    assert "string" in labels(root <> "    attributes do: (\n        attribute :title, ")
  end

  test "suggests types inside array descriptors only when they are used as types" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    "

    for suffix <- [
          "attribute :statuses, (array, ",
          "attribute :statuses, (array, (array, "
        ] do
      suggestions =
        Completion.items(prefix <> suffix, [], %{}, fn ->
          ["spark 1\nenum Example.Status values: [draft]"]
        end)

      assert "Example.Status" in Enum.map(suggestions, & &1.label)
      assert "string" in Enum.map(suggestions, & &1.label)
    end

    assert "string" in labels("spark 1\nnew_type Example.List subtype_of: (array, ")
    assert "string" in labels("spark 1\nnew_type Example.List do\n  subtype_of (array, ")
    assert [] == labels(prefix <> "attribute :example, :tuple, default: (array, ")
  end

  test "suggests embedded resource types and excludes persisted resources" do
    source = """
    spark 1
    resource Example.EmbeddedDirect do
        storage embedded
    end
    resource Example.EmbeddedOptions do
        use_options data_layer: :embedded
    end
    resource Example.Incomplete do
        attributes do
            attribute :values, (array,
        end
    end
    resource Example.EmbeddedBlock do
        dsl do
            use_options do data_layer embedded end
        end
    end
    resource Example.Persisted do
        domain Example
        storage ets
    end
    """

    items =
      Completion.items("spark 1\nnew_type Example.Values subtype_of: (array, ", [], %{}, fn ->
        [source]
      end)

    labels = Enum.map(items, & &1.label)
    assert "Example.EmbeddedDirect" in labels
    assert "Example.EmbeddedOptions" in labels
    assert "Example.EmbeddedBlock" in labels
    refute "Example.Persisted" in labels
  end

  test "suggests embedded types inherited from resource fragments across Spark sources" do
    fragments = """
    spark 1
    fragment Example.Config for resource do
        use_options do fragments [Example.EmbedFields] end
    end
    fragment Example.EmbedFields for resource do
        use_options data_layer: :embedded
    end
    fragment Example.Cycle for resource do
        use_options fragments: [Example.Cycle]
    end
    """

    resources = """
    spark 1
    resource Example.Inherited do
        use_options fragments: [Example.Config]
    end
    resource Example.Cyclic do
        use_options fragments: [Example.Cycle]
    end
    """

    suggestions =
      Completion.items("spark 1\nnew_type Example.List subtype_of: (array, ", [], %{}, fn ->
        [resources, fragments]
      end)

    assert "Example.Inherited" in Enum.map(suggestions, & &1.label)
    refute "Example.Cyclic" in Enum.map(suggestions, & &1.label)
  end

  test "distinguishes a block option from an inline option" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    attribute :title, :string"

    assert %{insertText: "allow_nil? "} =
             Enum.find(Completion.items(prefix <> " do\n      "), &(&1.label == "allow_nil?"))

    assert %{insertText: "allow_nil?: "} =
             Enum.find(Completion.items(prefix <> ", "), &(&1.label == "allow_nil?"))
  end

  test "suggests boolean values for inline and block options" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    attribute :title, :string"
    assert labels(prefix <> ", allow_nil?: ") == ["false", "true"]
    assert labels(prefix <> " do\n      allow_nil? ") == ["false", "true"]
    assert labels(prefix <> ", unknown: ") == []
    assert labels(prefix <> ", description: \"") == []
  end

  test "suggests alternatives declared in the option schema" do
    prefix = "spark 1\nresource Example.Post do\n  actions do\n    read :list do\n      "

    assert labels(prefix <> "pagination countable: ") == [":by_default", "false", "true"]

    assert labels(prefix <> "pagination do\n        countable ") == [
             ":by_default",
             "false",
             "true"
           ]

    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    attribute :title, :string"

    assert labels(prefix <> ", filterable?: ") == [":simple_equality", "false", "true"]

    assert "countable" in labels(
             "spark 1\nresource Example.Post do\n  actions do\n    read :list do\n      pagination "
           )
  end

  test "suggests execution options and values inside the section block" do
    domain = "spark 1\ndomain Example.Blog do\n"
    section = domain <> "  execution do\n    "

    assert "timeout" in labels(section)
    assert "trace_name" in labels(section)
    items = Completion.items(section <> "timeout ")
    assert %{insertText: ":infinity"} = Enum.find(items, &(&1.label == ":infinity"))

    refute Enum.any?(items, &(&1.label == ":timer.seconds"))

    assert [] == labels(domain <> "  execution ")
    assert [] == labels(domain <> "  execution([")
    assert [] == labels(domain <> "  execution timeout: ")
  end

  test "suggests host-specific use options and their values" do
    resource = "spark 1\nresource Example.Post do\n  "
    domain = "spark 1\ndomain Example do\n  "
    fragment = "spark 1\nfragment Example.PostFields for resource do\n  "

    assert %{insertText: "use_options do\n\t$0\nend"} =
             Enum.find(Completion.items(resource), &(&1.label == "use_options"))

    assert "data_layer" in labels(resource <> "use_options ")
    assert "data_layer" in labels(fragment <> "use_options do\n    ")
    refute "data_layer" in labels(domain <> "use_options do\n    ")
    assert "validate_config_inclusion?" in labels(domain <> "use_options do\n    ")
    assert labels(resource <> "use_options primary_read_warning?: ") == ["false", "true"]
  end

  test "only offers sections for an explicitly selected or inherited data layer" do
    prefix = "spark 1\nresource Example.Post do\n  domain Example.Blog\n  "

    fragments = """
    spark 1
    fragment Example.Indexed for resource do
      use_options data_layer: Ash.DataLayer.Ets
    end
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix, [], %{}, fn -> [fragments] end)
      |> Enum.map(& &1.label)
    end

    assert "ets" in labels.("")
    assert "mnesia" in labels.("")

    for selection <- ["storage ets", "use_options fragments: [Example.Indexed]"] do
      assert "ets" in labels.(selection <> "\n  ")
      refute "mnesia" in labels.(selection <> "\n  ")
    end
  end

  test "suggests storage choices and the native timestamps helper" do
    resource = "spark 1\nresource Example.Post do\n  "
    assert labels(resource <> "storage ") == ["embedded", "ets", "mnesia", "simple"]

    attributes = resource <> "attributes do\n    "

    assert %{insertText: "timestamps($0)", insertTextFormat: 2} =
             Enum.find(Completion.items(attributes), &(&1.label == "timestamps"))

    assert "public?" in labels(attributes <> "timestamps(")
    assert "string" in labels(attributes <> "attribute :title, ")
  end

  test "inserts parentheses for built-in policy checks, changes, and validations" do
    resource = "spark 1\nresource Example.Post do\n"

    assert %{insertText: "always()"} =
             Enum.find(
               Completion.items(resource <> "policies do\n  policy "),
               &(&1.label == "always")
             )

    for {declaration, helper} <- [{"validate ", "present"}, {"change ", "relate_actor"}] do
      prefix = resource <> "actions do\n  create :publish do\n    " <> declaration

      assert %{insertText: text, insertTextFormat: 2} =
               Enum.find(Completion.items(prefix), &(&1.label == helper))

      assert text == helper <> "($0)"
    end
  end

  test "built-in helper arguments complete attributes, action arguments, and relationships by position" do
    prefix =
      """
      spark 1
      alias Ash.Resource.Validation.Builtins, as: Checks
      resource Example.Post do
        domain Example.Blog
        use_options fragments: [Example.BodyFields]
        attributes do
          attribute :title, :string
        end
        relationships do
          belongs_to :owner, Example.User
        end
        actions do
          create :publish do
            argument :confirmation, :string
      """ <> "      "

    fragment = """
    spark 1
    fragment Example.BodyFields for resource do
      attributes do
        attribute :body, :string
      end
    end
    """

    labels = fn declaration ->
      Completion.items(prefix <> declaration, [], %{}, fn -> [fragment] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("validate present(") == [":body", ":confirmation", ":owner_id", ":title"]

    assert labels.("validate Checks.present([:title, :") == [
             ":body",
             ":confirmation",
             ":owner_id"
           ]

    assert labels.("validate negate(absent(") == [":body", ":confirmation", ":owner_id", ":title"]

    assert labels.("validate confirm(:title, ") == [
             ":body",
             ":confirmation",
             ":owner_id",
             ":title"
           ]

    assert labels.("change relate_actor(") == [":owner"]
    assert labels.("change set_attribute(") == [":body", ":owner_id", ":title"]
    refute ":title" in labels.("change set_attribute(:title, ")
    assert labels.("change manage_relationship(") == [":confirmation"]
    assert [":owner" | options] = labels.("change manage_relationship(:confirmation, ")
    assert "type" in options
    assert "value_is_key" in options
    assert labels.("change manage_relationship(:confirmation, :") == [":owner"]

    assert labels.("change relate_actor(:owner), where: [changing(") ==
             [":body", ":owner", ":owner_id", ":title"]
  end

  test "built-in validations complete the inputs of their action type" do
    prefix = """
    spark 1
    resource Example.Article do
      attributes do
        attribute :title, :string
      end
      actions do
    """

    for {declaration, expected} <- [
          {"read :search", [":term"]},
          {"action :search, :string", [":term"]},
          {"create :search", [":term", ":title"]}
        ],
        helper <- [
          "present(",
          "absent([:",
          "confirm(:term, ",
          "string_length(",
          "byte_size(",
          "one_of(",
          "match(",
          "compare(",
          "numericality(",
          "compare(:term, is_equal: :",
          "numericality(:term, less_than: {:ref, :"
        ] do
      source =
        prefix <>
          "    #{declaration} do\n      argument :term, :string\n      validate " <> helper

      assert Completion.items(source) |> Enum.map(& &1.label) == expected
    end
  end

  test "shared pipeline validation operands complete fields that each caller can supply" do
    fragment = """
    spark 1
    fragment Example.SharedCheck for resource do
      pipelines do
        pipeline :check do
          validate present([:shared, :CURSOR])
        end
      end
    end
    """

    resources = """
    spark 1
    resource Example.Post do
      use_options fragments: [Example.SharedCheck]
      attributes do
        attribute :shared, :string
        attribute :visible, :boolean
        attribute :write_only, :string
      end
      actions do
        create :publish do
          pipe_through :check
        end
      end
    end

    resource Example.Note do
      use_options fragments: [Example.SharedCheck]
      actions do
        read :search do
          argument :shared, :string
          argument :visible, :boolean
          argument :read_only, :string
          pipe_through :check
        end
      end
    end
    """

    for {call, expected} <- [
          {"present([:shared, :CURSOR])", [":visible"]},
          {"compare(:CURSOR, is_equal: true)", [":shared", ":visible"]},
          {"numericality(:shared, is_not_equal: {:ref, :CURSOR})", [":shared", ":visible"]},
          {"compare(:shared, is_equal: :CURSOR)", [":shared", ":visible"]}
        ] do
      [prefix, suffix] =
        fragment |> String.replace("present([:shared, :CURSOR])", call) |> String.split("CURSOR")

      assert Completion.items(prefix, [], %{}, fn -> [resources] end, prefix <> suffix)
             |> Enum.map(& &1.label) == expected
    end
  end

  test "resource-wide presence completion follows action types, guards, and skipped validations" do
    source = """
    spark 1
    resource Example.GlobalChecks do
      attributes do
        attribute :title, :string
      end
      validations do
        validate present(:CURSOR) OPTIONS
      end
      actions do
        defaults [:create]
        read :search do
          argument :common, :string
          argument :term, :string
        end
        read :browse do
          argument :common, :string
          argument :page, :integer
        end
        read :ignored do
          skip_global_validations? true
        end
        update :publish do
          argument :common, :string
        end
        destroy :archive do
          soft? true
          argument :archival_reason, :string
        end
      end
    end
    """

    for {options, expected} <- [
          {"", [":title"]},
          {", on: :read", [":common"]},
          {", on: [:read, :update], where: negate(action_is(:archive))", [":common"]},
          {", on: :read, where: action_is(:search)", [":common", ":term"]},
          {"do\n      on [:read]\n      where negate(action_is(:browse))\n    end",
           [":common", ":term"]},
          {", on: :update, where: action_is(:archive)", [":title"]},
          {", on: :destroy, where: action_is(:archive)", [":archival_reason", ":title"]},
          {", on: :action", []}
        ] do
      for call <- [
            "present(:CURSOR)",
            "compare(:CURSOR, is_nil: false)",
            "numericality(:common, greater_than: {:ref, :CURSOR})"
          ] do
        [prefix, suffix] =
          source
          |> String.replace("present(:CURSOR)", call)
          |> String.replace("OPTIONS", options)
          |> String.split("CURSOR")

        assert Completion.items(prefix, [], %{}, fn -> [] end, prefix <> suffix)
               |> Enum.map(& &1.label) == expected
      end
    end
  end

  test "argument-only validations complete the inputs of every applicable caller" do
    source = """
    spark 1
    resource Example.SharedArguments do
      attributes do attribute :title, :string end
      DECLARATION
      actions do
        read :search do
          argument :status, :string
          argument :search_only, :string
        end
        read :browse do
          argument :status, :string
        end
        read :skips do
          skip_global_validations? true
        end
        update :publish do
          argument :status, :string
          argument :publish_only, :string
        end
      end
    end
    """

    for {declaration, expected} <- [
          {"validations do validate CHECK, on: :read end", [":status"]},
          {"validations do validate CHECK, on: [:read, :update] end", [":status"]},
          {"validations do validate CHECK, on: :read, where: action_is(:search) end",
           [":search_only", ":status"]},
          {"validations do validate CHECK, on: :read, where: action_is(:skips) end", []},
          {"preparations do prepare build(limit: 1), where: [action_is(:search), CHECK] end",
           [":search_only", ":status"]},
          {~s|changes do change set_attribute(:title, "draft"), on: :update, where: CHECK end|,
           [":publish_only", ":status"]}
        ],
        check <- [
          "argument_equals(:CURSOR, :published)",
          "argument_does_not_equal(:CURSOR, :draft)",
          "argument_in(:CURSOR, [:published, :draft])"
        ] do
      [prefix, suffix] =
        source
        |> String.replace("DECLARATION", declaration)
        |> String.replace("CHECK", check)
        |> String.split("CURSOR")

      assert Completion.items(prefix, [], %{}, fn -> [] end, prefix <> suffix)
             |> Enum.map(& &1.label) == expected,
             declaration <> " " <> check
    end
  end

  test "shared validation completion follows the where guards preceding the cursor" do
    source = """
    spark 1
    resource Example.OrderedArguments do
      attributes do attribute :title, :string end
      DECLARATION
      actions do
        read :search do
          argument :shared, :string
          argument :search_only, :string
          INVOCATION
        end
        read :browse do
          argument :shared, :string
          BROWSE_INVOCATION
        end
      end
    end
    """

    for {declaration, invocation, browse, expected} <- [
          {"validations do validate present(:shared), where: [present(:CURSOR), action_is(:search)], on: :read end",
           "", "", [":shared"]},
          {"validations do validate present(:shared), where: [action_is(:search), present(:CURSOR)], on: :read end",
           "", "", [":search_only", ":shared"]},
          {"validations do validate present(:CURSOR), on: :read, where: action_is(:search) end",
           "", "", [":search_only", ":shared"]},
          {"preparations do prepare build(limit: 1), where: [all([action_is(:search), present(:CURSOR)])] end",
           "", "", [":shared"]},
          {"preparations do prepare build(limit: 1) do\n      where [action_is(:search), present(:CURSOR)]\n    end end",
           "", "", [":search_only", ":shared"]},
          {"pipelines do pipeline :checks do validate present(:shared), where: [present(:CURSOR), action_is(:search)] end end",
           "pipe_through :checks", "pipe_through :checks", [":shared"]},
          {"pipelines do pipeline :checks do validate present(:shared), where: [action_is(:search), present(:CURSOR)] end end",
           "pipe_through :checks", "pipe_through :checks", [":search_only", ":shared"]},
          {"pipelines do pipeline :checks do validate present(:shared), where: [present(:CURSOR), action_is(:search)] end end",
           "pipe_through :checks", "pipe_through :checks, where: action_is(:search)",
           [":search_only", ":shared"]}
        ] do
      [prefix, suffix] =
        source
        |> String.replace("DECLARATION", declaration)
        |> String.replace("BROWSE_INVOCATION", browse)
        |> String.replace("INVOCATION", invocation)
        |> String.split("CURSOR")

      labels =
        Completion.items(prefix, [], %{}, fn -> [] end, prefix <> suffix)
        |> Enum.map(& &1.label)

      assert labels == expected
    end
  end

  test "resource-wide presence in a fragment uses actions from known hosts and compiled fragments" do
    fragment = """
    spark 1
    fragment Example.SharedReadValidation for resource do
      validations do
        validate absent(:CURSOR), on: :read, where: action_is(:with_required_argument)
      end
    end
    """

    resources = """
    spark 1
    resource Example.Search do
      use_options fragments: [Example.SharedReadValidation, #{inspect(CompiledFields)}]
    end

    resource Example.Note do
      use_options fragments: [Example.SharedReadValidation]
      actions do
        read :with_required_argument do
          argument :term, :string
          argument :format, :string
        end
      end
    end
    """

    [prefix, suffix] = String.split(fragment, "CURSOR")

    assert Completion.items(prefix, [], %{}, fn -> [resources] end, prefix <> suffix)
           |> Enum.map(& &1.label) == [":term"]
  end

  test "action_is completes native actions in validations and conditional guards" do
    project = """
    spark 1
    fragment Example.SharedActions for resource do
      actions do read :visible end
    end
    """

    source = """
    spark 1
    alias Ash.Resource.Validation.Builtins, as: Checks
    resource Example.Post do
      use_options fragments: [Example.SharedActions]
      actions do
        defaults [:read, :create]
        update :publish do
    """

    labels = fn suffix ->
      Completion.items(source <> suffix, [], %{}, fn -> [project] end) |> Enum.map(& &1.label)
    end

    assert labels.("validate action_is(") == [":create", ":publish", ":read", ":visible"]

    assert labels.("change set_attribute(:title, \"draft\"), where: [Checks.action_is([:read, :") ==
             [":create", ":publish", ":visible"]

    assert labels.("validate negate(action_is(:") == [":create", ":publish", ":read", ":visible"]

    fragment =
      """
      spark 1
      fragment Example.Checks for resource do
        validations do
      """ <> "    validate action_is(["

    consumers = """
    spark 1
    fragment Example.Nested for resource do
      use_options fragments: [Example.Checks]
    end
    resource Example.Post do
      use_options fragments: [Example.Nested]
      actions do defaults [:read] end
    end
    resource Example.Comment do
      use_options fragments: [Example.Checks]
      actions do update :revise do end end
    end
    resource Example.Unrelated do
      actions do destroy :remove do end end
    end
    """

    assert Completion.items(fragment, [], %{}, fn -> [consumers] end)
           |> Enum.map(& &1.label) == [":read", ":revise"]
  end

  test "policy helpers complete relationship paths and eligible read actions on the destination" do
    source =
      """
      spark 1
      alias Ash.Policy.Check.Builtins, as: Checks

      resource Example.Account do
        relationships do
          belongs_to :owner, Example.User
        end
        actions do
          defaults [:read]
          read :visible
          read :by_token do
            argument :token, :string, allow_nil?: false
          end
          create :secret
        end
      end

      resource Example.User do
        actions do
          read :public_profile
        end
      end

      resource Example.Post do
        relationships do
          belongs_to :account, Example.Account
        end
        policies do
          policy always() do
      """ <> "      authorize_if "

    labels = fn suffix -> Completion.items(source <> suffix) |> Enum.map(& &1.label) end

    assert labels.("relates_to_actor_via(") == [":account"]
    assert labels.("Checks.relates_to_actor_via([:account, :") == [":owner"]
    assert labels.("can_read(:account, action: ") == [":read", ":visible"]
    assert labels.("can_read([:account, :owner], action: ") == [":public_profile"]
    assert labels.("can_read([:account, :") == [":owner"]
    assert labels.("can_read([:missing, :") == []
    assert labels.("changing_relationships([:") == [":account"]
  end

  test "policy checks complete selectable fields and loading paths in the current resource" do
    source =
      """
      spark 1
      alias Ash.Policy.Check.Builtins, as: Checks

      resource Example.Comment do
        attributes do attribute :body, :string end
        relationships do belongs_to :author, Example.User end
      end

      resource Example.User do
        attributes do attribute :name, :string end
      end

      resource Example.Post do
        attributes do attribute :title, :string end
        calculations do calculate :size, :integer, expr(string_length(title)) end
        relationships do has_many :comments, Example.Comment end
        policies do
          policy always() do
      """ <> "      forbid_if "

    labels = fn helper -> Completion.items(source <> helper) |> Enum.map(& &1.label) end

    assert labels.("selecting(") == [":comments", ":size", ":title"]
    assert labels.("Checks.loading(:") == [":comments", ":size", ":title"]
    assert labels.("loading([:comments, :") == [":author", ":author_id", ":body"]
    assert labels.("loading([:comments, :author, :") == [":name"]
    assert labels.("loading([:unknown, :") == []
  end

  test "policy loading follows embedded attributes, arrays and declared new types" do
    source =
      """
      spark 1
      resource Example.Address do
        storage embedded
        attributes do attribute :zip, :string end
      end

      new_type Example.AddressType do
        subtype_of Example.Address
      end

      resource Example.Post do
        attributes do
          attribute :address, Example.Address
          attribute :history, {:array, Example.AddressType}
          attribute :external, #{inspect(CompiledCalculation)}
          attribute :opaque, :map
        end
        policies do
          policy always() do
      """ <> "      forbid_if "

    labels = fn helper -> Completion.items(source <> helper) |> Enum.map(& &1.label) end

    assert labels.("loading([:address, :") == [":zip"]
    assert labels.("loading([:history, :") == [":zip"]
    assert labels.("loading([:external, :") == [":label"]
    assert labels.("loading([:opaque, :") == []
  end

  test "relating_to_actor only completes belongs_to relationships from the current resource" do
    project = """
    spark 1
    resource Example.Post do
      relationships do
        belongs_to :author, Example.User
        has_one :review, Example.Review
        has_many :comments, Example.Comment
      end
    end
    """

    prefix =
      """
      spark 1
      alias Ash.Policy.Check.Builtins, as: Checks
      domain Example do
        policies do
          policy resource(Example.Post) do
      """ <> "      authorize_if "

    labels = fn helper ->
      Completion.items(prefix <> helper, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("Checks.relating_to_actor(") == [":author"]
    assert labels.("changing_relationship(") == [":author", ":comments", ":review"]

    compiled =
      """
      spark 1
      fragment Example.Policies for domain do
        policies do
          policy resource(Ash.Test.Support.PolicyField.Post) do
      """ <> "      authorize_if relating_to_actor("

    assert Enum.map(Completion.items(compiled), & &1.label) == [":reporter", ":representative"]
  end

  test "policy checks complete the named relationship source and the owning create actions" do
    project = """
    spark 1
    resource Example.Account do
      domain Example
      storage ets
      relationships do
        has_many :projects, Example.Project
        has_many :posts, Example.Post
      end
      actions do create :open_account do end end
    end
    """

    prefix = """
    spark 1
    alias Example.Account, as: Source
    resource Example.Post do
      domain Example
      actions do
        defaults [read, create]
        create :publish do end
        update :retitle do end
      end
      policies do
        policy always() do
    """

    labels = fn tail ->
      Completion.items(prefix <> tail, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert "Example.Account" in labels.("      authorize_if accessing_from(")
    assert labels.("      authorize_if accessing_from(Source, :") == [":posts", ":projects"]
    assert labels.("      authorize_if just_created_with_action(:") == [":create", ":publish"]

    policy = String.replace_suffix(prefix, "    policy always() do\n", "")

    assert labels(policy <> "    policy action([:create, :") == [":publish", ":read", ":retitle"]

    assert labels(policy <> "    policy action_type([:read, :") == [
             ":action",
             ":create",
             ":destroy",
             ":update"
           ]

    resources =
      Completion.items(policy <> "    policy resource([Example.Post, ", [], %{}, fn ->
        [project]
      end)
      |> Enum.map(& &1.label)

    assert "Example.Account" in resources
    refute "Example.Post" in resources

    domain = """
    spark 1
    domain Example do
      policies do
        policy [resource([Example.Account, Example.Post]), action(:
    """

    completed_post = policy <> "  end\nend\n"

    assert Completion.items(String.trim_trailing(domain), [], %{}, fn ->
             [project, completed_post]
           end)
           |> Enum.map(& &1.label) == [
             ":create",
             ":open_account",
             ":publish",
             ":read",
             ":retitle"
           ]
  end

  test "domain policies complete actions from explicit, inferred, and inherited registrations" do
    project = """
    spark 1
    domain Example do
      use_options fragments: [Example.Outer]
      resources do resource Example.Explicit end
      policies do policy always() do authorize_if always() end end
    end
    fragment Example.Outer for domain do
      use_options fragments: [Example.Inner]
    end
    fragment Example.Inner for domain do
      resources do resource Example.Inherited end
    end
    resource Example.Explicit do
      domain Example external
      actions do create :explicit_action do end end
    end
    resource Example.Inherited do
      domain Example external
      actions do create :inherited_action do end end
    end
    resource Example.Inferred do
      dsl do domain Example end
      actions do create :inferred_action do end end
    end
    resource Example.Embedded do
      domain Example
      use_options fragments: [Example.EmbeddedStorage]
      actions do create :embedded_action do end end
    end
    fragment Example.EmbeddedStorage for resource do
      use_options data_layer: embedded
    end
    resource Example.Unregistered do
      domain Example external
      actions do create :unregistered_action do end end
    end
    """

    for root <- ["domain Example do", "fragment Example.Inner for domain do"] do
      prefix = "spark 1\n#{root}\n  policies do\n    policy action(:"
      items = Completion.items(prefix, [], %{}, fn -> [project] end)

      assert Enum.map(items, & &1.label) == [
               ":explicit_action",
               ":inferred_action",
               ":inherited_action"
             ]
    end
  end

  test "signal_in completes signal modules and their declared and inherited signals" do
    project = """
    spark 1
    signals Example.Events do
      use_options fragments: [Example.EventsFragment]
      signals do signal :started end
    end
    fragment Example.EventsFragment for signals do
      signals do signal :relayed end
    end
    signals Example.OtherEvents do
      signals do signal :unrelated end
    end
    """

    prefix = """
    spark 1
    domain Example.Domain do
      policies do
        policy always() do
    """

    labels = fn tail ->
      Completion.items(prefix <> tail, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert "Example.Events" in labels.("      authorize_if signal_in(")
    assert labels.("      authorize_if signal_in(Example.Events, :") == [":relayed", ":started"]

    assert labels.(
             "      authorize_if Ash.Policy.Check.Builtins.signal_in(Example.OtherEvents, :"
           ) ==
             [":unrelated"]
  end

  test "code interfaces complete actions and calculations for their target resource" do
    inventory = """
    spark 1
    resource Example.Post do
      domain Example.Blog
      storage ets
      use_options fragments: [Example.SharedInterfaces]
      actions do
        defaults [:read, create: [:title]]
        update :republish
      end
    end
    fragment Example.SharedInterfaces for resource do
      actions do update :promote end
      calculations do calculate :headline, :string, expr("headline") end
    end
    resource Example.Draft do
      actions do read :unrelated end
      calculations do calculate :unrelated, :string, expr("draft") end
    end
    """

    matches = fn prefix, sources ->
      Completion.items(prefix, [], %{}, fn -> sources end) |> Enum.map(& &1.label)
    end

    resource = """
    spark 1
    resource Example.Post do
      use_options fragments: [Example.SharedInterfaces]
      actions do
        defaults [:read, create: [:title]]
        update :republish
      end
      code_interface do
    """

    domain = """
    spark 1
    domain Example.Blog do
      resources do
        resource Example.Post do
    """

    fragment =
      String.replace(domain, "domain Example.Blog", "fragment Example.BlogInterfaces for domain")

    namespaced =
      String.replace(
        domain,
        "resource Example.Post do",
        "resource Example.Post do\n      namespace Posts"
      )

    compiled = String.replace(domain, "resource Example.Post", "resource Ash.Test.Flow.Org")

    for prefix <- [resource, domain, fragment, namespaced] do
      for ending <- ["define :publish do\n  action ", "define :publish, action: :"] do
        assert matches.(prefix <> ending, [inventory]) == [
                 ":create",
                 ":promote",
                 ":read",
                 ":republish"
               ]
      end

      for ending <- [
            "define_calculation :render do\n  calculation :",
            "define_calculation :render, calculation: "
          ] do
        assert matches.(prefix <> ending, [inventory]) == [":headline"]
      end
    end

    assert ":read" in matches.(compiled <> "define :lookup, action: ", [])
  end

  test "code interfaces in a shared resource fragment complete options valid for every host" do
    document = File.read!(Path.join([__DIR__, "fixtures", "shared_interfaces.spark"]))

    [_, fragment] =
      String.split(document, "fragment SparkExamples.SharedInterface.Interfaces", parts: 2)

    [prefix, _] = String.split(fragment, "  code_interface do\n", parts: 2)

    prefix =
      "spark 1\nfragment SparkExamples.SharedInterface.Interfaces" <>
        prefix <> "  code_interface do\n"

    labels = fn statement ->
      Completion.items(prefix <> statement, [], %{}, fn -> [document] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("define :browse, action: :") == [":create", ":read"]
    assert labels.("define_calculation :render, calculation: :") == [":caption"]
    assert labels.("define :publish, action: :create, args: [:") == [":title"]
    assert labels.("define :browse, action: :read, get_by_identity: :") == [":unique_title"]
    assert ":title" in labels.("define :browse, action: :read, get_by: [:")
    refute ":article_only" in labels.("define :browse, action: :read, get_by: [:")
    assert "query" in labels.("define :browse, action: :read, default_options: [")

    fields = labels.("define :browse, action: :read, default_options: [query: [select: [:")
    assert ":title" in fields
    refute ":article_only" in fields
    refute ":note_only" in fields
  end

  test "shared interface completion follows an intermediate compiled Spark fragment" do
    fixture = File.read!(Path.join([__DIR__, "fixtures", "shared_interfaces.spark"]))

    fixture =
      String.replace(fixture, "SparkExamples.SharedInterface", "SparkExamples.CompiledInterface")

    marker = "fragment SparkExamples.CompiledInterface.Middle"
    [resources, fragments] = String.split(fixture, marker, parts: 2)

    modules =
      [{"compiled_interfaces.spark", "spark 1\n" <> marker <> fragments}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string()

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    leaf = "fragment SparkExamples.CompiledInterface.Interfaces"
    [_, children] = String.split(fragments, leaf, parts: 2)
    document = resources <> leaf <> children
    [prefix, _] = String.split(document, "define :publish, action: :create", parts: 2)

    items =
      Completion.items(
        prefix <> "define :publish, action: :",
        [],
        %{},
        fn -> [document] end,
        document
      )

    assert Enum.map(items, & &1.label) == [":create", ":read"]
  end

  test "interface arguments complete accepted inputs, custom inputs, and calculation bindings" do
    resource = """
    spark 1
    resource Example.Post do
      domain Example.Blog
      storage ets
      use_options fragments: [Example.SharedCalculations]
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :other, :string, public?: true
      end
      actions do
        defaults [:read]
        create :publish do
          accept [:title]
          argument :format, :string
        end
        read :search do
          argument :title, :string
          argument :format, :string
        end
      end
    end
    fragment Example.SharedCalculations for resource do
      identities do identity :unique_title, [:title] end
      calculations do
        calculate :headline, :string, expr(title <> arg(:suffix)) do
          argument :suffix, :string
          argument :title, :string
        end
      end
    end
    """

    domain = """
    spark 1
    fragment Example.BlogInterfaces for domain do
      resources do
        resource Example.Post do
    """

    args = domain <> "    define :publish_post do\n      args ["

    document =
      args <>
        """
        :format]
                action :publish
                custom_input :body, :map do
                  transform to: :title, using: implementation(extract_title)
                end
              end
            end
          end
        end
        """

    labels = fn prefix, full ->
      Completion.items(prefix, [], %{}, fn -> [resource] end, full) |> Enum.map(& &1.label)
    end

    assert labels.(args, document) == [":body", ":format", ":title"]
    assert labels.(args <> "{:optional, :", document) == [":body", ":format", ":title"]
    assert labels.(domain <> "define :publish, args: [:title, :", nil) == [":format"]

    assert labels.(domain <> "define :find, action: :search, get_by_identity: :", nil) ==
             [":unique_title"]

    assert labels.(
             domain <> "define :find, action: :search, get_by_identity: :unique_title, args: [",
             nil
           ) == [":format"]

    assert labels.(domain <> "define :find, action: :search, get_by: :title, args: [", nil) ==
             [":format"]

    calculation = domain <> "define_calculation :render, calculation: :headline, args: ["
    assert labels.(calculation <> "{:arg, :", nil) == [":suffix", ":title"]

    assert labels.(calculation <> "{:ref, :title}, {:optional, {:arg, :", nil) == [
             ":suffix",
             ":title"
           ]

    assert labels.(calculation <> "{:ref, :title}, {:ref, :", nil) == [
             ":headline",
             ":id",
             ":other"
           ]

    assert ":_record" in labels.(calculation, nil)
    assert ":suffix" in labels.(calculation, nil)
  end

  test "interface lookup completion follows the selected action and resource" do
    resource = """
    spark 1
    resource Example.LookupArticle do
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :slug, :string, filterable?: :simple_equality
        attribute :locale, :string
        attribute :hidden, :string, filterable?: false
      end
      calculations do
        calculate :lower_slug, :string, expr(string_downcase(slug))
      end
      relationships do
        belongs_to :author, Example.Author, define_attribute?: false
      end
      actions do
        defaults [read, create: [:slug]]
      end
    end
    """

    domain = """
    spark 1
    domain Example.Articles do
      resources do
        resource Example.LookupArticle do
    """

    project = fn -> [resource] end

    labels = fn prefix, document ->
      Enum.map(Completion.items(prefix, [], %{}, project, document), & &1.label)
    end

    assert labels.(domain <> "define :read, get_by: :", nil) == ~w(:id :locale :lower_slug :slug)

    assert labels.(domain <> "define :find, action: :read, get_by: [:slug, :", nil) ==
             ~w(:id :locale :lower_slug)

    assert labels.(domain <> "define :create, get_by: :", nil) == []

    local = String.replace_suffix(resource, "end\n", "  code_interface do\n")

    assert labels.(local <> "define :read do\nget_by :", nil) ==
             ~w(:id :locale :lower_slug :slug)

    prefix = domain <> "define :find do\nget_by [:"
    document = prefix <> "slug]\naction :read\nend\nend\nend\nend"
    assert labels.(prefix, document) == ~w(:id :locale :lower_slug :slug)
  end

  test "default interface options complete according to the action and nested schema" do
    resource = """
    spark 1
    resource Example.DefaultPost do
      domain Example.Defaults
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [read, create: []] end
    end
    """

    root = """
    spark 1
    domain Example.Defaults do
      resources do
        resource Example.DefaultPost do
    """

    items = fn suffix ->
      Completion.items(root <> suffix, [], %{}, fn -> [resource] end)
      |> Enum.map(& &1.label)
    end

    read = items.("define :read, default_options: [authorize?: true, ")
    assert "query" in read
    assert "stream_options" in read
    refute "bulk_options" in read
    refute "authorize?" in read

    assert items.("define :read do\ndefault_options [page: [count: ") == ~w(true false)
    query = items.("define :read do\ndefault_options [query: [limit: 1, ")
    assert "sort" in query
    refute "limit" in query
    assert "batch_size" in items.("define :read, default_options: [stream_options: [")
    assert "return_records?" in items.("define :create, default_options: [bulk_options: [")
    refute "stream_options" in items.("define :create, default_options: [")
  end

  test "default query options complete fields, filters, and loads in the interface resource" do
    resource = """
    spark 1
    resource Example.DefaultNote do
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :status, :atom, public?: true, constraints: [one_of: [:draft, :published]]
        attribute :secret, :string, sortable?: false
      end
      relationships do
        belongs_to :author, Example.DefaultAuthor
      end
      actions do defaults [read, create: []] end
    end
    resource Example.DefaultAuthor do
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :display_name, :string
      end
    end
    """

    domain = """
    spark 1
    domain Example.DefaultNotes do
      resources do
        resource Example.DefaultNote do
    """

    local = resource |> String.split("end\nresource Example.DefaultAuthor", parts: 2) |> hd()

    for root <- [domain, local <> "code_interface do\n"] do
      labels = fn options ->
        Completion.items(root <> options, [], %{}, fn -> [resource] end) |> Enum.map(& &1.label)
      end

      sort = labels.("define :read do\n  default_options [query: [sort: [")
      assert "title" in sort
      refute "secret" in sort

      assert "display_name" in labels.("define :read, default_options: [query: [sort: [author.")
      assert ":secret" in labels.("define :read, default_options: [query: [select: [:")
      assert ":display_name" in labels.("define :read, default_options: [load: [author: [:")
      assert ":author" in labels.("define :read, default_options: [stream_options: [load: [:")

      assert labels.("define :read, default_options: [query: [filter: [status: :") ==
               [":draft", ":published"]

      assert labels.("define :read, default_options: [query: [filter: expr(status == :") ==
               [":draft", ":published"]

      aggregate =
        labels.(
          "define :read, default_options: [query: [aggregate: {:matches, :count, :author, " <>
            "[query: [filter: expr(contains("
        )

      assert "display_name" in aggregate
      refute "title" in aggregate

      assert "title" in labels.("define :read, default_options: [query: [filter_input: [")
      refute "secret" in labels.("define :read, default_options: [query: [filter_input: [")
      assert labels.("define :create, default_options: [query: [sort: [") == []
    end
  end

  test "finite list options complete from the native schema and skip supplied values" do
    resource = """
    spark 1
    resource Example.Functions do
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [read, update: []] end
      code_interface do
    """

    labels = fn suffix ->
      Completion.items(resource <> suffix) |> Enum.map(& &1.label) |> Enum.sort()
    end

    assert labels.("define :read, functions: [") == ~w(:action :action! :can :can? :subject)
    assert labels.("define :read do\nfunctions [:action, :") == ~w(:action! :can :can? :subject)
    assert labels.("define :read do\nfunctions [action, :") == ~w(:action! :can :can? :subject)

    assert labels.("define :update do\ndefault_options [bulk_options: [strategy: [:atomic, :") ==
             ~w(:atomic_batches :stream)
  end

  test "code interfaces complete implicit actions of embedded resources" do
    prefix = """
    spark 1
    resource Example.Embedded do
      storage embedded
      attributes do attribute :title, :string, public?: true end
      code_interface do
    """

    names = fn suffix -> Completion.items(prefix <> suffix) |> Enum.map(& &1.label) end

    assert names.("define :save, action: ") == [":create", ":destroy", ":read", ":update"]
    assert ":title" in names.("define :save, action: :create, args: [")
  end

  test "domain policy completion uses the resources selected by enclosing conditions" do
    project = """
    spark 1
    resource Example.Post do
      attributes do
        attribute :title, :string
        attribute :today, :date
      end
      relationships do
        belongs_to :account, Example.Account
        belongs_to :team, Example.Team
      end
    end
    resource Example.Comment do
      attributes do attribute :title, :string end
      relationships do
        belongs_to :account, Example.Account
        belongs_to :post, Example.Post
      end
    end
    resource Example.Account do
      actions do
        defaults [:read]
        read :visible
        read :by_token do
          argument :token, :string, allow_nil?: false
        end
      end
    end
    """

    labels = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [project] end) |> Enum.map(& &1.label)
    end

    domain = "spark 1\ndomain Example.Blog do\n  policies do\n    "
    group = domain <> "policy_group resource([Example.Post, Example.Comment]) do\n      "
    shared = group <> "policy always() do\n        authorize_if "
    narrowed = group <> "policy resource(Example.Post) do\n        authorize_if "

    assert labels.(shared <> "relates_to_actor_via(") == [":account"]
    assert labels.(shared <> "can_read(:account, action: ") == [":read", ":visible"]
    assert labels.(narrowed <> "can_read(") == [":account", ":team"]
    assert labels.(narrowed <> "changing_relationship(") == [":account", ":team"]
    assert labels.(domain <> "policy always() do\n      authorize_if can_read(") == []

    shared_expressions = Completion.items(shared <> "expr(", [], %{}, fn -> [project] end)
    assert "title" in item_labels(shared_expressions, 5)
    assert "today" in item_labels(shared_expressions, 3)
    refute "today" in item_labels(shared_expressions, 5)

    narrowed_expressions = Completion.items(narrowed <> "expr(", [], %{}, fn -> [project] end)
    assert "today" in item_labels(narrowed_expressions, 5)
    assert "team" in item_labels(narrowed_expressions, 5)

    fragment = "spark 1\nfragment Example.Policies for domain do\n  policies do\n    "
    compiled = fragment <> "policy resource(Ash.Test.Flow.Org) do\n      authorize_if "
    assert labels.(compiled <> "can_read(") == [":users"]
    assert labels.(compiled <> "can_read(:users, action: ") == [":read"]
  end

  test "shared resource policies complete actions and fields from their consuming resources" do
    project = File.read!(Path.join([__DIR__, "fixtures", "shared_policies.spark"]))
    [prefix, _] = String.split(project, "    policy action(:create)", parts: 2)

    labels = fn snippet ->
      Completion.items(prefix <> snippet, [], %{}, fn -> [project] end)
      |> Enum.map(& &1.label)
    end

    assert labels.("    policy action(:") == [":create", ":read"]
    assert "title" in labels.("    policy action(:read) do\n      authorize_if expr(")
    refute "article_only" in labels.("    policy action(:read) do\n      authorize_if expr(")
    refute "note_only" in labels.("    policy action(:read) do\n      authorize_if expr(")

    narrowed = "    policy_group resource(SparkExamples.SharedPolicy.Article) do\n      "
    assert labels.(narrowed <> "policy action(:") == [":create", ":preview", ":read"]
    fields = labels.(narrowed <> "policy action(:read) do\n        authorize_if expr(")
    assert "article_only" in fields
    refute "note_only" in fields
  end

  test "field policy selectors complete the allowed field categories and skip primary keys" do
    source = """
    spark 1
    resource Example.FieldPolicyPost do
      attributes do
        uuid_primary_key :id
        attribute :title, :string, public?: true
        attribute :private_note, :string
      end
      calculations do
        calculate :caption, :string, expr(title), public?: true
      end
      aggregates do
        count :comment_count, :comments, public?: true
      end
      relationships do
        has_many :comments, Example.Comment, public?: true
      end
      field_policies do
    """

    for entity <- ["field_policy", "field_policy_bypass"] do
      labels = fn suffix -> Completion.items(source <> suffix) |> Enum.map(& &1.label) end

      assert labels.("    #{entity} :") == ~w(:* :caption :comment_count :title)
      assert labels.("    #{entity} [:title, :") == ~w(:* :caption :comment_count)
      assert labels.("    #{entity} [:*, :") == []

      assert labels.("    private_fields :include\n    #{entity} :") ==
               ~w(:* :caption :comment_count :private_note :title)
    end
  end

  test "field policy selectors in an attached fragment use fields common to its consumers" do
    project = File.read!(Path.join([__DIR__, "fixtures", "shared_policies.spark"]))
    [prefix, _] = String.split(project, "    field_policy_bypass", parts: 2)

    for entity <- ["field_policy", "field_policy_bypass"] do
      items = Completion.items(prefix <> "    #{entity} [:title, :", [], %{}, fn -> [project] end)
      assert Enum.map(items, & &1.label) == ~w(:* :secret)
    end
  end

  test "build completes native query options and selects resource attributes" do
    prefix = """
    spark 1
    resource Example.Prepared do
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do
        calculate :label, :string, expr(title)
      end
      actions do
        read :list do
          prepare build(
    """

    labels = fn body -> Enum.map(Completion.items(prefix <> body), & &1.label) end

    assert labels.("") ==
             Ash.Query.build_opts()
             |> Keyword.keys()
             |> Enum.map(&Atom.to_string/1)
             |> Enum.sort()

    refute "limit" in labels.("limit: 1, ")
    assert labels.("offset: ") == ["nil"]
    assert labels.("select: [:") == [":id", ":title"]
    assert labels.("ensure_selected: [:id, :") == [":title"]
    assert "title" in labels.("distinct: [")
    assert "title" in labels.("filter: [")
  end

  test "built-in helper options come from the native Ash schemas" do
    prefix =
      """
      spark 1
      new_type Example.Version do
        subtype_of :integer
      end

      resource Example.Post do
        attributes do
          uuid_primary_key :id
          attribute :title, :string
          attribute :version, Example.Version
          timestamps()
        end
        actions do
          update :publish do
      """ <> "      "

    items = fn body -> Completion.items(prefix <> body) end
    names = fn body -> Enum.map(items.(body), & &1.label) end

    assert names.("validate present(:title, ") == ~w(at_least at_most exactly)
    assert names.("validate present(:title, at_least: 1, ") == ~w(at_most exactly)
    assert names.("validate negate(absent(:title, [") == ~w(at_least at_most exactly)
    assert names.("validate changing(:title, ") == ~w(from to touching?)
    assert names.("change relate_actor(:owner, ") == ~w(allow_nil? field)
    assert names.("change relate_actor(:owner, allow_nil?: ") == ~w(true false)
    assert names.("change set_attribute(:title, \"Draft\", ") == ~w(new? set_when_nil?)
    assert names.("change increment(:") == [":version"]
    assert names.("change optimistic_lock(:") == [":version"]
    assert names.("change increment(:version, ") == ~w(amount overflow_limit)
    assert names.("change increment(:version, amount: 1, ") == ["overflow_limit"]
    assert names.("change increment(:version, overflow_limit: ") == ["nil"]

    assert names.("change get_and_lock_for_update(") == ["skip_atomic?"]
    assert names.("change get_and_lock(:for_update, skip_atomic?: ") == ~w(true false)
    assert names.("change atomic_set(:version, expr(1), ") == ["cast_atomic?"]

    assert names.("change atomic_update(:version, expr(version + 1), cast_atomic?: ") ==
             ~w(true false)

    for hook <- ~w(before_action before_transaction after_action after_transaction) do
      assert names.("change #{hook}(implementation(hook), ") == ["prepend?"]
    end

    manage_types = [:append_and_remove, :append, :remove, :create, :direct_control]
    expected = manage_types |> Enum.map(&inspect/1) |> Enum.sort()

    for call <- [
          "manage_relationship(:owner, type: ",
          "manage_relationship(:owner, [type: ",
          "manage_relationship(:input, :owner, type: ",
          "manage_relationship(:owner, nil, type: "
        ] do
      assert Enum.sort(names.("change " <> call)) == expected
    end

    available = names.("change manage_relationship(:owner, type: :append, ")
    assert "on_lookup" in available
    refute "type" in available
    assert names.("change cascade_destroy(:owner, after_action?: ") == ~w(true false)
    refute "domain" in names.("change cascade_update(:owner, ")

    assert %{insertText: "allow_nil?: ", documentation: documentation} =
             Enum.find(items.("change relate_actor(:owner, "), &(&1.label == "allow_nil?"))

    assert documentation =~ "allow the actor to be nil"

    assert %{documentation: documentation} =
             Enum.find(items.("validate absent(:title, "), &(&1.label == "at_least"))

    assert documentation =~ "must be absent"
  end

  test "manage_relationship completes attributes on the relationship destination" do
    source = """
    spark 1
    resource Example.Post do
      attributes do uuid_primary_key :post_id end
      relationships do
        has_many :reactions, Example.Reaction
      end
      actions do
        update :add_reaction do
          argument :reaction_type, :atom
          change manage_relationship(:reaction_type, :reactions, value_is_key: :type)
        end
      end
    end
    resource Example.Reaction do
      attributes do
        attribute :type, :atom
        attribute :position, :integer
      end
    end
    """

    [prefix, _] = String.split(source, "change manage_relationship")

    for arguments <- [
          ":reaction_type, :reactions, value_is_key: :",
          ":reactions, order_is_key: ",
          ":reactions, nil, order_is_key: :"
        ] do
      items =
        Completion.items(prefix <> "change manage_relationship(" <> arguments, [], %{}, fn ->
          [source]
        end)

      assert Enum.map(items, & &1.label) == [":position", ":type"]
    end
  end

  test "managed relationship tuples complete action names on the destination and join resources" do
    source = """
    spark 1
    resource Example.Article do
      relationships do
        many_to_many :tags, Example.Tag, through: Example.ArticleTag
      end
      actions do
        update :set_tags do
          argument :tags, {:array, :map}
          change manage_relationship(:tags, on_no_match: {:create, :add_tag, :add_link})
        end
      end
    end
    resource Example.Tag do
      actions do
        read :find_tag
        create :add_tag
        update :edit_tag
        destroy :delete_tag
      end
    end
    resource Example.ArticleTag do
      actions do
        create :add_link
        update :edit_link
        destroy :delete_link
      end
    end
    """

    [prefix, _] = String.split(source, "change manage_relationship")

    for {call, action} <- [
          {":tags, on_no_match: {:create, :", ":add_tag"},
          {":tags, [on_no_match: {:create, :add_tag, :", ":add_link"},
          {":tags, on_match: {:update_join, :", ":edit_link"},
          {":tags, on_missing: {:destroy, :", ":delete_tag"},
          {":tags, on_missing: {:destroy, :delete_tag, :", ":delete_link"},
          {":tags, on_lookup: {:relate, :", ":add_link"},
          {":tags, on_lookup: {:relate, :add_link, :", ":find_tag"}
        ] do
      assert [%{label: ^action}] =
               Completion.items(prefix <> "change manage_relationship(" <> call, [], %{}, fn ->
                 [source]
               end)
    end
  end

  test "suggests named type options and valid subtype values" do
    enum = "spark 1\nenum Example.Status"
    type = "spark 1\nnew_type Example.Title"

    assert labels(enum <> " ") == ["values"]
    assert labels(enum <> " do\n  ") == ["values"]
    assert labels(type <> " ") == ["constraints", "lazy_init?", "subtype_of"]

    for suffix <- [" subtype_of: ", " do\n  subtype_of "] do
      assert %{insertText: ":string"} =
               Enum.find(Completion.items(type <> suffix), &(&1.label == "string"))

      assert "array" in labels(type <> suffix)
    end

    assert labels(type <> " lazy_init?: ") == ["false", "true"]
    assert labels(type <> " do\n  lazy_init? ") == ["false", "true"]
  end

  test "short-form attributes complete constraints from their schema default type" do
    attributes = "spark 1\nresource Example.Post do\n  attributes do\n    "

    assert "min" in labels(attributes <> "integer_primary_key :id, constraints: [")
    assert "max" in labels(attributes <> "integer_primary_key :id do\n      constraints [")
    assert "strict?" in labels(attributes <> "uuid_v7_primary_key :id, constraints: [")

    assert labels(attributes <> "uuid_v7_primary_key :id, constraints: [strict?: ") ==
             ["false", "true"]

    override = attributes <> "create_timestamp :created_at, type: :string, constraints: ["
    assert "max_length" in labels(override)
    refute "strict?" in labels(override)
  end

  test "completes PubSub return types and their constraints" do
    pub_sub = "spark 1\nresource Example.Post do\n  pub_sub do\n    "
    assert "string" in labels(pub_sub <> "publish :create, \"created\", returns: ")
    assert "array" in labels(pub_sub <> "publish_all :create, \"created\" do\n      returns ")

    assert "max_length" in labels(
             pub_sub <> "publish :create, \"created\", returns: :string, constraints: ["
           )

    assert "min" in labels(
             pub_sub <>
               "publish_all :create, \"created\" do\n      returns :integer\n      constraints ["
           )
  end

  test "bare constraint options complete keys, nested array constraints, and values" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n"
    scalar = prefix <> "    attribute :title, :string do\n      constraints "

    assert "max_length" in labels(scalar)
    assert "max_length" in labels(scalar <> "min_length: 2, ")
    refute "min_length" in labels(scalar <> "min_length: 2, ")
    assert labels(scalar <> "trim?: ") == ["false", "true"]

    array = prefix <> "    attribute :titles, {:array, :string} do\n      constraints "
    assert "max_length" in labels(array <> "items: [")
  end

  test "finite type constraints complete scalar and list choices in nested type schemas" do
    prefix = """
    spark 1
    resource Example.DurationOptions do
      storage embedded
      attributes do
    """

    labels = fn suffix ->
      Completion.items(prefix <> suffix) |> Enum.map(& &1.label) |> Enum.sort()
    end

    assert labels.("attribute :elapsed, :duration, constraints: [signs: :") ==
             ~w(:negative :positive :zero)

    assert labels.("attribute :elapsed, :duration do\nconstraints [signs: [:positive, :") ==
             ~w(:negative :zero)

    assert labels.(
             "attribute :elapsed, {:array, :duration}, constraints: [items: [units: [:hour, :"
           ) ==
             ~w(:day :microsecond :minute :month :second :week :year)

    new_type = """
    spark 1
    new_type Example.Elapsed do
      subtype_of :duration
      constraints [units: [:day,
    """

    assert Enum.map(Completion.items(new_type), & &1.label) |> Enum.sort() ==
             ~w(:hour :microsecond :minute :month :second :week :year)

    prefix =
      prefix <>
        "attribute :value, :union, constraints: [types: [elapsed: [constraints: [signs: [:positive, :"

    document = prefix <> "zero]], type: :duration]]]\nend\nend"
    cursor_end = byte_size(prefix) + byte_size("zero")

    assert Enum.map(
             Completion.items(prefix, [], %{}, fn -> [] end, {document, cursor_end}),
             & &1.label
           )
           |> Enum.sort() == ~w(:negative :zero)
  end

  test "constraint constant completion uses the consuming type after the cursor" do
    prefix = "spark 1\nresource Example.Elapsed do\n  @bounds [signs: [:positive, :"

    document =
      prefix <>
        """
        zero]]
          @reused @bounds
          storage embedded
          attributes do
            attribute :elapsed, :duration do
              constraints @reused
            end
          end
        end
        """

    cursor_end = byte_size(prefix) + byte_size("zero")
    items = Completion.items(prefix, [], %{}, fn -> [] end, {document, cursor_end})
    assert Enum.map(items, & &1.label) == ~w(:negative :zero)
  end

  test "constraint constant completion intersects all uses and respects reassignment" do
    prefix = "spark 1\nresource Example.SharedBounds do\n  @bounds ["

    suffix = """
      ]
      storage embedded
      attributes do
        attribute :title, :string, constraints: @bounds
        attribute :titles, {:array, :string}, constraints: @bounds
      end
    end
    """

    labels = fn suffix ->
      document = prefix <> suffix
      Completion.items(prefix, [], %{}, fn -> [] end, document) |> Enum.map(& &1.label)
    end

    assert labels.(suffix) == ~w(max_length min_length)

    assert labels.(String.replace(suffix, "storage embedded", "@bounds []\n  storage embedded")) ==
             []
  end

  test "constraint constants inherit nested option and new-type schemas" do
    for {prefix, suffix, expected} <- [
          {"spark 1\nresource Example.Window do\n  @bound [",
           """
             ]
             storage embedded
             attributes do
               attribute :window, :range, constraints: [inner_type: :integer, lower: @bound]
             end
           end
           """, ~w(inclusive? limit required?)},
          {"spark 1\nnew_type Example.Elapsed do\n  @unit :",
           """
           day
             subtype_of :duration
             constraints [units: @unit]
           end
           """,
           ~w(:day :day_time :hour :microsecond :minute :month :second :week :year :year_month)}
        ] do
      document = prefix <> suffix

      cursor_end =
        byte_size(prefix) + if(String.ends_with?(prefix, ":"), do: byte_size("day"), else: 0)

      items = Completion.items(prefix, [], %{}, fn -> [] end, {document, cursor_end})
      assert Enum.map(items, & &1.label) == expected
    end
  end

  test "typed defaults offer enum values for attributes and action arguments" do
    prefix = """
    spark 1
    enum Example.State values: [:draft, :"needs-review", :published]
    resource Example.Article do
      storage embedded
    """

    for declaration <- [
          "attributes do\nattribute :state, Example.State, default: :",
          "attributes do\nattribute :state, Example.State do\nupdate_default :",
          "attributes do\nattribute :history, {:array, Example.State}, default: [:",
          "actions do\nread :list do\nargument :state, Example.State, default: :"
        ] do
      assert Completion.items(prefix <> declaration) |> Enum.map(& &1.label) ==
               [~s(:"needs-review"), ":draft", ":published"]
    end
  end

  test "typed default completion uses later type declarations and named constraints" do
    prefix =
      """
      spark 1
      resource Example.Article do
        storage embedded
        attributes do
          attribute :visible, :boolean do
            default
      """
      |> String.trim_trailing("\n")
      |> Kernel.<>(" ")

    document =
      prefix <>
        """
        true
            end
          end
        end
        """

    items = Completion.items(prefix, [], %{}, fn -> [] end, {document, byte_size(prefix) + 4})
    assert Enum.map(items, & &1.label) == ["false", "true"]

    prefix =
      "spark 1\nresource Example.Article do\n  storage embedded\n  attributes do\n" <>
        "    attribute :state, Example.State, default: :"

    document = prefix <> "draft\n  end\nend\nenum Example.State values: [:draft, :published]"
    items = Completion.items(prefix, [], %{}, fn -> [] end, {document, byte_size(prefix) + 5})
    assert Enum.map(items, & &1.label) == [":draft", ":published"]

    prefix =
      """
      spark 1
      new_type Example.Visibility subtype_of: :atom, constraints: [one_of: [:private, :public]]
      resource Example.Article do
        storage embedded
        attributes do
          attribute :visibility, Example.Visibility, default: :
      """
      |> String.trim_trailing("\n")

    assert Enum.map(Completion.items(prefix), & &1.label) == [":private", ":public"]
  end

  test "constants used as defaults suggest only values shared by their declared types" do
    prefix =
      """
      spark 1
      enum Example.ArticleState values: [:draft, :published]
      enum Example.NoteState values: [:draft, :review]
      resource Example.Document do
        @initial :
      """
      |> String.trim_trailing("\n")

    document =
      prefix <>
        """
        draft
          storage embedded
          attributes do
            attribute :article_state, Example.ArticleState, default: @initial
            attribute :note_state, Example.NoteState do
              update_default @initial
            end
          end
        end
        """

    cursor_end = byte_size(prefix) + byte_size("draft")
    items = Completion.items(prefix, [], %{}, fn -> [] end, {document, cursor_end})
    assert Enum.map(items, & &1.label) == [":draft"]
  end

  test "constraint suggestions follow composite fields, union arms, and range bounds" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    "
    sources = fn -> ["spark 1\nnew_type Example.Caption subtype_of: :string\n"] end
    items = fn ending -> Completion.items(prefix <> ending, [], %{}, sources) end
    labels = fn ending -> Enum.map(items.(ending), & &1.label) end

    fields = "attribute :value, {:array, :map}, constraints: [items: [fields: [title: ["
    assert labels.(fields) == ["allow_nil?", "constraints", "description", "init?", "type"]
    assert labels.(fields <> "allow_nil?: ") == ["false", "true"]

    assert [%{insertText: ":string"}] =
             Enum.filter(items.(fields <> "type: :"), &(&1.label == ":string"))

    assert "Example.Caption" in labels.(fields <> "type: ")

    options = fields <> "type: Example.Caption, constraints: [min_length: 2, "
    assert "max_length" in labels.(options)
    refute "min_length" in labels.(options)
    refute "min" in labels.(options)

    union = "attribute :value, :union, constraints: [types: [count: ["
    assert "cast_tag?" in labels.(union)
    refute "*" in labels.(union)
    assert labels.(union <> "type: :integer, constraints: [") == ["max", "min"]

    range = "attribute :value, :range do\n      constraints inner_type: :integer, "
    assert labels.(range <> "lower: [") == ["inclusive?", "limit", "required?"]
    assert labels.(range <> "inner_constraints: [") == ["max", "min"]
  end

  test "nested constraint completion reads the surrounding buffer and the array element position" do
    prefix = """
    spark 1
    alias Example.Headline, as: Text
    resource Example.Post do
      attributes do
    """

    types = fn -> ["spark 1\nnew_type Example.Headline subtype_of: :string\n"] end
    fields = prefix <> "  attribute :metadata, :map, constraints: [fields: [title: ["
    array = fields <> "type: {:array, {:array, :"
    items = Completion.items(array, [], %{}, types)
    assert Enum.any?(items, &(&1.label == ":string" && &1.insertText == ":string"))
    assert Enum.any?(items, &(&1.label == "Example.Headline"))

    constraints = fields <> "constraints: ["
    buffer = constraints <> "min_lenght: 2, max_length: 5], type: Text]] ]\n  end\nend"
    cursor_end = byte_size(constraints <> "min_lenght")
    items = Completion.items(constraints, [], %{}, types, {buffer, cursor_end})
    labels = Enum.map(items, & &1.label)
    assert "min_length" in labels
    refute "max_length" in labels
    refute "min" in labels

    bound = prefix <> "  attribute :window, :range, constraints: [inner_constraints: ["
    range = bound <> "], inner_type: :integer]\n  end\nend"
    assert Enum.map(Completion.items(bound, [], %{}, types, range), & &1.label) == ["max", "min"]

    later_error = range <> "\nresource Example.Broken do\n  invalid [}"

    assert Enum.map(Completion.items(bound, [], %{}, types, later_error), & &1.label) ==
             ["max", "min"]

    known = fields <> "type: :string, constraints: ["
    malformed_tail = known <> "]]]]\n  end\nend\nresource Example.Broken do\n  invalid [}"

    assert Enum.any?(
             Completion.items(known, [], %{}, types, malformed_tail),
             &(&1.label == "min_length")
           )
  end

  defmodule CustomArrayType do
    use Ash.Type.NewType, subtype_of: :string

    @impl Ash.Type
    def array_constraints, do: Keyword.put(super(), :base_only?, type: :boolean)
  end

  test "completion resolves source types below the cursor and across uncompiled files" do
    prefix = "spark 1\nresource Example.Post do\n  attributes do\n    "
    types = "spark 1\nnew_type Example.Base subtype_of: #{inspect(CustomArrayType)}\n"
    declaration = "new_type Example.Caption subtype_of: Example.Base\n"
    sources = fn -> [types] end

    scalar = prefix <> "attribute :caption, Example.Caption, constraints: ["
    document = scalar <> "\n  end\nend\n" <> declaration
    items = Completion.items(scalar, [], %{}, sources, document)
    assert "max_length" in Enum.map(items, & &1.label)

    array = prefix <> "attribute :captions, {:array, Example.Caption}, constraints: ["
    document = array <> "\n  end\nend\n" <> declaration
    titles = Completion.items(array, [], %{}, sources, document) |> Enum.map(& &1.label)
    assert "items" in titles
    refute "base_only?" in titles
    assert Keyword.has_key?(CustomArrayType.array_constraints(), :base_only?)

    items_prefix = array <> "items: ["
    document = items_prefix <> "\n  end\nend\n" <> declaration

    assert "trim?" in Enum.map(
             Completion.items(items_prefix, [], %{}, sources, document),
             & &1.label
           )
  end

  test "completion tolerates circular source type references" do
    prefix = """
    spark 1
    new_type Example.First subtype_of: Example.Second
    new_type Example.Second subtype_of: Example.First
    resource Example.Post do
      attributes do
    """

    assert Completion.items(prefix <> "    attribute :value, Example.First, constraints: [") == []
  end

  test "completes constraints for named and positional Ash types" do
    named = "spark 1\nnew_type Example.Title"
    attributes = "spark 1\nresource Example.Post do\n  attributes do\n    "
    typed = "spark 1\ntyped_struct Example.Entry do\n  typed_struct do\n    "
    action = "spark 1\nresource Example.Post do\n  actions do\n    read :search do\n      "

    for prefix <- [
          named <> " subtype_of: :string, constraints: [",
          named <> " do\n  subtype_of :string\n  constraints [",
          attributes <> "attribute :title, :string, constraints: [",
          attributes <> "attribute :title, :string do\n      constraints [",
          attributes <> "attribute :title, Ash.Type.String, constraints: [",
          typed <> "field :title, :string, constraints: [",
          action <> "argument :title, :string, constraints: [",
          action <> "metadata :title, :string, constraints: [",
          "spark 1\nresource Example.Post do\n  actions do\n    action :render, :string, constraints: ["
        ] do
      assert %{insertText: "max_length: "} =
               Enum.find(Completion.items(prefix), &(&1.label == "max_length"))

      assert "trim?" in labels(prefix)
      refute "trim?" in labels(prefix <> "trim?: true, ")
      assert labels(prefix <> "trim?: ") == ["false", "true"]
      assert labels(prefix <> "length_count: ") == [":bytes", ":codepoints", ":graphemes"]
    end

    array = attributes <> "attribute :titles, {:array, :string}, constraints: ["
    assert "items" in labels(array)
    refute "trim?" in labels(array)
    assert "trim?" in labels(array <> "items: [")
    assert labels(array <> "items: [trim?: ") == ["false", "true"]

    nested = attributes <> "attribute :titles, {:array, {:array, :string}}, constraints: ["
    assert "items" in labels(nested)
    assert "items" in labels(nested <> "items: [")
    assert "trim?" in labels(nested <> "items: [items: [")

    assert labels(attributes <> "attribute :title, Example.Unknown, constraints: [") == []
    assert labels(attributes <> ~s|attribute :title, :string, default: [|) == []
  end

  test "PubSub completion follows publication actions, topic fields, transforms, and exclusions" do
    prefix = """
    spark 1
    resource Example.Post do
      storage ets
      use_options fragments: [Example.PostActions]
      attributes do
        uuid_primary_key :id
        attribute :title, :string
      end
      calculations do calculate :headline, :string, expr(title) end
      relationships do belongs_to :author, Example.Author end
      actions do
        defaults [:create, :read]
        update :rename do accept [:title] end
        action :preview do run implementation(preview) end
      end
      pub_sub do
        module Example.Endpoint
    """

    fragment = """
    spark 1
    fragment Example.PostActions for resource do
      actions do
        update :archive
        destroy :remove
      end
    end
    """

    labels = fn snippet ->
      Completion.items(prefix <> snippet, [], %{}, fn -> [fragment] end)
      |> Enum.map(& &1.label)
    end

    for action <- ["publish :", "publish \"event\", :", "publish :event, :"] do
      assert labels.(action) == [":archive", ":create", ":read", ":remove", ":rename"]
    end

    assert labels.("publish_all :") == [":create", ":update", ":destroy"]
    assert labels.("publish_all \"event\", :") == [":create", ":update", ":destroy"]

    topic = [":author_id", ":headline", ":id", ":title", ":_pkey", ":_tenant"]

    assert labels.("publish :rename, [") == topic
    assert labels.("publish \"event\", :rename, [\"posts\", [:") == topic ++ ["nil"]
    assert labels.("publish :rename, \"posts\", transform: :") == [":headline"]
    assert labels.("publish :rename, \"posts\" do\n  transform :") == [":headline"]
    assert ":author" in labels.("publish :rename, \"posts\", load: [:")

    assert labels.("publish_all :update, \"posts\", except: [:") == [":archive", ":rename"]

    assert labels.("publish_all \"event\", :update, \"posts\" do\n  except [:rename, :") ==
             [":archive"]
  end

  test "suggests only registered names in both forms of implementation call" do
    prefix = "spark 1
resource Example.Post do
  actions do
    create :publish do
      "

    bindings = %{
      "stamp" => Example.Stamp,
      "posts:stamp" => Example.Stamp,
      "false" => &String.trim/2
    }

    assert [
             %{label: "false", insertText: ~s|"false"|},
             %{label: "posts:stamp", insertText: ~s|"posts:stamp"|},
             %{label: "stamp", insertText: "stamp"}
           ] = Completion.items(prefix <> "change implementation(", [], bindings)

    assert [
             %{label: "false", insertText: "false"},
             %{label: "posts:stamp", insertText: "posts:stamp"},
             %{label: "stamp", insertText: "stamp"}
           ] = Completion.items(prefix <> ~s|change implementation(:"|, [], bindings)

    assert [%{label: "stamp", insertText: "stamp"}] =
             Completion.items(prefix <> ~s|change set_attribute(:title, implementation("|, [], %{
               "stamp" => Example.Stamp
             })

    assert [] == Completion.items(prefix <> ~s|# change implementation("|, [], bindings)
    assert [] == Completion.items(prefix <> "change implementation(")
  end

  test "implementation completion uses the native action option schema" do
    prefix = "spark 1\nresource Example.Record do\n  actions do\n"

    bindings = %{
      "arity_one" => &String.trim/1,
      "arity_two" => &String.trim/2,
      "arity_three" => &String.replace/3,
      "local_two" => fn _, _ -> :ok end,
      "manual_module" => Example.Manual,
      "module_with_options" => {Example.GenericAction, []},
      "handler_mfa" => {Example.Handler, :handle, []}
    }

    names = fn suffix ->
      Completion.items(prefix <> suffix, [], bindings) |> Enum.map(& &1.label)
    end

    assert names.("read :fetch do manual implementation(") ==
             ["arity_three", "manual_module", "module_with_options"]

    assert names.("read :fetch, manual: implementation(") ==
             ["arity_three", "manual_module", "module_with_options"]

    for kind <- ["create", "update", "destroy"] do
      assert names.("#{kind} :write do manual implementation(") ==
               ["arity_two", "manual_module", "module_with_options"]
    end

    assert names.("action :perform, :string do run implementation(") ==
             ["arity_two", "manual_module", "module_with_options"]

    assert names.("create :write do error_handler implementation(") ==
             ["arity_two", "handler_mfa"]

    assert names.("read :fetch do manual {implementation(") == ["manual_module"]
    assert names.("read :fetch, manual: {implementation(") == ["manual_module"]

    relationship =
      "spark 1\nresource Example.Record do\n  relationships do\n" <>
        "    has_many :related, Example.Related do manual implementation("

    assert Enum.map(Completion.items(relationship, [], bindings), & &1.label) ==
             ["arity_two", "manual_module", "module_with_options"]
  end

  test "custom input transforms complete bindings from the active interface schema" do
    declarations = [
      "resource Example.Record do\n  code_interface do\n",
      "domain Example do\n  resources do\n    resource Example.Record do\n"
    ]

    bindings = %{
      "trim" => &String.trim/1,
      "replace" => &String.replace/3,
      "local" => fn value -> value end,
      "module" => Example.Transform
    }

    for declaration <- declarations,
        name <- ["define", "define_calculation"],
        transform <- ["transform to: :title, using: ", "transform do using "] do
      source =
        "spark 1\n" <>
          declaration <>
          "#{name} :render do\n" <>
          "custom_input :input, :map do\n" <> transform <> "implementation("

      assert [%{label: "trim"}] = Completion.items(source, [], bindings)
    end
  end

  test "interface exclusions and transform targets complete actual action and calculation inputs" do
    resource = """
    spark 1
    resource Example.InputPost do
      domain Example.Inputs
      storage ets
      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :internal, :boolean
      end
      actions do
        create :publish do
          accept [:title]
          argument :format, :string
        end
      end
      calculations do
        calculate :headline, :string, expr(title <> arg(:suffix)) do
          argument :suffix, :string
        end
      end
    end
    """

    domain = """
    spark 1
    domain Example.Inputs do
      resources do
        resource Example.InputPost do
    """

    local = String.replace_suffix(resource, "end\n", "  code_interface do\n")

    for root <- [domain, local] do
      labels = fn suffix ->
        Completion.items(root <> suffix, [], %{}, fn -> [resource] end) |> Enum.map(& &1.label)
      end

      assert labels.("define :publish, exclude_inputs: [") == ~w(:format :title)
      assert labels.("define :publish do\nexclude_inputs [:title, :") == [":format"]
      assert labels.("define :publish do\nexclude_inputs [:title]\nargs [:") == [":format"]

      assert labels.(
               "define :publish do\ncustom_input :body, :map do\n" <>
                 "transform to: :title\nend\nargs [:body, :"
             ) == [":format"]

      assert labels.(
               "define_calculation :headline do\ncustom_input :input, :string do\n" <>
                 "transform do to :suffix end\nend\nargs [:input, {:arg, :"
             ) == []

      assert labels.("define_calculation :headline do\nexclude_inputs [:") == [":suffix"]

      assert labels.("define_calculation :headline, exclude_inputs: [:suffix], args: [{:arg, :") ==
               []

      assert ":title" in labels.("define_calculation :headline, args: [{:ref, :")

      for {interface, inputs} <- [
            {"define :publish", ~w(:format :title)},
            {"define_calculation :headline", [":suffix"]}
          ],
          transform <- ["transform to: :", "transform do\nto :"] do
        prefix = interface <> " do\ncustom_input :body, :map do\n"
        assert labels.(prefix <> transform) == inputs
      end
    end
  end

  test "custom input transform completion follows later interface inputs to a native target" do
    source = """
    spark 1
    resource Example.ChainedInput do
      domain Example.ChainedInputs
      attributes do attribute :title, :string end
      actions do
        create :publish do accept [:title] end
      end
      calculations do
        calculate :label, :string, expr(arg(:direct)) do
          argument :direct, :string
        end
      end
      LOCAL
    end
    DOMAIN
    """

    for {owner, closing} <- [
          {"code_interface do", "end"},
          {"domain Example.ChainedInputs do resources do resource Example.ChainedInput do",
           "end end end"}
        ],
        {declaration, native} <- [
          {"define :publish", "title"},
          {"define_calculation :label", "direct"}
        ],
        form <- ["transform to: :CURSOR", "transform do to :CURSOR end"] do
      body = """
      #{owner}
        #{declaration} do
          custom_input :earlier, :string do transform to: :#{native} end
          custom_input :body, :string do #{form} end
          custom_input :stage, :string do transform to: :result end
          custom_input :result, :string do transform to: :#{native} end
          custom_input :unhandled, :string
          custom_input :backward, :string do transform to: :earlier end
        end
      #{closing}
      """

      {local, domain} =
        if owner == "code_interface do", do: {body, ""}, else: {"", body}

      [prefix, suffix] =
        source
        |> String.replace("LOCAL", local)
        |> String.replace("DOMAIN", domain)
        |> String.split("CURSOR")

      assert Completion.items(prefix, [], %{}, fn -> [] end, prefix <> suffix)
             |> Enum.map(& &1.label) == Enum.sort([":" <> native, ":result", ":stage"])
    end
  end

  test "action interface completion omits private arguments from its normal inputs" do
    resource = """
    spark 1
    resource Example.PrivateInterface do
      attributes do attribute :title, :string end
      actions do
        create :publish do
          accept [:title]
          argument :locale, :string
          argument :credential, :string, public?: false
        end
      end
    end
    """

    local = String.replace_suffix(resource, "end\n", "  code_interface do\n")

    domain =
      "spark 1\ndomain Example.Interfaces do resources do resource Example.PrivateInterface do\n"

    for root <- [local, domain],
        suffix <- [
          "define :publish, args: [:",
          "define :publish, exclude_inputs: [:",
          "define :publish do\ncustom_input :body, :string do transform to: :"
        ] do
      assert Completion.items(root <> suffix, [], %{}, fn -> [resource] end)
             |> Enum.map(& &1.label) == [":locale", ":title"]
    end
  end

  test "interface private argument defaults complete keys and values for the selected action" do
    resource = """
    spark 1
    resource Example.PrivateDefaults do
      attributes do attribute :title, :string end
      actions do
        create :publish do
          accept [:title]
          argument :locale, :string
          argument :credential, :string, public?: false
          argument :enabled, :boolean, public?: false
        end
        read :browse do
          argument :read_only, :string
        end
      end
    end
    """

    local = String.replace_suffix(resource, "end\n", "  code_interface do\n")

    domain =
      "spark 1\ndomain Example.Interfaces do resources do resource Example.PrivateDefaults do\n"

    for root <- [local, domain] do
      labels = fn suffix ->
        Completion.items(root <> suffix, [], %{}, fn -> [resource] end)
        |> Enum.map(& &1.label)
      end

      assert labels.("define :publish, default_options: [private_arguments: %{") ==
               ~w(credential enabled)

      assert labels.(
               ~s|define :publish do\ndefault_options [private_arguments: %{credential: "configured", |
             ) ==
               ["enabled"]

      assert labels.("define :publish, default_options: [private_arguments: %{enabled: ") ==
               ~w(false true)

      assert labels.("define :publish, default_options: [private_arguments: %{locale: ") == []
      assert labels.("define :browse, default_options: [private_arguments: %{") == []
    end
  end

  test "constants supplying interface defaults complete only options shared by their consumers" do
    for {constant, expected} <- [
          {"@defaults [where_cursor]", :option_names},
          {"@defaults [private_arguments: %{where_cursor}]", ["enabled"]},
          {"@defaults [private_arguments: %{enabled: where_cursor}]", ~w(false true)},
          {"@private %{enabled: where_cursor}\n  @defaults [private_arguments: @private]",
           ~w(false true)}
        ] do
      source = """
      spark 1
      resource Example.PrivateConstantCompletion do
        #{constant}
        storage embedded
        attributes do attribute :title, :string end
        actions do
          create :publish do
            accept [:title]
            argument :enabled, :boolean, public?: false
            argument :publish_tag, :string, public?: false
          end
          create :schedule do
            accept [:title]
            argument :enabled, :boolean, public?: false
            argument :schedule_tag, :string, public?: false
          end
        end
        code_interface do
          define :publish, default_options: @defaults
          define :schedule do
            default_options @defaults
          end
        end
      end
      """

      [prefix, suffix] = String.split(source, "where_cursor")

      items =
        Completion.items(prefix, [], %{}, fn -> [] end, {prefix <> suffix, byte_size(prefix)})

      labels = Enum.map(items, & &1.label)

      if expected == :option_names do
        assert "private_arguments" in labels
        refute "stream?" in labels
      else
        assert labels == expected
      end
    end
  end

  test "registered extensions provide the descriptions and values in their nested schema" do
    root = "spark 1\nresource Example.Record do\n"
    extensions = [resource: [LocalExtension]]

    assert %{documentation: "Configures ranking for this resource."} =
             Enum.find(Completion.items(root, extensions), &(&1.label == "ranking"))

    refute Enum.any?(Completion.items(root), &(&1.label == "ranking"))

    assert %{documentation: "Controls how the rank is presented."} =
             Enum.find(
               Completion.items(root <> "  ranking do\n", extensions),
               &(&1.label == "output")
             )

    nested = root <> "  ranking do\n    output do\n"

    assert %{documentation: "The output format."} =
             Enum.find(Completion.items(nested, extensions), &(&1.label == "format"))

    assert [":decimal", ":percent"] =
             Enum.map(Completion.items(nested <> "      format :", extensions), & &1.label)
  end

  test "project extensions define the binding type for their own options" do
    prefix = "spark 1\nresource Example.Record do\n"
    bindings = %{"trim" => &String.trim/1, "replace" => &String.replace/3}
    extensions = [resource: [LocalExtension]]

    assert [%{label: "replace"}] =
             Completion.items(
               prefix <> "ranking do processor implementation(",
               extensions,
               bindings
             )
  end

  defmodule TestAggregate do
    use Ash.Resource.Aggregate.CustomAggregate
  end

  test "aggregate implementation calls complete only custom aggregates and their arguments" do
    base = "spark 1\nresource Example.Post do\n"

    registrations = [
      custom_aggregate: [
        join_titles: [
          implementation: TestAggregate,
          arguments: [delimiter: [type: {:in, [", ", " | "]}, required: true]]
        ]
      ],
      policy_check: [actor_is_admin: [implementation: Ash.Policy.Check.ActorPresent]]
    ]

    options = fn prefix ->
      Completion.items(prefix, [], %{}, fn -> [] end, nil, fn -> %{} end, registrations)
    end

    for prefix <- [
          base <> "aggregates do custom :titles, :children, :string do implementation ",
          base <> "aggregates do custom :titles, :children, :string, implementation: ",
          base <>
            "calculations do calculate :title, :string, expr(custom_aggregate(children, implementation: ",
          base <>
            "calculations do calculate :title, :string, expr(custom_aggregate(children, [implementation: ",
          base <>
            "calculations do calculate :title, :string, expr(exists(children, custom_aggregate(children, implementation: "
        ] do
      assert [%{label: "join_titles"}] = options.(prefix)
      assert ~s|", "| in Enum.map(options.(prefix <> "join_titles("), & &1.label)
    end

    assert "join_titles" not in Enum.map(options.(base <> "policies do policy "), & &1.label)
  end

  defmodule EmptyManualRelationship do
    use Ash.Resource.ManualRelationship

    @impl true
    def load(_records, _opts, _context), do: {:ok, %{}}
  end

  test "manual calls complete using the behavior expected by their owner" do
    read_impl = Ash.Resource.ManualRead.Function
    relationship_impl = EmptyManualRelationship

    registrations = [
      manual_read: [
        configured_read: [
          implementation: read_impl,
          arguments: [mode: [type: {:in, [:draft, :published]}, required: true]]
        ]
      ],
      manual_relationship: [
        configured_relationship: [implementation: relationship_impl]
      ]
    ]

    bindings = %{"relationship_callback" => &String.trim/2}

    options = fn prefix ->
      Completion.items(prefix, [], bindings, fn -> [] end, nil, fn -> %{} end, registrations)
    end

    base = "spark 1\nresource Example.Post do\n"
    read = base <> "actions do read :list do manual "
    relation = base <> "relationships do has_many :comments, Example.Comment do manual "

    assert [%{label: "configured_read"}] = options.(read)
    assert [%{label: "configured_read"}] = options.(base <> "actions do read :list, manual: ")
    assert ":draft" in Enum.map(options.(read <> "configured_read("), & &1.label)
    assert [%{label: "configured_relationship"}] = options.(relation)
    assert [%{label: "relationship_callback"}] = options.(relation <> "implementation(")
  end

  test "action hooks complete only remote bindings with the native callback arity" do
    prefix = """
    spark 1
    alias Ash.Resource.Preparation.Builtins, as: Prepare
    resource Example.Post do
      actions do
    """

    bindings = %{
      "one" => &String.trim/1,
      "two" => &String.trim/2,
      "three" => &String.replace/3
    }

    for helper <- ["update_change", "Elixir.Ash.Resource.Change.Builtins.update_change"] do
      assert [%{label: "one"}] =
               Completion.items(
                 prefix <> "update :write do change #{helper}(:title, implementation(",
                 [],
                 bindings
               )
    end

    assert [%{label: "two"}] =
             Completion.items(
               prefix <> "update :write do change before_action(implementation(",
               [],
               bindings
             )

    assert [%{label: "three"}] =
             Completion.items(
               prefix <> "read :list do prepare Prepare.after_action(implementation(",
               [],
               bindings
             )
  end

  test "named host values complete inside module attributes and pinned collections" do
    prefix = "spark 1\nresource Example.Post do\n"
    bindings = %{"limits:search" => 10}

    for suffix <- [
          "@limit implementation(",
          "@settings %{limit: implementation(",
          "calculations do\n  calculate :limit, :term, expr(^%{limit: implementation("
        ] do
      assert [%{label: "limits:search", insertText: ~s|"limits:search"|}] =
               Completion.items(prefix <> suffix, [], bindings)
    end
  end

  test "lazy and fragment expressions complete bindings compatible with the helper" do
    prefix = """
    spark 1
    resource Example.Post do
      calculations do
        calculate :title, :string, expr(
    """

    bindings = %{
      "clock" => &Date.utc_today/0,
      "current:date" => {Date, :utc_today, []},
      "local" => fn -> nil end,
      "module" => String,
      "raw_sql" => "?",
      "trim" => &String.trim/1
    }

    assert [%{label: "clock"}, %{label: "current:date", insertText: "current:date"}] =
             Completion.items(prefix <> ~s|lazy(implementation("|, [], bindings)

    assert Enum.map(
             Completion.items(prefix <> "fragment(implementation(", [], bindings),
             & &1.label
           ) ==
             ["clock", "current:date", "raw_sql", "trim"]

    assert Enum.map(Completion.items(prefix <> "^implementation(", [], bindings), & &1.label) ==
             ["clock", "current:date", "local", "module", "raw_sql", "trim"]
  end

  test "keeps the parent context after completed expressions and ignores comments" do
    prefix = """
    spark 1
    resource Example.Post do
      actions do
        read :find do
          filter expr(if(title == "end", do: true, else: false))
    """

    assert "pagination" in labels(prefix)
    assert [] == Completion.items(prefix <> "      # ")
  end

  test "recovers the current declaration after malformed syntax in an earlier resource" do
    prefix = """
    spark 1
      resource Example.Broken do
        attributes do
          attribute :title, :string, description: "unfinished
        end
      end
      resource Example.Valid do
        attributes do
    """

    assert "attribute" in labels(prefix <> "      ")
    assert "string" in labels(prefix <> "      attribute :title, ")
    assert "allow_nil?" in labels(prefix <> "      attribute title, :string, ")

    assert_raise CompileError, ~r/syntax|invalid string|unexpected token/, fn ->
      Ash.SparkFile.compile!([{"broken.spark", prefix <> "end\nend"}])
    end
  end

  test "recovers after an unmatched delimiter from a preceding declaration" do
    prefix = """
    spark 1
    resource Example.Broken do
      attributes do
        attribute :payload, :map, default: %{
      }
      }
      end
    end
    domain Example.Valid do
    """

    assert "resources" in labels(prefix <> "  ")
    refute "attributes" in labels(prefix <> "  ")
  end

  test "a missing end does not make the next root look like a nested section" do
    prefix = """
    spark 1
    resource Example.MissingEnd do
      attributes do
        uuid_primary_key :id
      end
    resource Example.Valid do
    domain Example
      actions do
    """

    assert "create" in labels(prefix <> "    ")
  end

  test "a resource registration inside a domain stays in its original scope" do
    prefix = """
    spark 1
    domain Example do
    resources do
    resource Example.Post do
    """

    assert "define" in labels(prefix <> "  ")
    refute "attributes" in labels(prefix <> "  ")
  end

  test "a heading inside a multiline string is not a completion recovery point" do
    prefix = """
    spark 1
    resource Example.Broken do
        resource do
            description \"\"\"
    resource Example.NotADeclaration do
        attributes do
    """

    assert [] == labels(prefix <> "        ")
  end

  test "Reactor block completions offer sibling steps where the schema accepts them" do
    root = "spark 1\nreactor Example.Branch do\n  "

    for block <- ["transaction :save, Example.Post do\n", "switch :choose do\n  default do\n"] do
      names = labels(root <> block <> "    ")
      assert "collect" in names
      assert "create" in names
      refute "input" in names
    end

    refute "collect" in labels(root <> "switch :choose do\n    ")
    refute "create" in labels(root <> "step :compute do\n    ")
  end

  defp item_labels(items, kind), do: for(item <- items, item.kind == kind, do: item.label)

  defp labels(prefix), do: Enum.map(Completion.items(prefix), & &1.label)
end
