# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.DiagnosticsTest do
  use ExUnit.Case, async: false

  alias Ash.SparkFile.Diagnostics

  test "syntax errors retain the exact Spark location" do
    assert [%{file: "invalid.spark", line: 2, severity: :error, message: message}] =
             Diagnostics.check([{"invalid.spark", "spark 1\nresource Example.Invalid do"}])

    assert message =~ "unclosed block"
  end

  test "native Ash errors point back to the Spark declaration" do
    source = """
    spark 1

    resource SparkDiagnostics.BadType do
      storage embedded
      attributes do
        attribute label, :not_a_real_type
      end
    end
    """

    assert [%{file: "invalid_type.spark", line: 3, severity: :error, message: message}] =
             Diagnostics.check([{"invalid_type.spark", source}])

    assert message =~ ":not_a_real_type"
  end

  test "compiler warnings retain their severity and identify the originating Spark file" do
    source = """
    spark 1

    reactor SparkDiagnostics.Warning do
      input value
      collect output do
        argument value, input(value)
      end
      return output
    end
    """

    on_exit(fn ->
      :code.purge(SparkDiagnostics.Warning)
      :code.delete(SparkDiagnostics.Warning)
    end)

    diagnostics = Diagnostics.check([{"warnings.spark", source}])
    assert diagnostics != []

    assert Enum.all?(diagnostics, fn diagnostic ->
             diagnostic.file == "warnings.spark" && diagnostic.line == 3 &&
               diagnostic.severity == :warning
           end)

    assert Enum.any?(diagnostics, &(&1.message =~ "@_spark_dsl_opts"))
  end
end
