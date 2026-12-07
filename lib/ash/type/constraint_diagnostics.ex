# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.Type.ConstraintDiagnostics do
  @moduledoc false

  # The diagnostic compiler initializes the native types in this process.
  # Keep the path and failures scoped to that compilation.
  def collect(fun) do
    previous = Process.put(__MODULE__, {[], []})

    try do
      result = fun.()
      {_, errors} = Process.get(__MODULE__)
      {result, errors}
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  def init(type, constraints, path) do
    case Process.get(__MODULE__) do
      nil ->
        Ash.Type.init(type, constraints)

      {parent, errors} ->
        Process.put(__MODULE__, {parent ++ path, errors})

        try do
          Ash.Type.init(type, constraints)
        after
          {_, errors} = Process.get(__MODULE__)
          Process.put(__MODULE__, {parent, errors})
        end
    end
  end

  def validate(options, schema) do
    result = Spark.Options.validate(options, schema)

    case {Process.get(__MODULE__), result} do
      {{parent, errors}, {:error, %Spark.Options.ValidationError{key: key} = error}}
      when is_atom(key) and not is_nil(key) ->
        if Enum.all?(error.keys_path, &is_atom/1) do
          failure =
            {parent ++ error.keys_path ++ [key], error.value, Exception.format(:error, error)}

          Process.put(__MODULE__, {parent, [failure | errors]})
        end

      _ ->
        :ok
    end

    result
  end

  def report(path, constraints, message) do
    case Process.get(__MODULE__) do
      {parent, errors} ->
        failure = {parent ++ path, get_in(constraints, path), message}
        Process.put(__MODULE__, {parent, [failure | errors]})
        :ok

      nil ->
        :ok
    end
  end
end
