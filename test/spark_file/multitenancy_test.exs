# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.MultitenancyTest do
  use ExUnit.Case, async: false

  test "a tenant binding and an MFA drive native attribute multitenancy" do
    fixture = Path.join([__DIR__, "fixtures", "multitenancy.spark"])
    bindings = %{"tenant:parse-organization" => {__MODULE__, :parse_tenant, []}}

    modules =
      [{fixture, File.read!(fixture)}]
      |> Ash.SparkFile.compile!(bindings: bindings)
      |> Code.compile_string("generated_multitenancy.ex")

    resource = SparkExamples.Tenants.Comment

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource)

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    assert %{organization_id: 42} = Ash.create!(resource, %{body: "First"}, tenant: "org_42")
    assert %{organization_id: 99} = Ash.create!(resource, %{body: "Second"}, tenant: "org_99")

    assert [%{organization_id: 42, body: "First"}] = Ash.read!(resource, tenant: "org_42")
    assert [%{organization_id: 99, body: "Second"}] = Ash.read!(resource, tenant: "org_99")

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Invalid.TenantRequired{}]}} =
             Ash.read(resource)

    assert [42, 99] =
             resource
             |> Ash.read!(action: :all_tenants)
             |> Enum.map(& &1.organization_id)
             |> Enum.sort()

    assert {module, function, args} =
             Ash.Resource.Info.multitenancy_tenant_from_attribute(resource)

    assert apply(module, function, [42 | args]) == "org_42"
  end

  test "native ETS context multitenancy isolates records with the same primary key" do
    source = """
    spark 1
    resource SparkExamples.TenantContexts.Comment do
      domain SparkExamples.TenantContexts
      storage ets
      ets do private? true end
      multitenancy do strategy :context end
      attributes do
        uuid_primary_key :id, writable?: true
        attribute :body, :string, allow_nil?: false
      end
      actions do defaults [:read, create: [:id, :body]] end
    end
    """

    modules =
      [{"tenant_contexts.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_tenant_contexts.ex")

    resource = SparkExamples.TenantContexts.Comment
    tenant_a = "org_context_a"
    tenant_b = "org_context_b"

    on_exit(fn ->
      Ash.DataLayer.Ets.stop(resource, tenant_a)
      Ash.DataLayer.Ets.stop(resource, tenant_b)

      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    id = Ash.UUID.generate()
    assert %{id: ^id} = Ash.create!(resource, %{id: id, body: "First"}, tenant: tenant_a)
    assert %{id: ^id} = Ash.create!(resource, %{id: id, body: "Second"}, tenant: tenant_b)

    assert [%{id: ^id, body: "First"}] = Ash.read!(resource, tenant: tenant_a)
    assert [%{id: ^id, body: "Second"}] = Ash.read!(resource, tenant: tenant_b)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Invalid.TenantRequired{}]}} =
             Ash.read(resource)
  end

  test "tenant-scoped reads and aggregate bypass keep separate tenant boundaries" do
    source = """
    spark 1
    alias SparkExamples.TenantTotals.Comment, as: Comment
    resource SparkExamples.TenantTotals.Post do
      domain SparkExamples.TenantTotals
      storage ets
      ets do private? true end
      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end
      attributes do
        uuid_primary_key :id
        attribute :tenant_id, :string
        attribute :title, :string
      end
      actions do
        defaults [:read, create: [:title]]
        read :local do
          prepare build(load: [:local_count, :cross_tenant_count])
        end
        read :all_tenants do
          multitenancy :bypass
          prepare build(load: [:local_count, :cross_tenant_count])
        end
      end
      relationships do
        has_many :comments, Comment
      end
      aggregates do
        count :local_count, :comments
        count :cross_tenant_count, :comments do
          multitenancy :bypass
          filter expr(active? == true)
        end
      end
    end

    resource SparkExamples.TenantTotals.Comment do
      domain SparkExamples.TenantTotals
      storage ets
      ets do private? true end
      multitenancy do
        strategy :attribute
        attribute :tenant_id
      end
      attributes do
        uuid_primary_key :id
        attribute :tenant_id, :string
        attribute :post_id, :uuid
        attribute :active?, :boolean
      end
      actions do defaults [:read, create: [:post_id, :active?]] end
    end
    """

    file = "tenant_totals.spark"
    assert [] = Ash.SparkFile.Diagnostics.check([{file, source}])
    post = SparkExamples.TenantTotals.Post
    comment = SparkExamples.TenantTotals.Comment

    on_exit(fn ->
      for module <- [post, comment, SparkExamples.TenantTotals] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    first = Ash.create!(post, %{title: "A"}, tenant: "tenant-a")
    second = Ash.create!(post, %{title: "B"}, tenant: "tenant-b")

    for {parent, tenant, active?} <- [
          {first, "tenant-a", true},
          {first, "tenant-b", true},
          {first, "tenant-b", false},
          {second, "tenant-b", true}
        ] do
      Ash.create!(comment, %{post_id: parent.id, active?: active?}, tenant: tenant)
    end

    totals = fn records ->
      Enum.map(records, &{&1.title, &1.local_count, &1.cross_tenant_count})
    end

    assert [{"A", 1, 2}] = totals.(Ash.read!(post, action: :local, tenant: "tenant-a"))
    assert [{"B", 1, 1}] = totals.(Ash.read!(post, action: :local, tenant: "tenant-b"))

    assert [{"A", 1, 2}, {"B", 0, 1}] =
             post
             |> Ash.read!(action: :all_tenants, tenant: "tenant-a")
             |> totals.()
             |> Enum.sort()
  end

  test "unsupported aggregate bypass reports the option range and agrees with native reads" do
    source = """
    spark 1
    alias SparkExamples.AggregateScope.Child, as: Child

    resource SparkExamples.AggregateScope.Source do
      domain SparkExamples.AggregateScope
      storage ets
      attributes do uuid_primary_key :id end
      actions do defaults [:read] end
      relationships do
        has_many :children, Child, destination_attribute: :parent_id
      end
      aggregates do
        count :path_bypass, :children, multitenancy: :bypass
        count :unrelated_bypass, Child do
          multitenancy :bypass
        end
        count :unresolved_target, SparkExamples.AggregateScope.Missing, multitenancy: :bypass
        count :valid_count, :children
      end
    end

    resource SparkExamples.AggregateScope.Child do
      domain SparkExamples.AggregateScope
      storage ets
      multitenancy do strategy :context end
      attributes do
        uuid_primary_key :id
        attribute :parent_id, :uuid
      end
      actions do defaults [:read] end
      relationships do
        belongs_to :parent, SparkExamples.AggregateScope.Source, define_attribute?: false
      end
      aggregates do
        count :local_bypass, :parent, multitenancy: :bypass
      end
    end
    """

    source_resource = SparkExamples.AggregateScope.Source
    child = SparkExamples.AggregateScope.Child

    on_exit(fn ->
      for module <- [source_resource, child, SparkExamples.AggregateScope] do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    diagnostics = Ash.SparkFile.Diagnostics.check([{"scope.spark", source}])
    assert length(diagnostics) == 4

    assert Enum.any?(diagnostics, fn diagnostic ->
             diagnostic.severity == :warning and
               String.contains?(
                 diagnostic.message,
                 "No such resource SparkExamples.AggregateScope.Missing"
               )
           end)

    for {resource, aggregate, detail} <- [
          {source_resource, :path_bypass, "in relationship `children`"},
          {source_resource, :unrelated_bypass, inspect(child)},
          {child, :local_bypass, inspect(child)}
        ] do
      assert %{
               file: "scope.spark",
               severity: :error,
               line: line,
               column: start,
               end_column: finish
             } =
               diagnostic =
               Enum.find(diagnostics, &String.contains?(&1.message, "Aggregate `#{aggregate}`"))

      assert diagnostic.message =~ detail

      assert binary_part(Enum.at(String.split(source, "\n"), line - 1), start, finish - start) ==
               ":bypass"

      assert {:error, error} =
               resource
               |> Ash.Query.load(aggregate)
               |> Ash.read(tenant: "tenant-a")

      assert Exception.message(error) =~ diagnostic.message
    end
  end

  def parse_tenant("org_" <> id), do: String.to_integer(id)

  def format_tenant(id, prefix), do: prefix <> Integer.to_string(id)
end
