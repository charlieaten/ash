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
  @portable_literals %{
    "bytes" => {"bytes(integer, …)", "A binary literal from integer bytes between 0 and 255."},
    "ci_string" =>
      {"ci_string(string)\nci_string(string, :lower | :upper)",
       "A case-insensitive string with optional preferred casing."},
    "date" => {"date(iso8601)", "A calendar date written as an ISO 8601 string."},
    "decimal" =>
      {"decimal(string_or_integer)\ndecimal(string, max_digits: integer, max_exponent: integer)",
       "An exact decimal number. Use a string for fractional values. Parse limits are optional."},
    "duration" =>
      {"duration(unit: integer, …)",
       "A duration literal with named units such as day, hour, minute, and second."},
    "naive_datetime" =>
      {"naive_datetime(iso8601)", "An ISO 8601 date and time without a time zone."},
    "range" =>
      {"range(lower, upper, bounds: string)\nrange(:empty)",
       "A range literal with optional bounds. The default is an inclusive lower bound and an exclusive upper bound."},
    "regex" =>
      {"regex(pattern)\nregex(pattern, flags)", "A regular expression with optional flags."},
    "time" => {"time(iso8601)", "A time of day written as an ISO 8601 string."},
    "utc_datetime" => {"utc_datetime(iso8601)", "An ISO 8601 date and time converted to UTC."}
  }

  @legacy_constructors %{
    "Date.new!" => "a date literal such as ~D[2026-12-04]",
    "Date.from_iso8601!" => "date(...)",
    "Time.new!" => "a time literal such as ~T[08:30:00]",
    "Time.from_iso8601!" => "time(...)",
    "NaiveDateTime.new!" => "a naive datetime literal such as ~N[2026-12-04 08:30:00]",
    "NaiveDateTime.from_iso8601!" => "naive_datetime(...)",
    "DateTime.new!" => "utc_datetime(...)",
    "DateTime.from_naive!" => "utc_datetime(...)",
    "DateTime.from_unix!" => "utc_datetime(...)",
    "Duration.new!" => "duration(...)",
    "Decimal.new" => "decimal(...)",
    "Decimal.from_float" => "decimal(...) with a string",
    "Ash.CiString.new" => "ci_string(...)",
    "Ash.Range.empty" => "range(:empty)",
    "Regex.compile!" => "regex(...)",
    ":timer.seconds" => "an integer number of milliseconds",
    ":timer.minutes" => "an integer number of milliseconds",
    ":timer.hours" => "an integer number of milliseconds",
    ":timer.hms" => "an integer number of milliseconds"
  }

  @legacy_constructors Enum.reduce(@legacy_constructors, @legacy_constructors, fn
                         {":" <> _, _}, constructors ->
                           constructors

                         {name, replacement}, constructors ->
                           Map.put(constructors, "Elixir." <> name, replacement)
                       end)

  # Recognize retired spellings so the compiler can point to their replacements.
  @constructors Map.keys(@portable_literals) ++ Map.keys(@legacy_constructors)

  @doc false
  def portable_literals, do: @portable_literals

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

  def quoted_text!(":" <> quoted = token, file, position) do
    location = {token, position}
    name = decode_quoted_text!(quoted, file, location, "quoted symbol")

    if String.valid?(name),
      do: name,
      else: Ash.SparkFile.Parser.error!(file, location, "quoted symbols require valid UTF-8")
  end

  def quoted_text!(token, file, position),
    do: decode_quoted_text!(token, file, {token, position}, "string")

  @string_units ~r/\\u[Dd][89AaBb][0-9A-Fa-f]{2}\\u[Dd][CcDdEeFf][0-9A-Fa-f]{2}|\\(?:[xu]\{[0-9A-Fa-f]+\}|u[0-9A-Fa-f]{4}|x[0-9A-Fa-f]{1,2}|.)|[^\\]/u

  # Map decoded byte boundaries to the columns of the original quoted text.
  def quoted_string_offsets("\"" <> body = token, file, position) do
    if String.ends_with?(body, "\"") and not String.contains?(body, ["\r", "\n"]) do
      decoded = quoted_text!(token, file, position)
      body = binary_part(body, 0, byte_size(body) - 1)

      {parts, offsets, _, _} =
        Enum.reduce(Regex.scan(@string_units, body, capture: :first), {[], %{0 => 1}, 0, 1}, fn
          [unit], {parts, offsets, offset, column} ->
            part =
              if String.starts_with?(unit, "\\"),
                do: quoted_text!("\"" <> unit <> "\"", file, position),
                else: unit

            offset = offset + byte_size(part)
            column = column + Parser.utf16_length(unit)
            {[part | parts], Map.put(offsets, offset, column), offset, column}
        end)

      if IO.iodata_to_binary(Enum.reverse(parts)) == decoded and String.valid?(decoded) do
        {decoded, offsets}
      end
    end
  rescue
    _error in Parser.Error -> nil
  end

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
  def text(value) when is_boolean(value) or is_nil(value) or is_number(value),
    do: inspect(value)

  def text(value) when is_binary(value), do: Jason.encode!(value)

  def text(value) when is_atom(value), do: text({:symbol, Atom.to_string(value)})
  def text({kind, value}) when kind in [:literal, :string], do: text(value)

  def text({:symbol, name}) do
    if name == "*" or Identifier.path?(name),
      do: ":" <> name,
      else: ":" <> Jason.encode!(name)
  end

  def text(_), do: nil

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

  @doc false
  def static_constructor_value(name, arguments)
      when is_constructor(name) and not is_map_key(@legacy_constructors, name) and
             name != "regex" do
    case parse_literal(name, Enum.map(arguments, &argument_value/1)) do
      {:ok, value} -> {:ok, value}
      _ -> :unknown
    end
  end

  def static_constructor_value(_, _), do: :unknown

  def emit!(name, _arguments, node) when is_map_key(@legacy_constructors, name) do
    error!(node, "replace #{name} with #{@legacy_constructors[name]} or a named host value")
  end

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

  defp parse_literal("decimal", [{:literal, value}]) when is_binary(value) do
    case Decimal.parse(value) do
      {decimal, ""} -> {:ok, decimal}
      _ -> {:error, "expected a decimal number in a string"}
    end
  end

  defp parse_literal("decimal", [{:literal, value}]) when is_integer(value),
    do: {:ok, Decimal.new(value)}

  defp parse_literal("decimal", [{:literal, text}, {:list, limits}]) when is_binary(text),
    do: parse_decimal_with_limits(text, limits)

  defp parse_literal("decimal", [{:literal, text} | [{:option, _, _} | _] = limits])
       when is_binary(text),
       do: parse_decimal_with_limits(text, limits)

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

  defp parse_literal("duration", arguments) do
    case arguments |> duration_entries() |> duration_parts() do
      {:ok, parts} ->
        {:ok, Duration.new!(parts)}

      :error ->
        {:error, "expected named integer parts and optional microsecond: (value, precision)"}
    end
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp parse_literal("regex", [{:literal, pattern}]) when is_binary(pattern),
    do: compile_regex(pattern, "")

  defp parse_literal("regex", [{:literal, pattern}, {:literal, flags}])
       when is_binary(pattern) and is_binary(flags),
       do: compile_regex(pattern, flags)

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
       when name in ["date", "naive_datetime", "utc_datetime"] do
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
