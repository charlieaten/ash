# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.NativeParityTest do
  use ExUnit.Case, async: false

  alias Ash.Resource.Info
  alias Ash.Test.Manifest
  alias Ash.Test.Manifest.{TenantSetting, TodoComment}
  alias Ash.Test.Support.PolicyField.{Post, Ticket, User}
  alias Ash.Test.Temporal.{EtsVersioned, Precise}

  @test_root Path.expand("..", __DIR__)
  @native_files Enum.map(
                  ~w(aggregate_child aggregate_holder aggregate_source post_comment tenant_setting
                    todo_comment user_settings user),
                  &"support/manifest/resources/#{&1}.ex"
                ) ++
                  Enum.map(~w(post ticket user), &"support/policy_field/resources/#{&1}.ex") ++
                  Enum.map(~w(ets_versioned precise), &"support/temporal/#{&1}.ex")

  defmodule DynamicResource do
    use Ash.Resource, domain: nil, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
    end

    actions do
      defaults [:create]
    end
  end

  defmodule RestrictedDomain do
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow {__MODULE__, :allows?, [DynamicResource]}
    end

    authorization do
      require_actor? true
      authorize :always
    end

    def allows?(permitted, resource), do: permitted == resource
  end

  defmodule ErrorCallbacks do
    def run(_input, _context), do: {:error, "operation failed"}

    def handle(_input, error) do
      Ash.Error.Unknown.UnknownError.exception(error: "handled #{Exception.message(error)}")
    end
  end

  defmodule NativeErrorAction do
    use Ash.Resource, data_layer: :embedded

    actions do
      action :fail, :string do
        argument :name, :string, allow_nil?: false
        run &ErrorCallbacks.run/2
        error_handler &ErrorCallbacks.handle/2
      end
    end
  end

  setup_all do
    resources =
      for path <- @native_files do
        source = File.read!(Path.join(@test_root, path))
        [header, declarations] = String.split(source, "\n  ets do", parts: 2)
        [_, native] = Regex.scan(~r/^defmodule (\S+) do$/m, header) |> List.last()
        native = Module.concat([native])

        %{
          file: path,
          native: native,
          spark: spark_module(native),
          header: header,
          declarations: "  ets do" <> declarations
        }
      end

    names = Map.new(resources, &{&1.native, &1.spark})
    references = Map.put(names, Manifest.Domain, SparkExamples.NativeParity)

    modules =
      resources
      |> Enum.map(&spark_source(&1, references))
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_native_resource_parity.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    %{names: names, references: references}
  end

  test "whole resources expose the same metadata after native compilation", %{
    names: names,
    references: references
  } do
    sections = [
      :attributes,
      :relationships,
      :actions,
      :calculations,
      :identities,
      :aggregates,
      :primary_key,
      :multitenancy_strategy,
      :multitenancy_attribute,
      :temporal_strategy,
      :temporal_attribute,
      :temporal_period,
      :temporal_inner_constraints
    ]

    for {native, spark} <- names do
      for section <- sections do
        assert normalize(apply(Info, section, [native]), references) ==
                 normalize(apply(Info, section, [spark]), %{}),
               "#{inspect(native)} differs in #{section}"
      end

      for section <- [:policies, :field_policies] do
        assert normalize(apply(Ash.Policy.Info, section, [native]), references) ==
                 normalize(apply(Ash.Policy.Info, section, [spark]), %{}),
               "#{inspect(native)} differs in #{section}"
      end
    end
  end

  test "domain resource admission and mandatory authorization run through Ash" do
    file = "native_domain_parity.spark"

    source = """
    spark 1
    domain SparkExamples.NativeParity.RestrictedDomain do
      resources do
        allow implementation(allowed_resources)
      end
      authorization do
        require_actor? true
        authorize :always
      end
    end
    """

    resource = DynamicResource
    domain = SparkExamples.NativeParity.RestrictedDomain

    bindings = %{
      "allowed_resources" => {RestrictedDomain, :allows?, [resource]},
      "wrong_arity" => &RestrictedDomain.allows?/2
    }

    [{file, source}]
    |> Ash.SparkFile.compile!(bindings: bindings)
    |> Code.compile_string("generated_restricted_domain.ex")

    on_exit(fn ->
      :code.purge(domain)
      :code.delete(domain)
    end)

    for domain <- [RestrictedDomain, domain] do
      assert [] = Ash.Domain.Info.resources(domain)
      assert {:ok, ^resource} = Ash.Domain.Info.resource(domain, resource)

      assert {:error, %Ash.Error.Invalid.ResourceNotAllowed{resource: User, domain: ^domain}} =
               Ash.Domain.Info.resource(domain, User)

      assert %DynamicResource{} =
               resource
               |> Ash.Changeset.for_create(:create, %{}, domain: domain, actor: :reader)
               |> Ash.create!()

      assert_raise Ash.Error.Forbidden, ~r/requires that an actor/, fn ->
        Ash.Changeset.for_create(resource, :create, %{}, domain: domain)
      end

      assert_raise Ash.Error.Forbidden.DomainRequiresAuthorization, fn ->
        Ash.Changeset.for_create(resource, :create, %{},
          domain: domain,
          actor: :reader,
          authorize?: false
        )
      end
    end

    [prefix, _] = String.split(source, "allowed_resources", parts: 2)
    items = Ash.SparkFile.Completion.items(prefix, [], bindings)
    assert Enum.map(items, & &1.label) == ["allowed_resources"]

    for {binding, expected} <- [
          {"unknown_resources", "no implementation bound for 'unknown_resources'"},
          {"wrong_arity", "implementation 'wrong_arity' does not match an MFA tuple"}
        ] do
      invalid = String.replace(source, "allowed_resources", binding)

      assert [%{line: 4, column: column, end_column: last, message: ^expected}] =
               Ash.SparkFile.Diagnostics.check([{file, invalid}], bindings: bindings)

      assert binary_part(Enum.at(String.split(invalid, "\n"), 3), column, last - column) ==
               binding
    end
  end

  test "generic action error handlers run for invalid input and failures returned by the action" do
    source = """
    spark 1
    resource SparkExamples.NativeParity.ErrorAction do
      storage embedded
      actions do
        action :fail, :string do
          argument :name, :string, allow_nil?: false
          run implementation(runner)
          error_handler implementation(handler)
        end
      end
    end
    """

    file = "error_handler.spark"
    spark = SparkExamples.NativeParity.ErrorAction

    bindings = %{
      "runner" => &ErrorCallbacks.run/2,
      "handler" => &ErrorCallbacks.handle/2,
      "wrong_arity" => &String.trim/1
    }

    [{file, source}]
    |> Ash.SparkFile.compile!(bindings: bindings)
    |> Code.compile_string("generated_error_handler.ex")

    on_exit(fn ->
      :code.purge(spark)
      :code.delete(spark)
    end)

    for {args, expected} <- [{%{}, "name is required"}, {%{name: "a post"}, "operation failed"}] do
      messages =
        for resource <- [NativeErrorAction, spark] do
          assert {:error, %Ash.Error.Unknown{errors: [error]}} =
                   resource
                   |> Ash.ActionInput.for_action(:fail, args)
                   |> Ash.run_action()

          assert error.error =~ "handled"
          assert error.error =~ expected
          error.error
        end

      assert [message, message] = messages
    end

    [prefix, _] = String.split(source, "implementation(handler)", parts: 2)
    items = Ash.SparkFile.Completion.items(prefix <> "implementation(", [], bindings)
    assert Enum.map(items, & &1.label) == ["handler", "runner"]

    invalid = String.replace(source, "implementation(handler)", "implementation(wrong_arity)")

    assert [%{line: line, column: column, end_column: last, message: message}] =
             Ash.SparkFile.Diagnostics.check([{file, invalid}], bindings: bindings)

    assert binary_part(Enum.at(String.split(invalid, "\n"), line - 1), column, last - column) ==
             "wrong_arity"

    assert message ==
             "implementation 'wrong_arity' does not match an MFA tuple or a function of arity 2"
  end

  test "composite action keys and expression calculations behave the same", %{names: names} do
    first_tenant = Ash.UUID.generate()
    second_tenant = Ash.UUID.generate()

    for resource <- [TenantSetting, Map.fetch!(names, TenantSetting)] do
      for {tenant, value} <- [{first_tenant, "light"}, {second_tenant, "dark"}] do
        Ash.create!(resource, %{tenant_id: tenant, setting_key: "theme", value: value},
          action: :create
        )
      end

      first = Ash.get!(resource, tenant_id: first_tenant, setting_key: "theme")
      assert first.value == "light"
      assert Ash.update!(first, %{value: "auto"}, action: :update).value == "auto"
      assert Ash.get!(resource, tenant_id: second_tenant, setting_key: "theme").value == "dark"
    end

    for resource <- [TodoComment, Map.fetch!(names, TodoComment)] do
      assert Ash.calculate!(resource, :weighted_score, refs: %{rating: 3, is_helpful: true}) == 6
      assert Ash.calculate!(resource, :weighted_score, refs: %{rating: 3, is_helpful: false}) == 3
    end
  end

  defmodule NativeReadLookup do
    use Ash.Resource, domain: SparkExamples.NativeReadLookups, data_layer: Ash.DataLayer.Ets

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :slug, :string
      attribute :locale, :string
      attribute :visible, :boolean
    end

    code_interface do
      define :bang_only, action: :read, functions: [:action!]
      define :host_top, action: :read, default_options: &__MODULE__.top_options/0
      define :top, action: :read, default_options: [query: [sort: [locale: :desc], limit: 1]]
      define :find, action: :read, get_by: [:slug, :locale]

      define :set_visible do
        action :update
        get_by [:slug, :locale]
        args [:visibility]

        custom_input :visibility, :boolean do
          transform to: :typed_visibility
        end

        custom_input :typed_visibility, :boolean do
          transform to: :visible
        end
      end

      define_calculation :render do
        calculation :label
        args [{:ref, :slug}, :format]
        exclude_inputs [:suffix]

        custom_input :format, :map do
          allow_nil? false
          transform to: :formatted_suffix, using: &__MODULE__.take_suffix/1
        end

        custom_input :formatted_suffix, :string do
          transform to: :suffix
        end
      end
    end

    calculations do
      calculate :label, :string, expr(slug <> ^arg(:suffix)) do
        argument :suffix, :string, allow_nil?: false
      end
    end

    def top_options, do: [query: [sort: [locale: :desc], limit: 1]]
    def take_suffix(format), do: Map.fetch!(format, :suffix)

    actions do
      defaults [:read, :destroy, create: [:slug, :locale, :visible], update: [:visible]]

      read :lookup do
        get_by [:slug, :locale]
        filter expr(visible)
      end
    end
  end

  test "read actions and code interfaces execute native lookups with compound keys" do
    source = """
    spark 1
    resource SparkExamples.ReadLookup do
      domain SparkExamples.NativeReadLookups
      storage ets
      ets do
        private? true
      end
      attributes do
        uuid_primary_key :id
        attribute :slug, :string
        attribute :locale, :string
        attribute :visible, :boolean
      end
      code_interface do
        define :bang_only do
          action :read
          functions [:action!]
        end
        define :host_top, action: :read, default_options: implementation(top_options)
        define :top do
          action :read
          default_options [query: [sort: [locale: :desc], limit: 1]]
        end
        define :find, action: :read, get_by: [:slug, :locale]
        define :set_visible do
          action :update
          get_by [:slug, :locale]
          args [:visibility]
          custom_input :visibility, :boolean do
            transform to: :typed_visibility
          end
          custom_input :typed_visibility, :boolean do
            transform to: :visible
          end
        end
        define_calculation :render do
          calculation :label
          args [{:ref, :slug}, :format]
          exclude_inputs [:suffix]
          custom_input :format, :map do
            allow_nil? false
            transform to: :formatted_suffix, using: implementation(take_suffix)
          end
          custom_input :formatted_suffix, :string do
            transform to: :suffix
          end
        end
      end
      calculations do
        calculate :label, :string, expr(slug <> arg(:suffix)) do
          argument :suffix, :string, allow_nil?: false
        end
      end
      actions do
        defaults [read, destroy, create: [:slug, :locale, :visible], update: [:visible]]
        read :lookup do
          get_by [:slug, :locale]
          filter expr(visible)
        end
      end
    end
    domain SparkExamples.NativeReadLookups do
      resources do
        resource #{inspect(NativeReadLookup)} do
          define :remove_native, action: :destroy, get_by: [:slug, :locale]
        end
        resource SparkExamples.ReadLookup do
          define :remove_spark, action: :destroy, get_by: [:slug, :locale]
        end
      end
    end
    """

    modules =
      [{"read_lookup.spark", source}]
      |> Ash.SparkFile.compile!(
        bindings: %{
          "top_options" => &NativeReadLookup.top_options/0,
          "take_suffix" => &NativeReadLookup.take_suffix/1
        }
      )
      |> Code.compile_string()

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for resource <- [NativeReadLookup, SparkExamples.ReadLookup] do
      assert %{get?: true, arguments: arguments} = Info.action(resource, :lookup)

      assert Enum.sort(Enum.map(arguments, &{&1.name, &1.type, &1.allow_nil?})) ==
               [{:locale, Ash.Type.String, false}, {:slug, Ash.Type.String, false}]

      visible = Ash.create!(resource, %{slug: "home", locale: "en", visible: true})
      other_locale = Ash.create!(resource, %{slug: "home", locale: "fr", visible: false})

      assert %{id: id} =
               resource
               |> Ash.Query.for_read(:lookup, %{slug: "home", locale: "en"})
               |> Ash.read_one!()

      assert id == visible.id

      assert is_nil(
               resource
               |> Ash.Query.for_read(:lookup, %{slug: "home", locale: "fr"})
               |> Ash.read_one!()
             )

      assert function_exported?(resource, :bang_only!, 0)
      refute function_exported?(resource, :bang_only, 0)
      refute function_exported?(resource, :can_bang_only?, 1)
      assert Enum.sort(Enum.map(apply(resource, :bang_only!, []), & &1.locale)) == ~w(en fr)

      assert {:ok, [%{locale: "fr"}]} = apply(resource, :top, [])
      assert {:ok, [%{locale: "fr"}]} = apply(resource, :host_top, [])

      assert {:ok, [%{locale: "en"}, %{locale: "fr"}]} =
               apply(resource, :top, [[query: [sort: [locale: :asc]]]])

      assert {:ok, %{id: ^id}} = apply(resource, :find, ["home", "en"])

      assert {:ok, "home!"} = apply(resource, :render, ["home", %{suffix: "!"}])
      assert {:error, %Ash.Error.Invalid{}} = apply(resource, :render, ["home", nil])

      assert_raise ArgumentError, ~r/Input\(s\) `suffix` not accepted/, fn ->
        apply(resource, :render, ["home", %{suffix: "!"}, [args: %{suffix: "?"}]])
      end

      assert {:ok, %{id: ^id, visible: false}} =
               apply(resource, :set_visible, ["home", "en", false])

      remove = if resource == NativeReadLookup, do: :remove_native, else: :remove_spark
      assert :ok = apply(SparkExamples.NativeReadLookups, remove, ["home", "en"])

      assert [%{id: remaining_id}] = Ash.read!(resource)
      assert remaining_id == other_locale.id
    end
  end

  test "native identities and self-referencing calculation types work through Ash", %{
    names: names
  } do
    for resource <- [Manifest.User, Map.fetch!(names, Manifest.User)] do
      params = %{email: "actor@example.test", name: "Actor"}
      %{id: id} = Ash.create!(resource, params, action: :create)

      assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, params, action: :create)
      assert Info.calculation(resource, :self).constraints[:instance_of] == resource

      assert %{self: %{__struct__: ^resource, id: ^id, name: "Actor"}} =
               Ash.get!(resource, id, load: [:self])
    end
  end

  defmodule PublishPolicyPost do
    use Ash.Resource,
      domain: Ash.Test.Domain,
      data_layer: Ash.DataLayer.Ets,
      authorizers: [Ash.Policy.Authorizer]

    ets do
      private? true
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string
      attribute :status, :atom
    end

    actions do
      defaults [:read, create: [:title, :status]]

      update :publish do
        require_atomic? false
        accept [:title, :status]
      end
    end

    policies do
      policy action_type([:read, :create]) do
        authorize_if always()
      end

      policy action(:publish) do
        authorize_if changing_attributes([:title, status: [from: :draft, to: :published]])
      end
    end
  end

  test "changing_attributes enforces the same transitions in Spark and native policies" do
    source = """
    spark 1
    resource SparkExamples.NativeParity.PublishPolicyPost do
      domain SparkExamples.TransitionParity
      storage ets

      ets do
        private? true
      end

      attributes do
        uuid_primary_key :id
        attribute :title, :string
        attribute :status, :atom
      end

      actions do
        defaults [:read, create: [:title, :status]]

        update :publish do
          require_atomic? false
          accept [:title, :status]
        end
      end

      policies do
        policy action_type([:read, :create]) do
          authorize_if always()
        end

        policy action(:publish) do
          authorize_if changing_attributes([:title, status: [from: :draft, to: :published]])
        end
      end
    end
    """

    spark = SparkExamples.NativeParity.PublishPolicyPost
    files = [{"publish.spark", source}]

    assert [] = Ash.SparkFile.Diagnostics.check(files)

    on_exit(fn ->
      for module <- [spark, SparkExamples.TransitionParity] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    for resource <- [PublishPolicyPost, spark] do
      draft = Ash.create!(resource, %{title: "Draft", status: :draft}, authorize?: true)
      archived = Ash.create!(resource, %{title: "Archived", status: :archived}, authorize?: true)

      for {record, attrs} <- [
            {draft, %{title: "Ready"}},
            {draft, %{status: :published}},
            {draft, %{title: "Ready", status: :archived}},
            {archived, %{title: "Ready", status: :published}}
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Ash.update(record, attrs, action: :publish, authorize?: true)
      end

      assert {:ok, %{title: "Ready", status: :published}} =
               Ash.update(draft, %{title: "Ready", status: :published},
                 action: :publish,
                 authorize?: true
               )
    end

    for {original, replacement, token, message} <- [
          {":title, status:", ":titel, status:", ":titel", "unknown attribute :titel"},
          {"status: [from:", "staus: [from:", "staus", "unknown attribute :staus"},
          {"status: [from:", "status: [form:", "form", "unknown option :form"}
        ] do
      invalid = String.replace(source, original, replacement)

      assert [%{severity: :error} = item] =
               Ash.SparkFile.Diagnostics.check([{"publish.spark", invalid}])

      line = Enum.at(String.split(invalid, "\n"), item.line - 1)
      assert binary_part(line, item.column, item.end_column - item.column) == token
      assert item.message =~ message
    end

    [prefix, _] = String.split(source, "changing_attributes(", parts: 2)

    labels = fn tail ->
      Ash.SparkFile.Completion.items(
        prefix <> "changing_attributes(" <> tail,
        [],
        %{},
        fn -> [source] end,
        source
      )
      |> Enum.map(& &1.label)
    end

    assert labels.("[:") == [":id", ":status", ":title"]
    assert labels.("[:title, :") == [":id", ":status"]
    assert "status" in labels.("[:title, ")
    assert labels.("status: [") == ["from", "to"]
    assert labels.("[:title, status: [from: :draft, ") == ["to"]
  end

  test "native temporal resources preserve each version across actions and history reads", %{
    names: names
  } do
    first = ~U[2020-01-01 00:00:00Z]
    renamed_at = ~U[2020-06-01 00:00:00Z]
    loaded_at = ~U[2021-06-01 00:00:00Z]
    cancelled_at = ~U[2022-06-01 00:00:00Z]

    for resource <- [EtsVersioned, Map.fetch!(names, EtsVersioned)] do
      original = Ash.create!(resource, %{id: 1, name: "original"}, as_of: first)

      renamed =
        Ash.update!(original, %{name: "renamed"}, action: :update_before_2021, as_of: renamed_at)

      with_calculation =
        Ash.update!(renamed, %{name: "loaded"}, action: :update_and_load, as_of: loaded_at)

      assert with_calculation.shout == "loaded!"

      assert %{name: "cancelled", valid_at: %Ash.Range{lower: ^cancelled_at}} =
               Ash.destroy!(with_calculation,
                 action: :cancel,
                 as_of: cancelled_at,
                 return_destroyed?: true
               )

      for {instant, name, upper} <- [
            {first, "original", renamed_at},
            {renamed_at, "renamed", loaded_at},
            {loaded_at, "loaded", cancelled_at},
            {cancelled_at, "cancelled", nil}
          ] do
        assert %{name: ^name, valid_at: %Ash.Range{lower: ^instant, upper: ^upper}} =
                 Ash.get!(resource, 1, as_of: instant)
      end
    end

    precise = ~U[2020-01-01 00:00:00.123456Z]

    for resource <- [Precise, Map.fetch!(names, Precise)] do
      assert %{valid_at: %Ash.Range{lower: ^precise}} =
               Ash.create!(resource, %{id: 1, name: "precise"}, as_of: precise)
    end
  end

  test "field policies redact an embedded attribute and relationships still load", %{names: names} do
    for resource <- [Post, Map.fetch!(names, Post)] do
      user = Info.relationship(resource, :representative).destination
      representative = Ash.create!(user, %{role: :representative}, authorize?: false)
      reporter = Ash.create!(user, %{role: :user}, authorize?: false)
      admin = Ash.create!(user, %{role: :admin}, authorize?: false)

      post =
        Ash.create!(resource, %{representative_id: representative.id, reporter_id: reporter.id},
          authorize?: false
        )

      visible = Ash.get!(resource, post.id, authorize?: true, actor: admin)
      redacted = Ash.get!(resource, post.id, authorize?: true, actor: reporter)

      assert visible.admin_notes == []
      assert %Ash.ForbiddenField{field: :admin_notes, type: :attribute} = redacted.admin_notes

      assert Ash.load!(visible, :representative, authorize?: false).representative.id ==
               representative.id
    end
  end

  test "field policies recognize which create action just ran", %{names: names} do
    for resource <- [User, Map.fetch!(names, User)] do
      special = create_with_loaded_field(resource, :special_create)
      ordinary = create_with_loaded_field(resource, :create)

      assert special.see_if_just_created == "was just created with special create"
      assert %Ash.ForbiddenField{field: :see_if_just_created} = ordinary.see_if_just_created
    end
  end

  test "field policies distinguish a direct read from loading through a relationship", %{
    names: names
  } do
    for ticket_resource <- [Ticket, Map.fetch!(names, Ticket)] do
      user = Info.relationship(ticket_resource, :reporter).destination
      reporter = Ash.create!(user, %{role: :user}, authorize?: false)
      representative = Ash.create!(user, %{role: :representative}, authorize?: false)

      ticket =
        Ash.create!(
          ticket_resource,
          %{
            representative_id: representative.id,
            reporter_id: reporter.id,
            internal_status: "open"
          },
          authorize?: false
        )

      direct = Ash.get!(ticket_resource, ticket.id, actor: reporter, authorize?: true)
      assert %Ash.ForbiddenField{field: :internal_status} = direct.internal_status

      loaded = Ash.load!(reporter, :tickets, actor: reporter, authorize?: true)
      assert [%{internal_status: "open"}] = loaded.tickets
    end
  end

  defp create_with_loaded_field(resource, action) do
    resource
    |> Ash.Changeset.for_create(action)
    |> Ash.Changeset.load(:see_if_just_created)
    |> Ash.create!(authorize?: true)
  end

  defp spark_module(resource) do
    ["Ash", "Test" | name] = Module.split(resource)
    Module.concat([SparkExamples.NativeParity | name])
  end

  defp spark_source(resource, names) do
    declarations =
      Enum.reduce(names, resource.declarations, fn {native, spark}, declarations ->
        Regex.replace(~r/#{Regex.escape(inspect(native))}(?![\w.])/, declarations, inspect(spark))
      end)
      |> then(&Regex.replace(~r/^(\s*)(public\?|default)\(([^\n]+)\)$/m, &1, "\\1\\2 \\3"))

    options =
      if String.contains?(resource.header, "primary_read_warning?: false"),
        do: "  use_options primary_read_warning?: false\n",
        else: ""

    source = """
    spark 1
    resource #{inspect(resource.spark)} do
      domain SparkExamples.NativeParity
      storage ets
    #{options}#{declarations}
    """

    {resource.file <> ".spark", source}
  end

  defp normalize(value, names) when is_atom(value), do: Map.get(names, value, value)
  defp normalize(value, names) when is_list(value), do: Enum.map(value, &normalize(&1, names))

  defp normalize(value, names) when is_tuple(value),
    do: value |> Tuple.to_list() |> normalize(names) |> List.to_tuple()

  defp normalize(value, names) when is_map(value) do
    value
    |> Map.drop([:__spark_metadata__])
    |> Map.to_list()
    |> Map.new(fn {key, entry} -> {key, normalize(entry, names)} end)
  end

  defp normalize(value, _names), do: value
end
