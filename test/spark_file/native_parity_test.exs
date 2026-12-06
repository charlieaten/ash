# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.NativeParityTest do
  use ExUnit.Case, async: false

  alias Ash.Resource.Info
  alias Ash.Test.Manifest.{TenantSetting, TodoComment}
  alias Ash.Test.Support.PolicyField.{Post, User}

  @test_root Path.expand("..", __DIR__)
  @native_files Enum.map(
                  ~w(aggregate_child aggregate_holder aggregate_source post_comment tenant_setting
                    todo_comment user_settings),
                  &"support/manifest/resources/#{&1}.ex"
                ) ++ ["support/policy_field/resources/post.ex"]

  setup_all do
    resources =
      for path <- @native_files do
        source = File.read!(Path.join(@test_root, path))
        [_, native] = Regex.run(~r/^defmodule (\S+) do$/m, source)
        native = Module.concat([native])
        [header, declarations] = String.split(source, "\n  ets do", parts: 2)

        %{
          file: path,
          native: native,
          spark: Module.concat(SparkExamples.NativeParity, Module.split(native) |> List.last()),
          header: header,
          declarations: "  ets do" <> declarations
        }
      end

    names = Map.new(resources, &{&1.native, &1.spark})

    modules =
      resources
      |> Enum.map(&spark_source(&1, names))
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_native_resource_parity.ex")

    on_exit(fn ->
      for {module, _binary} <- modules do
        :code.purge(module)
        :code.delete(module)
      end
    end)

    %{names: names}
  end

  test "whole resources expose the same metadata after native compilation", %{names: names} do
    sections = [
      :attributes,
      :relationships,
      :actions,
      :calculations,
      :identities,
      :aggregates,
      :primary_key,
      :multitenancy_strategy,
      :multitenancy_attribute
    ]

    for {native, spark} <- names do
      for section <- sections do
        assert normalize(apply(Info, section, [native]), names) ==
                 normalize(apply(Info, section, [spark]), %{}),
               "#{inspect(native)} differs in #{section}"
      end

      for section <- [:policies, :field_policies] do
        assert normalize(apply(Ash.Policy.Info, section, [native]), names) ==
                 normalize(apply(Ash.Policy.Info, section, [spark]), %{}),
               "#{inspect(native)} differs in #{section}"
      end
    end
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

  test "field policies redact an embedded attribute and relationships still load", %{names: names} do
    representative = Ash.create!(User, %{role: :representative}, authorize?: false)
    reporter = Ash.create!(User, %{role: :user}, authorize?: false)
    admin = Ash.create!(User, %{role: :admin}, authorize?: false)

    for resource <- [Post, Map.fetch!(names, Post)] do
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
