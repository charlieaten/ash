# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Literal do
  @moduledoc false

  import Ash.SparkFile, only: [error!: 2, module!: 2]
  alias Ash.SparkFile.{Identifier, Parser}

  @formats %{
    "date" => {Date, :from_iso8601},
    "time" => {Time, :from_iso8601},
    "naive_datetime" => {NaiveDateTime, :from_iso8601},
    "utc_datetime" => {DateTime, :from_iso8601}
  }
  @native_temporal %{
    "Date.new!" => {Date, :new!, [3, 4]},
    "Date.from_iso8601!" => {Date, :from_iso8601!, [1, 2]},
    "Time.new!" => {Time, :new!, [3, 4, 5]},
    "Time.from_iso8601!" => {Time, :from_iso8601!, [1, 2]},
    "NaiveDateTime.new!" => {NaiveDateTime, :new!, [2, 6, 7, 8]},
    "NaiveDateTime.from_iso8601!" => {NaiveDateTime, :from_iso8601!, [1, 2]},
    "DateTime.new!" => {DateTime, :new!, [2, 3, 4]},
    "DateTime.from_naive!" => {DateTime, :from_naive!, [2, 3]},
    "DateTime.from_unix!" => {DateTime, :from_unix!, [1, 2, 3]}
  }
  @temporal_units ~w(second millisecond microsecond nanosecond native seconds milliseconds microseconds nanoseconds)
  @duration_constructors ["duration", "Duration.new!"]
  @timer_constructors %{
    ":timer.seconds" => {:seconds, 1},
    ":timer.minutes" => {:minutes, 1},
    ":timer.hours" => {:hours, 1},
    ":timer.hms" => {:hms, 3}
  }
  @constructors Map.keys(@formats) ++
                  Map.keys(@native_temporal) ++
                  Map.keys(@timer_constructors) ++
                  @duration_constructors ++
                  [
                    "decimal",
                    "Decimal.new",
                    "Decimal.from_float",
                    "ci_string",
                    "Ash.CiString.new",
                    "Ash.Range.empty",
                    "regex",
                    "Regex.compile!",
                    "bytes",
                    "range"
                  ]

  @temporal_sigils %{?D => "date", ?T => "time", ?N => "naive_datetime", ?U => "utc_datetime"}

  defguard is_constructor(name) when name in @constructors

  @unescaped_interpolation ~r/\A(?:\\[\s\S]|[^\\])*?\#\{/

  @character_escapes %{
    ?0 => 0,
    ?a => 7,
    ?b => 8,
    ?d => 127,
    ?e => 27,
    ?f => 12,
    ?n => 10,
    ?r => 13,
    ?s => 32,
    ?t => 9,
    ?v => 11
  }

  def character!("?" <> body = token, file, position) do
    case body do
      <<?\\, codepoint::utf8>> -> Map.get(@character_escapes, codepoint, codepoint)
      <<codepoint::utf8>> -> codepoint
      _ -> Ash.SparkFile.Parser.error!(file, {token, position}, "expected a character after '?'")
    end
  end

  @sigil_names Map.merge(@temporal_sigils, %{
                 ?i => "case-insensitive string",
                 ?r => "regex",
                 ?R => "regex",
                 ?w => "word list",
                 ?W => "word list",
                 ?s => "string",
                 ?S => "string",
                 ?c => "charlist",
                 ?C => "charlist"
               })

  @sigil_delimiters %{?( => ?), ?[ => ?], ?{ => ?}, ?< => ?>}

  defguard is_static_sigil(kind) when is_map_key(@sigil_names, kind)

  def emit_capture({:capture, module, function, arity}, node) do
    receiver =
      case module do
        "__MODULE__" -> {:__MODULE__, [], nil}
        {:symbol, name} -> String.to_atom(name)
        name -> module!(node, name)
      end

    target = {{:., [], [receiver, String.to_atom(function)]}, [], []}
    {:&, [], [{:/, [], [target, arity]}]}
  end

  def quoted_text!(":" <> quoted = token, file, position) do
    location = {token, position}
    name = decode_quoted_text!(quoted, file, location, "quoted symbol")

    if String.valid?(name),
      do: name,
      else: Ash.SparkFile.Parser.error!(file, location, "quoted symbols require valid UTF-8")
  end

  def quoted_text!(token, file, position),
    do: decode_quoted_text!(token, file, {token, position}, "string")

  defp decode_quoted_text!(<<?", body::binary>> = token, file, location, kind) do
    case Jason.decode(token) do
      {:ok, value} ->
        value

      {:error, _} ->
        if String.ends_with?(body, ~s|"|) do
          # Unlike parsing Elixir source, unescaping never evaluates or expands interpolation.
          body |> binary_part(0, byte_size(body) - 1) |> Macro.unescape_string()
        else
          Ash.SparkFile.Parser.error!(file, location, "invalid #{kind}")
        end
    end
  rescue
    error in ArgumentError ->
      Ash.SparkFile.Parser.error!(file, location, "invalid #{kind}: #{Exception.message(error)}")
  end

  def string_heredoc!(token, file, position, mode \\ :static) do
    case Code.string_to_quoted(token, emit_warnings: false) do
      {:ok, value} when is_binary(value) ->
        value

      {:ok, {:<<>>, _metadata, parts}} when mode == :template ->
        parts

      {:ok, _} ->
        Ash.SparkFile.Parser.error!(
          file,
          {token, position},
          "string heredocs require static text"
        )

      {:error, reason} ->
        invalid_literal!(file, {token, position}, "string heredoc", reason)
    end
  end

  def charlist!(token, file, position), do: static_sigil!("~c" <> token, file, position, token)

  def static_sigil!(<<"~", kind, open, body::binary>> = token, file, position, spelling \\ nil) do
    location = {spelling || token, position}
    name = Map.fetch!(@sigil_names, kind)

    if body in ["", ~s|""|, ~s|''|] do
      close = Map.get(@sigil_delimiters, open, open)
      delimiter = String.duplicate(<<close>>, byte_size(body) + 1)
      description = if kind in [?w, ?W], do: name, else: "#{name} literal"

      Ash.SparkFile.Parser.error!(
        file,
        location,
        "unclosed #{description}; expected '#{delimiter}'"
      )
    end

    if kind in [?i, ?r, ?w, ?s, ?c] and Regex.match?(@unescaped_interpolation, body) do
      dynamic =
        case kind do
          ?r -> "regex literals require a static pattern"
          ?w -> "word lists require static text"
          _ -> "#{name} literals require static text"
        end

      Ash.SparkFile.Parser.error!(file, location, dynamic)
    end

    # Read Elixir's delimiter escapes and heredoc indentation without evaluating any code.
    case Code.string_to_quoted(token, emit_warnings: kind != ?R) do
      {:ok, {_sigil, metadata, [{:<<>>, _, [text]}, modifiers]}} when is_binary(text) ->
        static_sigil_value!(kind, metadata[:delimiter], text, modifiers, file, location)

      {:ok, _} ->
        Ash.SparkFile.Parser.error!(file, location, "expected a static #{name} literal")

      {:error, {metadata, _, _} = reason} when kind == ?i ->
        if Keyword.has_key?(metadata, :expected_delimiter) do
          Ash.SparkFile.Parser.error!(file, location, "unclosed case-insensitive string")
        else
          invalid_literal!(file, location, name, reason)
        end

      {:error, {metadata, _, _} = reason} ->
        case metadata[:expected_delimiter] do
          delimiter
          when not is_nil(delimiter) and is_map_key(@temporal_sigils, kind) ->
            Ash.SparkFile.Parser.error!(
              file,
              location,
              "unclosed #{name} literal; expected '#{delimiter}'"
            )

          _ ->
            invalid_literal!(file, location, name, reason)
        end
    end
  rescue
    error in ArgumentError ->
      invalid_literal!(
        file,
        {spelling || token, position},
        Map.fetch!(@sigil_names, kind),
        Exception.message(error)
      )
  end

  defp static_sigil_value!(?i, _delimiter, text, modifiers, _file, _location),
    do: {:literal, Ash.CiString.sigil_i(text, modifiers)}

  defp static_sigil_value!(kind, delimiter, pattern, flags, file, location)
       when kind in [?r, ?R] do
    {source, delimiter} =
      if kind == ?R,
        do: {pattern, :raw},
        else: {Macro.unescape_string(pattern, &(&1 == :newline)), delimiter}

    case Regex.compile(source, List.to_string(flags)) do
      {:ok, _regex} -> {:regex_sigil, delimiter, pattern, flags}
      {:error, reason} -> invalid_literal!(file, location, "regex", reason)
    end
  end

  defp static_sigil_value!(kind, _delimiter, text, modifiers, file, location)
       when kind in [?w, ?W] do
    words = kind |> sigil_text(text) |> String.split()

    values =
      case modifiers do
        [] -> words
        [?s] -> words
        [?a] -> Enum.map(words, &String.to_atom/1)
        [?c] -> Enum.map(words, &String.to_charlist/1)
        _ -> Ash.SparkFile.Parser.error!(file, location, "expected word list modifier a, s, or c")
      end

    {:literal, values}
  end

  defp static_sigil_value!(kind, _delimiter, text, [], file, location)
       when is_map_key(@temporal_sigils, kind) do
    name = Map.fetch!(@temporal_sigils, kind)
    value = String.replace_suffix(text, " Calendar.ISO", "")

    case parse_iso(name, value) do
      {:ok, literal} -> {:literal, literal}
      {:ok, datetime, 0} -> {:literal, datetime}
      {:ok, _, _offset} -> invalid_literal!(file, location, name, :non_utc_offset)
      {:error, reason} -> invalid_literal!(file, location, name, reason)
    end
  end

  defp static_sigil_value!(kind, _delimiter, text, [], _file, _location) do
    text = sigil_text(kind, text)
    {:literal, if(kind in [?c, ?C], do: String.to_charlist(text), else: text)}
  end

  defp static_sigil_value!(kind, _delimiter, _text, _modifiers, file, location) do
    name = Map.fetch!(@sigil_names, kind)
    Ash.SparkFile.Parser.error!(file, location, "#{name} literals do not accept modifiers")
  end

  defp sigil_text(kind, text) when kind in [?w, ?s, ?c], do: Macro.unescape_string(text)
  defp sigil_text(_kind, text), do: text

  def emit_bitstring({:bitstring, segments}) do
    {:<<>>, [], Enum.map(segments, &emit_bitstring_segment/1)}
  end

  defp emit_bitstring_segment({value, specs}) do
    value = if match?({:bitstring, _}, value), do: emit_bitstring(value), else: value

    case Enum.map(specs, &emit_bitstring_specifier/1) do
      [] ->
        value

      [first | rest] ->
        spec = Enum.reduce(rest, first, fn next, previous -> {:-, [], [previous, next]} end)
        {:"::", [], [value, spec]}
    end
  end

  defp emit_bitstring_specifier({name, args}), do: {name, [], args}
  defp emit_bitstring_specifier(size), do: size

  def emit_integer_range!([{:literal, first}, {:literal, last}], _node) do
    step = if first <= last, do: 1, else: -1
    Macro.escape(Range.new(first, last, step))
  end

  def emit_integer_range!([{:literal, _}, {:literal, _}, {:literal, 0}], node),
    do: error!(node, "a range step cannot be zero")

  def emit_integer_range!([{:literal, first}, {:literal, last}, {:literal, step}], _node),
    do: Macro.escape(Range.new(first, last, step))

  def emit_regex_sigil({:regex_sigil, :raw, pattern, flags}),
    do: regex_ast(pattern, List.to_string(flags))

  def emit_regex_sigil({:regex_sigil, delimiter, pattern, flags}) do
    {:sigil_r, [delimiter: delimiter], [{:<<>>, [], [pattern]}, flags]}
  end

  defp invalid_literal!(file, location, name, reason) do
    Ash.SparkFile.Parser.error!(file, location, "invalid #{name} literal: #{inspect(reason)}")
  end

  # Module attributes are declared in value syntax, which stores strings, numbers,
  # and containers differently from the expression parser.
  def argument_value({:constant_expression, value}), do: argument_value(value)
  def argument_value({:string, value}), do: {:literal, value}

  def argument_value({kind, values}) when kind in [:list, :tuple, :map],
    do: {kind, Enum.map(values, &argument_value/1)}

  def argument_value({:call, name, arguments}),
    do: {:call, name, Enum.map(arguments, &argument_value/1)}

  def argument_value({:option, name, value}), do: {:option, name, argument_value(value)}

  def argument_value({kind, key, value}) when kind in [:entry, :map_entry],
    do: {kind, argument_value(key), argument_value(value)}

  def argument_value(values) when is_list(values),
    do: {:list, Enum.map(values, &argument_value/1)}

  def argument_value("true"), do: {:literal, true}
  def argument_value("false"), do: {:literal, false}
  def argument_value("nil"), do: {:literal, nil}
  def argument_value("__MODULE__"), do: {:reference, ["__MODULE__"]}

  def argument_value(value) when is_binary(value) do
    case Parser.number(value) do
      {:ok, number} ->
        {:literal, number}

      :error ->
        cond do
          Parser.module_name?(value) -> {:reference, String.split(value, ".")}
          Identifier.name?(value) -> {:symbol, value}
          true -> value
        end
    end
  end

  def argument_value(value), do: value

  def emit!(name, arguments, node) do
    case parse_literal(name, Enum.map(arguments, &argument_value/1)) do
      {:ok, value} -> Macro.escape(value)
      {:runtime_ast, ast} -> ast
      {:error, reason} -> error!(node, "invalid #{name} literal: #{reason}")
    end
  end

  def struct!(name, {:%{}, _, _} = fields, node),
    do: {:%, [], [module!(node, name), fields]}

  def struct!(_, _, node), do: error!(node, "expected struct(ModuleName, %{fields})")

  defp parse_literal(name, [{:literal, value}])
       when is_map_key(@formats, name) and is_binary(value) do
    case parse_iso(name, value) do
      {:ok, literal} -> {:ok, literal}
      {:ok, datetime, _offset} -> {:ok, datetime}
      {:error, reason} -> {:error, inspect(reason)}
    end
  end

  defp parse_literal(name, arguments) when is_map_key(@native_temporal, name) do
    {module, function, arities} = Map.fetch!(@native_temporal, name)

    with true <- length(arguments) in arities,
         {:ok, values} <- temporal_values(arguments) do
      {:ok, apply(module, function, values)}
    else
      false -> {:error, "expected #{Enum.join(arities, " or ")} arguments"}
      :error -> {:error, "expected static temporal arguments"}
      {:error, _} = error -> error
    end
  rescue
    error in [ArgumentError, FunctionClauseError] -> {:error, Exception.message(error)}
  end

  defp parse_literal(name, arguments) when is_map_key(@timer_constructors, name) do
    {function, arity} = Map.fetch!(@timer_constructors, name)

    if length(arguments) == arity &&
         Enum.all?(arguments, &match?({:literal, value} when is_number(value), &1)) do
      {:ok, apply(:timer, function, Enum.map(arguments, &elem(&1, 1)))}
    else
      {:error, "expected #{arity} numeric literal argument(s)"}
    end
  rescue
    error in ArithmeticError -> {:error, Exception.message(error)}
  end

  defp parse_literal("decimal", [{:literal, value}]) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, "expected a decimal number in a string"}
    end
  end

  defp parse_literal("decimal", [{:literal, value}]) when is_integer(value),
    do: {:ok, Decimal.new(value)}

  defp parse_literal("Decimal.new", [
         {:literal, sign},
         coefficient,
         {:literal, exponent}
       ])
       when sign in [-1, 1] and is_integer(exponent) do
    case coefficient do
      {:literal, value} when is_integer(value) and value >= 0 ->
        {:ok, Decimal.new(sign, value, exponent)}

      {:symbol, "NaN"} ->
        {:ok, Decimal.new(sign, :NaN, exponent)}

      {:symbol, "inf"} ->
        {:ok, Decimal.new(sign, :inf, exponent)}

      _ ->
        {:error, "expected a non-negative integer, :NaN, or :inf coefficient"}
    end
  end

  defp parse_literal("Decimal.new", [{:literal, text}, {:list, limits}]) when is_binary(text),
    do: parse_decimal_with_limits(text, limits)

  defp parse_literal("Decimal.new", [{:literal, text} | [{:option, _, _} | _] = limits])
       when is_binary(text),
       do: parse_decimal_with_limits(text, limits)

  defp parse_literal("Decimal.new", [{:call, name, arguments}])
       when name in ["Decimal.new", "Decimal.from_float", "decimal"],
       do: parse_literal(name, arguments)

  defp parse_literal("Decimal.new", arguments), do: parse_literal("decimal", arguments)

  defp parse_literal("Decimal.from_float", [{:literal, value}]) when is_float(value),
    do: {:ok, Decimal.from_float(value)}

  defp parse_literal("Decimal.from_float", _), do: {:error, "expected one static float"}

  defp parse_literal("bytes", arguments) do
    if Enum.all?(
         arguments,
         &match?({:literal, byte} when is_integer(byte) and byte in 0..255, &1)
       ) do
      {:ok, :erlang.list_to_binary(Enum.map(arguments, &elem(&1, 1)))}
    else
      {:error, "expected integer bytes from 0 to 255"}
    end
  end

  defp parse_literal("Ash.Range.empty", []), do: {:ok, Ash.Range.empty()}
  defp parse_literal("Ash.Range.empty", _), do: {:error, "expected no arguments"}

  defp parse_literal("range", [{:symbol, "empty"}]), do: {:ok, Ash.Range.empty()}

  defp parse_literal("range", [lower, upper | options]) do
    with {:ok, lower} <- range_bound(lower, :lower),
         {:ok, upper} <- range_bound(upper, :upper),
         {:ok, bounds} <- range_bounds(options) do
      {:ok, %Ash.Range{lower: lower, upper: upper, bounds: bounds}}
    end
  end

  defp parse_literal("range", _),
    do: {:error, "expected a lower and upper bound or :empty"}

  defp parse_literal("ci_string", [{:literal, value}]) when is_binary(value),
    do: {:ok, Ash.CiString.new(value)}

  defp parse_literal("ci_string", [{:literal, value}, {:symbol, casing}])
       when is_binary(value) and casing in ["lower", "upper"],
       do: {:ok, Ash.CiString.new(value, String.to_existing_atom(casing))}

  defp parse_literal("ci_string", _),
    do: {:error, "expected a string and optional :lower or :upper casing"}

  defp parse_literal("Ash.CiString.new", [value]),
    do: parse_literal("Ash.CiString.new", [value, {:literal, nil}])

  defp parse_literal("Ash.CiString.new", [value, casing]) do
    with {:ok, value} <- ci_string_input(value),
         {:ok, casing} <- ci_string_casing(casing) do
      {:ok, Ash.CiString.new(value, casing)}
    end
  end

  defp parse_literal("Ash.CiString.new", _),
    do: {:error, "expected a string, case-insensitive string, or nil and optional casing"}

  defp parse_literal("Duration.new!", []), do: {:error, "expected one list or map of parts"}

  defp parse_literal(name, arguments) when name in @duration_constructors do
    case arguments |> duration_entries() |> duration_parts() do
      {:ok, parts} ->
        {:ok, Duration.new!(parts)}

      :error ->
        {:error, "expected named integer parts and optional microsecond: (value, precision)"}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp parse_literal(name, [{:literal, pattern}])
       when name in ["regex", "Regex.compile!"] and is_binary(pattern),
       do: compile_regex(pattern, "")

  defp parse_literal(name, [{:literal, pattern}, {:literal, flags}])
       when name in ["regex", "Regex.compile!"] and is_binary(pattern) and is_binary(flags),
       do: compile_regex(pattern, flags)

  defp parse_literal("Regex.compile!", [{:literal, pattern}, {:list, entries}])
       when is_binary(pattern),
       do: compile_regex_options(pattern, entries)

  defp parse_literal("Regex.compile!", [{:literal, pattern} | [{:option, _, _} | _] = entries])
       when is_binary(pattern),
       do: compile_regex_options(pattern, entries)

  defp parse_literal("Regex.compile!", _),
    do: {:error, "expected a static pattern and optional flags or a static options list"}

  defp parse_literal("regex", _), do: {:error, "expected a pattern and optional flags as strings"}
  defp parse_literal(_name, _), do: {:error, "expected one literal value"}

  @decimal_limits %{"max_digits" => :max_digits, "max_exponent" => :max_exponent}

  defp parse_decimal_with_limits(text, []) do
    parse_literal("decimal", [{:literal, text}])
  end

  defp parse_decimal_with_limits(text, limits) do
    options =
      for {:option, name, value} <- limits,
          key = decimal_limit_key(name),
          limit = decimal_limit(value),
          do: {key, limit}

    cond do
      length(options) != length(limits) ->
        {:error, "expected max_digits or max_exponent with a non-negative integer or :infinity"}

      not (Code.ensure_loaded?(Decimal) and function_exported?(Decimal, :parse, 2)) ->
        {:error, "this version of Decimal does not support parse limits"}

      true ->
        case apply(Decimal, :parse, [text, options]) do
          {decimal, ""} -> {:ok, decimal}
          _ -> {:error, "expected a decimal number in a string within the specified limits"}
        end
    end
  end

  defp decimal_limit_key({kind, name}) when kind in [:symbol, :string], do: @decimal_limits[name]
  defp decimal_limit_key(name), do: @decimal_limits[name]

  defp decimal_limit({:literal, value}) when is_integer(value) and value >= 0, do: value
  defp decimal_limit({:symbol, "infinity"}), do: :infinity
  defp decimal_limit(_), do: nil

  defp temporal_values([]), do: {:ok, []}

  defp temporal_values([first | rest]) do
    with {:ok, first} <- temporal_value(first),
         {:ok, rest} <- temporal_values(rest) do
      {:ok, [first | rest]}
    end
  end

  defp temporal_value({:literal, value}), do: {:ok, value}

  defp temporal_value({:symbol, name}) when name in @temporal_units,
    do: {:ok, String.to_atom(name)}

  defp temporal_value({:symbol, "Elixir." <> name}), do: temporal_module(name)

  defp temporal_value({:tuple, values}) do
    with {:ok, values} <- temporal_values(values), do: {:ok, List.to_tuple(values)}
  end

  defp temporal_value({:reference, parts}) do
    parts |> Enum.join(".") |> String.replace_prefix("Elixir.", "") |> temporal_module()
  end

  defp temporal_value({:call, name, arguments})
       when is_map_key(@native_temporal, name) or is_map_key(@formats, name),
       do: parse_literal(name, arguments)

  defp temporal_value(_), do: :error

  defp temporal_module(name) do
    modules = [Calendar.ISO, Calendar.UTCOnlyTimeZoneDatabase, Calendar.get_time_zone_database()]

    case Enum.find(modules, &(inspect(&1) == name)) do
      nil -> :error
      module -> {:ok, module}
    end
  end

  defp ci_string_input({:literal, value})
       when is_binary(value) or is_struct(value, Ash.CiString) or is_nil(value),
       do: {:ok, value}

  defp ci_string_input({:call, name, arguments}) when name in ["Ash.CiString.new", "ci_string"],
    do: parse_literal(name, arguments)

  defp ci_string_input(_),
    do: {:error, "expected a static string, case-insensitive string, or nil"}

  defp ci_string_casing({:literal, nil}), do: {:ok, nil}
  defp ci_string_casing({:symbol, "lower"}), do: {:ok, :lower}
  defp ci_string_casing({:symbol, "upper"}), do: {:ok, :upper}
  defp ci_string_casing(_), do: {:error, "expected :lower, :upper, or nil casing"}

  defp range_bound({:symbol, "start"}, :lower), do: {:ok, :start}
  defp range_bound({:symbol, "end"}, :upper), do: {:ok, :end}

  defp range_bound({:symbol, limit}, bound) when limit in ["start", "end"],
    do: {:error, ":#{limit} cannot be the #{bound} bound"}

  defp range_bound({:literal, value}, _bound) when is_integer(value) or is_nil(value),
    do: {:ok, value}

  defp range_bound({:literal, value}, _bound)
       when is_struct(value, Date) or is_struct(value, NaiveDateTime) or
              is_struct(value, DateTime),
       do: {:ok, value}

  defp range_bound({:call, name, arguments}, bound)
       when is_map_key(@native_temporal, name) or
              name in ["date", "naive_datetime", "utc_datetime"] do
    with {:ok, value} <- parse_literal(name, arguments), do: range_bound({:literal, value}, bound)
  end

  defp range_bound(_, bound),
    do: {:error, "expected an integer, date, datetime, or nil for the #{bound} bound"}

  @range_bounds %{"[)" => :"[)", "[]" => :"[]", "()" => :"()", "(]" => :"(]"}

  defp range_bounds([]), do: {:ok, :"[)"}

  defp range_bounds([{:option, "bounds", {format, bounds}}])
       when format in [:literal, :symbol] and is_map_key(@range_bounds, bounds),
       do: {:ok, Map.fetch!(@range_bounds, bounds)}

  defp range_bounds(_), do: {:error, ~s|invalid bounds, expected "[)", "[]", "()", or "(]"|}

  @duration_units %{
    "year" => :year,
    "month" => :month,
    "week" => :week,
    "day" => :day,
    "hour" => :hour,
    "minute" => :minute,
    "second" => :second
  }

  defp duration_entries([{:list, entries}]), do: entries
  defp duration_entries([entries]) when is_list(entries), do: entries

  defp duration_entries([{:map, entries}]) do
    Enum.map(entries, fn
      {kind, {:symbol, key}, value} when kind in [:entry, :map_entry] ->
        {:option, key, value}

      entry ->
        entry
    end)
  end

  defp duration_entries(entries), do: entries

  defp duration_option({:option, {kind, name}, value}) when kind in [:string, :symbol],
    do: {:option, name, value}

  defp duration_option(entry), do: entry

  defp duration_parts(arguments) do
    result =
      arguments
      |> Enum.map(&duration_option/1)
      |> Enum.reduce_while([], fn
        {:option, name, {:literal, value}}, parts
        when is_map_key(@duration_units, name) and is_integer(value) ->
          {:cont, [{Map.fetch!(@duration_units, name), value} | parts]}

        {:option, "microsecond", {:tuple, [{:literal, value}, {:literal, precision}]}}, parts
        when is_integer(value) and is_integer(precision) ->
          {:cont, [{:microsecond, {value, precision}} | parts]}

        _, _ ->
          {:halt, :error}
      end)

    case result do
      :error -> :error
      parts -> {:ok, Enum.reverse(parts)}
    end
  end

  defp parse_iso(name, value) do
    {module, function} = Map.fetch!(@formats, name)
    apply(module, function, [value])
  end

  defp compile_regex_options(pattern, entries) do
    case regex_options(entries) do
      {:ok, options} -> compile_regex(pattern, options)
      :error -> {:error, "expected a static list of regex options"}
    end
  end

  defp regex_options(entries) do
    result =
      Enum.reduce_while(entries, [], fn entry, options ->
        case regex_option(entry) do
          {:ok, option} -> {:cont, [option | options]}
          :error -> {:halt, :error}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: :error
  end

  defp regex_option({:literal, value}), do: {:ok, value}
  defp regex_option({:symbol, name}), do: {:ok, String.to_atom(name)}
  defp regex_option({:list, entries}), do: regex_options(entries)

  defp regex_option({:tuple, entries}) do
    with {:ok, elements} <- regex_options(entries), do: {:ok, List.to_tuple(elements)}
  end

  defp regex_option({:option, {kind, name}, value}) when kind in [:symbol, :string],
    do: regex_option({:option, name, value})

  defp regex_option({:option, name, value}) do
    with {:ok, value} <- regex_option(value), do: {:ok, {String.to_atom(name), value}}
  end

  defp regex_option(_), do: :error

  defp compile_regex(pattern, options) do
    case Regex.compile(pattern, options) do
      {:ok, _} -> {:runtime_ast, regex_ast(pattern, options)}
      {:error, error} -> {:error, inspect(error)}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp regex_ast(pattern, options), do: {{:., [], [Regex, :compile!]}, [], [pattern, options]}
end
