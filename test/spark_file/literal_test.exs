# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.LiteralTest do
  use ExUnit.Case, async: false

  test "typed literals survive Ash action defaults, constraints and expressions" do
    source = """
    spark 1
    typed_struct SparkExamples.Literals.Tag {
        typed_struct {
            field name, string, allow_nil?: false
        }
    }
    resource SparkExamples.Literals.Entry {
        domain SparkExamples.Literals
        storage ets
        attributes {
            id uuid primary_key
            attribute expires, date, default: date("2026-12-04")
            attribute opens_at, time, default: time("08:30:00")
            attribute closes_at, naive_datetime, default: naive_datetime("2026-12-04T17:30:00")
            attribute stamped_at, utc_datetime_usec, default: utc_datetime("2026-12-04T14:05:09.123456+03:00")
            attribute balance, decimal, constraints: [
                min: decimal("-0.99")
            ], default: decimal("10.10")
            attribute title, ci_string, default: ci_string("Føø")
            attribute delay, duration, default: duration(day: 1, microsecond: (1000, 6))
            attribute tag, SparkExamples.Literals.Tag, default: struct(SparkExamples.Literals.Tag, %{name: "base"})
            attribute rate, float, default: 2.5e-4
            attribute extra, map, default: %{
                :"external-id" => "abc",
                -1 => "negative",
                date("2026-12-04") => "scheduled",
                mode: [:"with space", :*],
            }
        }
        actions {
            defaults [read, create: [balance]]
        }
        calculations {
            calculate total, decimal, expr(balance + decimal("0.20"))
            calculate on_time, boolean, expr(if(expires >= date("2026-12-01"),
                do: true,
                else: false,
            ))
            calculate external_id, string, expr(extra[:"external-id"])
            calculate rounded, float, expr(1e2 * rate)
            calculate tomorrow, date, expr(expires + duration(day: 1))
            calculate alternate_tag, SparkExamples.Literals.Tag, expr(struct(SparkExamples.Literals.Tag, %{name: "derived"}))
        }
    }
    """

    modules =
      [{"literals.spark", source}]
      |> Ash.SparkFile.compile!()
      |> Code.compile_string("generated_literals.ex")

    on_exit(fn ->
      Enum.each(modules, fn {module, _binary} ->
        :code.purge(module)
        :code.delete(module)
      end)
    end)

    resource = SparkExamples.Literals.Entry
    assert {:error, %Ash.Error.Invalid{}} = Ash.create(resource, %{balance: "-1.00"})

    record =
      resource
      |> Ash.create!(%{})
      |> Ash.load!([:total, :on_time, :external_id, :rounded, :tomorrow, :alternate_tag])

    assert record.expires == ~D[2026-12-04]
    assert record.opens_at == ~T[08:30:00]
    assert record.closes_at == ~N[2026-12-04 17:30:00]
    assert record.stamped_at == ~U[2026-12-04 11:05:09.123456Z]
    assert record.title == Ash.CiString.new("Føø")
    assert record.delay == Duration.new!(day: 1, microsecond: {1000, 6})
    assert record.tomorrow == ~D[2026-12-05]
    assert record.tag == %{__struct__: SparkExamples.Literals.Tag, name: "base"}
    assert record.alternate_tag == %{__struct__: SparkExamples.Literals.Tag, name: "derived"}
    assert Decimal.equal?(record.balance, Decimal.new("10.10"))
    assert Decimal.equal?(record.total, Decimal.new("10.30"))
    assert record.on_time
    assert record.external_id == "abc"
    assert_in_delta record.rounded, 0.025, 0.00001
    assert record.extra[-1] == "negative"
    assert record.extra[~D[2026-12-04]] == "scheduled"
    assert record.extra.mode == [:"with space", :*]
  end

  test "invalid declarative literals report their Spark source" do
    source = """
    spark 1
    resource Example.Entry {
        domain Example
        attributes {
            attribute due, date, default: date("2026-02-30")
        }
    }
    """

    error =
      assert_raise CompileError, ~r/invalid date literal: :invalid_date/, fn ->
        Ash.SparkFile.compile!([{"literals.spark", source}])
      end

    assert error.file == "literals.spark"
    assert error.line == 5
  end
end
