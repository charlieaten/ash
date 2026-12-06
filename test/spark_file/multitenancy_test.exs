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

  def parse_tenant("org_" <> id), do: String.to_integer(id)

  def format_tenant(id, prefix), do: prefix <> Integer.to_string(id)
end
