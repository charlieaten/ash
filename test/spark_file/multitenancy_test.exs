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

    assert {module, function, args} =
             Ash.Resource.Info.multitenancy_tenant_from_attribute(resource)

    assert apply(module, function, [42 | args]) == "org_42"
  end

  def parse_tenant("org_" <> id), do: String.to_integer(id)

  def format_tenant(id, prefix), do: prefix <> Integer.to_string(id)
end
