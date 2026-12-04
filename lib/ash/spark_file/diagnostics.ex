# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Diagnostics do
  @moduledoc false

  # Run in a short-lived compiler process. Compiling a project can load its
  # modules and run Ash and Spark compile-time hooks.
  def check(sources, opts \\ []) do
    {source, locations} = Ash.SparkFile.compile_with_locations!(sources, opts)
    generated = Path.expand("ash_spark_diagnostics.ex")

    {failure, messages} =
      Code.with_diagnostics(fn ->
        try do
          Code.compile_string(source, generated)
          nil
        rescue
          error -> {error, __STACKTRACE__}
        end
      end)

    diagnostics =
      Enum.flat_map(messages, fn message ->
        if message.file == generated do
          [diagnostic(locations, line(message.position), message.severity, message.message)]
        else
          []
        end
      end)
      |> Enum.uniq()

    if failure && !Enum.any?(diagnostics, &(&1.severity == :error)) do
      {error, stacktrace} = failure
      error_line = Map.get(error, :line) || stack_line(stacktrace, generated)
      diagnostics ++ [diagnostic(locations, error_line, :error, Exception.message(error))]
    else
      diagnostics
    end
  rescue
    error in CompileError ->
      [%{file: error.file, line: error.line, severity: :error, message: error.description}]
  end

  defp diagnostic(locations, line, severity, message) do
    location =
      Enum.find(locations, fn location -> line >= location.first && line <= location.last end) ||
        List.first(locations)

    %{file: location.file, line: location.line, severity: severity, message: message}
  end

  defp line({line, _column}), do: line
  defp line(line), do: line || 1

  defp stack_line(stacktrace, generated) do
    Enum.find_value(stacktrace, 1, fn {_, _, _, location} ->
      if to_string(location[:file]) == generated, do: location[:line]
    end)
  end
end
