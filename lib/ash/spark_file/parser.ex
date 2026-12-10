# SPDX-FileCopyrightText: 2019 ash contributors <https://github.com/ash-project/ash/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule Ash.SparkFile.Parser do
  @moduledoc false

  defmodule Error do
    @moduledoc false
    defexception [:file, :line, :column, :end_column, :description]

    def message(error), do: Exception.message(to_compile_error(error))

    def to_compile_error(error),
      do: %CompileError{file: error.file, line: error.line, description: error.description}
  end

  defmodule Node do
    @moduledoc false
    defstruct [
      :name,
      :arguments,
      :children,
      :file,
      :line,
      :column,
      :end_column,
      :call_opener,
      :block_opener,
      :unseparated_argument,
      :lexical_module,
      inline_call?: false,
      completion_aliases: %{},
      argument_tokens: [],
      interface_argument_tokens: %{},
      default_action_tokens: %{},
      fragment_reference_tokens: %{},
      pipeline_reference_tokens: nil,
      behavior_call_tokens: %{},
      policy_action_type_tokens: %{},
      validation_action_tokens: [],
      concat_argument_tokens: [],
      argument_reference_tokens: [],
      managed_relationship_tokens: %{},
      relationship_read_inputs: %{},
      signal_mapping_tokens: %{},
      publication_tokens: %{},
      expression_call_tokens: [],
      expression_input_tokens: [],
      expression_argument_calls: [],
      sort_input_string_tokens: [],
      expression_reference_tokens: [],
      aggregate_pagination_errors: [],
      reactor_reference_tokens: [],
      schema_types: %{},
      behavior_registry: %{},
      collect_diagnostics?: false,
      option_locations: [],
      pagination_option_ranges: %{},
      constraint_locations: [],
      constraint_value_ranges: %{},
      use_option_locations: %{},
      trailing_keyword_locations: []
    ]
  end

  alias Ash.SparkFile.{
    Aliases,
    Behaviors,
    Constants,
    Declarations,
    Expression,
    Identifier,
    Literal,
    Signals
  }

  require Literal

  @root_declarations ~w(resource domain typed_struct signals reactor enum new_type fragment)
  @initial Identifier.start_pattern()
  @continue Identifier.continue_pattern()
  @word ~r/\A#{@initial}(?:#{@continue}|\.)*[?!]?\z/u
  @digits "[0-9]+(?:_[0-9]+)*"
  @unsigned_number "(?:0x[0-9A-Fa-f]+(?:_[0-9A-Fa-f]+)*|0b[01]+(?:_[01]+)*|0o[0-7]+(?:_[0-7]+)*|#{@digits}(?:\\.#{@digits})?(?:[eE][+-]?#{@digits})?)"
  @number ~r/\A-?#{@unsigned_number}\z/
  @argument ~r/\A(?:#{@initial}(?:#{@continue}|\.)*[?!]?|-?#{@unsigned_number})\z/u
  @continued_path ~r/\A#{@initial}#{@continue}*(?:\.#{@initial}#{@continue}*)*\.\z/u

  # A colon after a name or quoted key starts an option. Elsewhere, a colon
  # immediately followed by a name or string starts a symbol token.
  # Keep malformed digit sequences together for source diagnostics.
  @newline ~r/\r\n|\n|\r/
  # Interpolation can contain maps, comments, and nested string templates.
  @template_patterns ~S'''
  (?(DEFINE)
    (?<heredoc_start> [ \t]* (?:\r\n|\n) )
    (?<triple_quote> """
      (?: (?&heredoc_start)
          (?:(?&interpolation)|\\[\s\S]|\#(?!\{)|(?:(?! (?m: ^[ \t]* """) )[^\\#])++)*+
          (?m: ^[ \t]* """)
        | (?&heredoc_start) [\s\S]*? (?m: ^[ \t]* """)
        | (?! (?&heredoc_start)) [\s\S]*? """ )
    )
    (?<quoted_chars> (?: \\[^\r\n] | [^"\\\r\n] )*+ )
    (?<double_quote> "(?!"")(?: \\[\s\S] | [^"\\] )*+ ")
    (?<single_quote> ' (?! '{2}) (?: \\[\s\S] | [^'\\] )*+ ' )
    (?<charlist>
      '{3} [ \t]* (?:\r\n|\n) [\s\S]*? (?m:^[ \t]*'{3})
      | (?&single_quote)
    )
    (?<static_sigil>
      ~[irRwWsScCDTNU](?: "{3} [ \t]* (?:\r\n|\n) [\s\S]*? (?m:^[ \t]*"{3})
          | '{3} [ \t]* (?:\r\n|\n) [\s\S]*? (?m:^[ \t]*'{3})
          | / (?: \\[\s\S] | [^/\\] )*+ /
          | " (?! "{2}) (?: \\[\s\S] | [^"\\] )*+ "
          | ' (?! '{2}) (?: \\[\s\S] | [^'\\] )*+ '
          | \| (?: \\[\s\S] | [^|\\] )*+ \|
          | \( (?: \\[\s\S] | [^)\\] )*+ \)
          | \[ (?: \\[\s\S] | [^\]\\] )*+ \]
          | \{ (?: \\[\s\S] | [^}\\] )*+ \}
          | < (?: \\[\s\S] | [^>\\] )*+ > )[A-Za-z0-9]*
    )
    (?<character> (?<![\p{L}\p{Nl}\p{M}\p{Nd}\p{Pc}]) \? (?: \\[^\r] | [^\\\r] | \\ (?=\z) ) )
    (?<template> f"(?:\\[^\r\n]|(?&interpolation)|[^"\\#\r\n]|\#(?!\{))*")
    (?<interpolated_quote> "(?!"")(?:\\[\s\S]|(?&interpolation)|[^"\\#]|\#(?!\{))*")
    (?<interpolation> \# (?&braces))
    (?<braces>
      \{ (?: (?&triple_quote) | (?&template) | (?&interpolated_quote) | (?&double_quote) | (?&charlist) | (?&static_sigil)
           | (?&character) | (?&braces)
           | \#[^\r\n]*+ | (?! f") [^{}"#'] )* \}
    )
  )
  '''
  @template_parts Regex.compile!(
                    @template_patterns <>
                      ~S'\G(?:(?<code>(?&interpolation))|(?<text>(?:\\[\s\S]|[^\\#]|\#(?!\{))+))',
                    "ux"
                  )
  @token ~r/
    #{@template_patterns}
    (?<![A-Za-z_0-9?!])(?:(?&template)|f")
    | (?&triple_quote)
    | """[\s\S]*\z
    | (?<!#{@continue}|[?!"']):(?:(?&single_quote)|(?&double_quote)|#{@initial}(?:#{@continue}|\.)*[?!]?|\*)
    | (?&interpolated_quote)
    | (?&double_quote)
    | (?&static_sigil)
    | (?&charlist)
    | '{3} | '
    | ~i" (?&quoted_chars) \\? (?=\r|\n|\z)
    | (?&character)
    | ~[DTNU]\[[^\]\r\n]*
    | ~[irRwWsScCDTNU](?:"{3}|'{3}|[\/"'|(\[{<])
    | \#[^\r\n]*
    | [ \t]+
    | #{@initial}(?:#{@continue}|\.(?!\.))*(?:[?!](?!=))?
    | #{@unsigned_number}(?![A-Za-z_0-9]|\.[0-9])
    | [0-9][A-Za-z_0-9]*(?:\.[0-9][A-Za-z_0-9]*)?
    | =>|->|==|!=|>=|<=|<>|<<|>>|\|\||\|>|&&|\.\.|\/\/
    | \r\n|\n|\r
    | .
  /ux

  def parse!(file, source) do
    parse_with_locations!(file, source)
  rescue
    error in Error -> reraise Error.to_compile_error(error), __STACKTRACE__
  end

  def parse_with_locations!(file, source) do
    {tokens, paths} = lex(source, {1, 0}, %{})
    {nodes, []} = declarations(tokens, file, nil, [])
    nodes |> resolve_declarations(tokens, :strict) |> record_continued_paths(paths)
  end

  def parse_recovering(file, source) do
    {tokens, paths} = lex(source, {1, 0}, %{})
    {nodes, errors} = recover_declarations(tokens, file, [], [])
    {nodes |> resolve_declarations(tokens, :strict) |> record_continued_paths(paths), errors}
  end

  defp recover_declarations([{separator, _} | rest], file, nodes, errors)
       when separator in [:end_line, ";"],
       do: recover_declarations(rest, file, nodes, errors)

  defp recover_declarations([{_, {line, column}} | _] = tokens, file, nodes, errors) do
    case parse_root_declaration(tokens, file) do
      {:ok, node, rest} ->
        recover_declarations(rest, file, [node | nodes], errors)

      {:error, error} ->
        rest = next_root_declaration(tokens, line, column)
        recover_declarations(rest, file, nodes, [error | errors])
    end
  end

  defp recover_declarations([], _file, nodes, errors),
    do: {Enum.reverse(nodes), Enum.reverse(errors)}

  defp parse_root_declaration(tokens, file) do
    case tokens do
      [{closer, _} = token | _] when closer in ["end", "}"] ->
        error!(file, token, "unexpected '#{closer}'")

      _ ->
        {node, rest} = declaration(tokens, file)
        {:ok, node, rest}
    end
  rescue
    error in Error -> {:error, error}
  end

  defp next_root_declaration(
         [
           {:end_line, _}
           | [{kind, {line, column}}, {<<initial, _::binary>>, {line, _}} | rest] = tail
         ],
         previous_line,
         max_indent
       )
       when line > previous_line and column <= max_indent and initial in ?A..?Z do
    if kind == "alias" || (kind in @root_declarations && root_heading?(kind, rest)),
      do: tail,
      else: next_root_declaration(tl(tail), previous_line, max_indent)
  end

  defp next_root_declaration([_ | rest], previous_line, max_indent),
    do: next_root_declaration(rest, previous_line, max_indent)

  defp next_root_declaration([], _previous_line, _max_indent), do: []

  @completion_marker "__ash_spark_completion__"
  @sort_options ~w(sort stable_sort default_sort sort_input distinct_sort)

  def completion_context(prefix, select_behavior) do
    completion_path(prefix <> @completion_marker, :cursor, select_behavior) ||
      completion_path(prefix <> @completion_marker <> ": nil", :options, select_behavior) ||
      (String.ends_with?(prefix, ~s|"|) &&
         completion_path(prefix <> @completion_marker <> ~s|"|, :cursor, select_behavior))
  end

  def quoted_completion_context(prefix, select_behavior),
    do: completion_path(prefix <> @completion_marker <> ~s("), :cursor, select_behavior)

  def whole_typed_context(prefix, suffix) do
    tokens = tokens(prefix <> @completion_marker <> suffix)

    case completion_from(tokens, :cursor) do
      {:ok, {{:schema_behavior, _, _, fallback}, _path}} ->
        typed_context(fallback)

      {:ok, context} ->
        typed_context(context)

      :invalid ->
        {nodes, _errors} = recover_declarations(tokens, "completion.spark", [], [])

        nodes
        |> resolve_declarations(tokens, :editor)
        |> find_completion(:cursor, [])
        |> typed_context()
    end
  end

  def checked_atomic_set_expression?(%Node{
        name: "change",
        arguments: [{:call, name, [_attribute, expression | options]} | _]
      })
      when name in [
             "atomic_set",
             "Ash.Resource.Change.Builtins.atomic_set",
             "Elixir.Ash.Resource.Change.Builtins.atomic_set"
           ] do
    options =
      case options do
        [{:list, values}] -> values
        values -> values
      end

    completion_marker?(expression) and
      not Enum.any?(options, fn
        {:option, key, value} ->
          option_key(key) == "cast_atomic?" and Literal.argument_value(value) == {:literal, false}

        _ ->
          false
      end)
  end

  def checked_atomic_set_expression?(_step), do: false

  def atomic_insert_path(path, document) when is_binary(document) do
    with true <- checked_atomic_set_expression?(List.last(path)),
         %Node{
           arguments: [{:call, name, [field, expression | _]} | _]
         } = partial <- List.last(path),
         %Node{arguments: [{:call, ^name, [_, _ | options]} | rest]} = change <-
           declaration_at(project_declarations([document]), partial) do
      # Preserve the cursor expression while loading the rest of the change.
      arguments = [{:call, name, [field, expression | options]} | rest]
      List.replace_at(path, -1, %{change | arguments: arguments})
    else
      _ -> path
    end
  end

  def atomic_insert_path(path, _document), do: path

  @doc false
  def constant_typed_contexts(prefix, suffix) do
    tokens = tokens(prefix <> @completion_marker <> suffix)
    {nodes, _errors} = recover_declarations(tokens, "completion.spark", [], [])

    if constant_scope_at_cursor(nodes) do
      nodes = Aliases.resolve(nodes, :editor)
      scope = constant_scope_at_cursor(nodes)

      contexts =
        nodes
        |> resolve_local_modules()
        |> Constants.resolve(:editor)
        |> collect_typed_contexts([])

      {scope, contexts}
    else
      {nil, []}
    end
  end

  defp constant_scope_at_cursor(nodes) do
    Enum.find_value(nodes, fn root ->
      Enum.find_value(List.wrap(root.children), fn
        %Node{name: "@", arguments: [_, value]} = definition ->
          if completion_marker?(value), do: {:constant_definition, [root, definition]}

        _ ->
          nil
      end)
    end)
  end

  @doc false
  def where_cursor_index({:list, conditions}), do: where_cursor_index(conditions)

  def where_cursor_index(conditions) when is_list(conditions),
    do: Enum.find_index(conditions, &completion_marker?/1)

  def where_cursor_index(condition) do
    if completion_marker?(condition), do: 0
  end

  defp completion_marker?(@completion_marker), do: true

  defp completion_marker?(values) when is_list(values),
    do: Enum.any?(values, &completion_marker?/1)

  defp completion_marker?(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> completion_marker?()

  defp completion_marker?(_value), do: false

  defp collect_typed_contexts(nodes, parents) do
    Enum.flat_map(nodes, fn node ->
      path = Enum.reverse([node | parents])

      contexts =
        for {:option, key, value} <- Enum.flat_map(node.arguments, &List.wrap/1),
            option_key(key) == "constraints",
            context <- constraint_entry_contexts(value, []),
            do: {{:type_constraints, context}, path}

      contexts =
        if node.name == "constraints" do
          value =
            case node.arguments do
              [value] when is_list(value) -> value
              values -> values
            end

          Enum.map(constraint_entry_contexts(value, []), &{{:type_constraints, &1}, path})
        else
          contexts
        end

      defaults =
        for {:option, key, value} <- Enum.flat_map(node.arguments, &List.wrap/1),
            key = option_key(key),
            key in ["default", "update_default"],
            cursor = default_value_cursor(value, 0),
            do: {{:typed_default, key, cursor, :inline}, path}

      defaults =
        case node do
          %Node{name: name, arguments: [value]} when name in ["default", "update_default"] ->
            if cursor = default_value_cursor(value, 0),
              do: [{{:typed_default, name, cursor, :block}, path}],
              else: defaults

          _ ->
            defaults
        end

      interface_defaults = constant_interface_defaults(node, path)

      contexts ++
        defaults ++
        interface_defaults ++ collect_typed_contexts(List.wrap(node.children), [node | parents])
    end)
  end

  defp constant_interface_defaults(%Node{name: "default_options", arguments: arguments}, path) do
    value =
      case arguments do
        [value] -> value
        values -> values
      end

    List.wrap(interface_completion(value, {:argument, 0}, path))
  end

  defp constant_interface_defaults(%Node{name: "define", arguments: arguments}, path) do
    for {:option, key, value} <- Enum.flat_map(arguments, &List.wrap/1),
        option_key(key) == "default_options",
        context = interface_completion(value, {:option, "default_options"}, path),
        do: context
  end

  defp constant_interface_defaults(_node, _path), do: []

  defp typed_context({{:type_constraints, _}, _} = context), do: context
  defp typed_context({{:typed_default, _, _, _}, _} = context), do: context
  defp typed_context(_context), do: nil

  defp completion_path(source, mode, select_behavior) do
    tokens = tokens(source)

    context =
      case completion_from(tokens, mode) do
        {:ok, {_, [root | path]} = context} ->
          if buried_root?(path, root, root.column),
            do: recover_completion(tokens, mode) || context,
            else: context

        {:ok, context} ->
          context

        :invalid ->
          recover_completion(tokens, mode)
      end

    case context do
      {{:schema_behavior, position, value, fallback}, path} ->
        select_behavior.(path, position, value, fallback) || fallback

      context ->
        context
    end
  end

  defp completion_from(tokens, mode) do
    with {:ok, closers} <- completion_closers(tokens, []) do
      position = {1, 0}
      suffix = [{:end_line, position} | Enum.map(closers, &{&1, position})]
      {nodes, []} = declarations(tokens ++ suffix, "completion.spark", nil, [])
      nodes = resolve_declarations(nodes, tokens, :editor)

      case Constants.cursor(nodes) do
        {:constant, _} = context -> {:ok, {context, []}}
        nil -> {:ok, completion_candidates(nodes, mode)}
      end
    end
  rescue
    Error -> :invalid
  end

  defp completion_candidates(nodes, mode) do
    fallback = find_completion(nodes, mode, [])

    case find_completion(nodes, :behavior, []) do
      {{position, value}, path} -> {{:schema_behavior, position, value, fallback}, path}
      nil -> fallback
    end
  end

  # Synthetic closers can also make a later file-level declaration look nested
  # when a block above it is missing its end.
  defp buried_root?(
         [
           %Node{
             name: kind,
             arguments: [<<initial, _::binary>> | _],
             column: column,
             children: children
           } = node
           | rest
         ],
         parent,
         root_column
       )
       when kind in @root_declarations and initial in ?A..?Z and column <= root_column and
              (is_list(children) or kind in ["new_type", "enum"]) do
    (kind != "resource" or parent.name != "resources") || buried_root?(rest, node, root_column)
  end

  defp buried_root?([node | rest], _parent, root_column),
    do: buried_root?(rest, node, root_column)

  defp buried_root?([], _parent, _root_column), do: false

  defp recover_completion(tokens, mode) do
    # The shallowest declaration indentation identifies likely file-level headings
    # without treating an indented registration or text inside a string as a restart.
    with [tail | _] <- root_starts(tokens),
         {:ok, context} <- completion_from(tail, mode) do
      context
    else
      _ -> nil
    end
  end

  defp root_starts(tokens), do: root_starts([{:end_line, {0, 0}} | tokens], nil, [])

  defp root_starts(
         [
           {:end_line, _}
           | [{kind, {line, indent}}, {<<initial, _::binary>>, {line, _}} | rest] = tail
         ],
         shallowest,
         starts
       )
       when kind in @root_declarations and initial in ?A..?Z do
    cond do
      not root_heading?(kind, rest) ->
        root_starts(rest, shallowest, starts)

      is_nil(shallowest) or indent < shallowest ->
        root_starts(rest, indent, [tail])

      indent == shallowest ->
        root_starts(rest, indent, [tail | starts])

      true ->
        root_starts(rest, shallowest, starts)
    end
  end

  defp root_starts([_ | rest], shallowest, starts), do: root_starts(rest, shallowest, starts)
  defp root_starts([], _shallowest, starts), do: starts

  defp root_heading?(kind, _tokens) when kind in ["new_type", "enum"], do: true
  defp root_heading?("fragment", [{"for", _}, {_scope, _} | rest]), do: block_header?(rest)
  defp root_heading?(_kind, tokens), do: block_header?(tokens)

  defp block_header?(tokens),
    do: match?([{word, _} | _] when word in ["do", "{"], skip_lines(tokens))

  defp find_completion(nodes, mode, parents) do
    Enum.find_value(nodes, fn node ->
      completion_at(node, mode, parents) ||
        (is_list(node.children) && find_completion(node.children, mode, [node | parents]))
    end)
  end

  defp completion_at(node, :behavior, parents) do
    node.arguments
    |> Enum.with_index()
    |> Enum.find_value(fn
      {{:option, key, value}, _index} ->
        schema_behavior_at(value, {:option, option_key(key)}, node, parents)

      {value, index} ->
        schema_behavior_at(value, {:argument, index}, node, parents)
    end)
  end

  defp completion_at(%Node{name: @completion_marker}, :cursor, parents),
    do: {:body, Enum.reverse(parents)}

  defp completion_at(
         %Node{name: name, arguments: [@completion_marker]} = node,
         :cursor,
         [_ | _] = parents
       )
       when name in ["filter", "base_filter"],
       do: {{:filter_keys, []}, Enum.reverse([node | parents])}

  defp completion_at(
         %Node{name: name, arguments: [@completion_marker]} = node,
         :cursor,
         [_ | _] = parents
       )
       when name in @sort_options,
       do: {{:expression, [{:sort_fields, []}]}, Enum.reverse([node | parents])}

  defp completion_at(%Node{name: name, arguments: [value]} = node, :cursor, [_ | _] = parents)
       when name in ["default", "update_default"] do
    if cursor = default_value_cursor(value, 0) do
      {{:typed_default, name, cursor, :block}, Enum.reverse([node | parents])}
    else
      find_value_completion(node, parents)
    end
  end

  defp completion_at(
         %Node{name: "constraints", arguments: [first | _] = arguments} = node,
         :cursor,
         parents
       )
       when first == @completion_marker or
              (is_tuple(first) and elem(first, 0) == :option) do
    if cursor = constraint_entries(arguments, []) do
      {{:type_constraints, cursor}, Enum.reverse([node | parents])}
    else
      find_value_completion(node, parents)
    end
  end

  defp completion_at(
         %Node{name: "reference", arguments: [value]} = node,
         :cursor,
         [%Node{name: "references"} | _] = parents
       )
       when value in [@completion_marker, {:symbol, @completion_marker}],
       do: {:relationship_reference, Enum.reverse([node | parents])}

  defp completion_at(%Node{arguments: [@completion_marker]} = node, :cursor, [_ | _] = parents) do
    path = Enum.reverse([node | parents])

    use_extension_completion(@completion_marker, {:argument, 0}, path) ||
      signal_completion(@completion_marker, {:argument, 0}, path) ||
      signal_payload_completion(@completion_marker, {:argument, 0}, path) ||
      reactor_reference_completion(@completion_marker, {:argument, 0}, path) ||
      reactor_input_completion(@completion_marker, {:argument, 0}, path) ||
      pipeline_completion(@completion_marker, {:argument, 0}, path) ||
      identity_completion(@completion_marker, {:argument, 0}, path) ||
      interface_completion(@completion_marker, {:argument, 0}, path) ||
      publication_completion(@completion_marker, {:argument, 0}, path) ||
      field_policy_completion(@completion_marker, {:argument, 0}, path) ||
      declaration_load_completion(@completion_marker, {:argument, 0}, path) ||
      multitenancy_attribute_completion(@completion_marker, {:argument, 0}, path) ||
      relationship_attribute_completion(@completion_marker, {:argument, 0}, path) ||
      declared_aggregate_completion(@completion_marker, {:argument, 0}, path) ||
      action_field_completion(@completion_marker, {:argument, 0}, path) ||
      {{:block_value, node.name}, Enum.reverse([%{node | arguments: []} | parents])}
  end

  defp completion_at(
         %Node{name: "calculate", arguments: [name, type, @completion_marker]} = node,
         :cursor,
         parents
       ) do
    path = Enum.reverse([%{node | arguments: [name, type]} | parents])
    {:options, path}
  end

  defp completion_at(
         %Node{arguments: [{:symbol, @completion_marker}]} = node,
         :cursor,
         [_ | _] = parents
       ) do
    find_value_completion(node, parents) ||
      {{:block_value, node.name}, Enum.reverse([%{node | arguments: []} | parents])}
  end

  defp completion_at(node, :cursor, parents), do: find_value_completion(node, parents)

  defp completion_at(node, :options, parents) do
    if Enum.any?(node.option_locations, &match?({@completion_marker, _, _, _}, &1)) do
      {:options, Enum.reverse([node | parents])}
    else
      # Expression maps need a key/value pair even while the user is typing a key.
      case completion_at(node, :cursor, parents) do
        {{:expression, segments}, _path} = completion ->
          case List.last(segments) do
            {kind, _} when kind in [:filter_keys, :filter_input_keys] -> completion
            {:query_load_entry, _, _, _} -> completion
            {:sort_calculation_inputs, _, _, _} -> completion
            _ -> nil
          end

        _ ->
          nil
      end
    end
  end

  defp schema_behavior_at(value, position, node, parents) do
    if behavior_candidate?(value) || structured_behavior_cursor(value) do
      {{position, value}, Enum.reverse([node | parents])}
    end
  end

  defp behavior_candidate?(value) do
    behavior_cursor(value, nil) || behavior_cursor(value, :validation) ||
      behavior_cursor(value, :change) || behavior_cursor(value, :policy_check) ||
      behavior_cursor(value, :preparation) ||
      binding_completion(value)
  end

  def structured_behavior_cursor(value) do
    case structured_behavior_cursor(value, []) do
      {value, path} ->
        if Enum.any?(path, &(&1 != :list)), do: {value, Enum.reverse(path)}

      nil ->
        nil
    end
  end

  defp structured_behavior_cursor({:tuple, values}, path) do
    values
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} ->
      structured_behavior_cursor(value, [structured_tuple_role(values, index) | path])
    end)
  end

  defp structured_behavior_cursor({:map, entries}, path) do
    Enum.find_value(entries, fn
      {:option, key, value} ->
        structured_behavior_cursor(value, [{:map_value, option_key(key)} | path])

      {kind, key, value} when kind in [:entry, :map_entry] ->
        structured_behavior_cursor(key, [:map_key | path]) ||
          structured_behavior_cursor(value, [{:map_value, structured_map_key(key)} | path])

      _ ->
        nil
    end)
  end

  defp structured_behavior_cursor({:list, items}, path),
    do: structured_behavior_cursor(items, path)

  defp structured_behavior_cursor(items, path) when is_list(items) do
    Enum.find_value(items, fn
      {:option, key, value} ->
        structured_behavior_cursor(value, [{:keyword_value, option_key(key)} | path])

      value ->
        structured_behavior_cursor(value, [:list | path])
    end)
  end

  defp structured_behavior_cursor(value, [_ | _] = path) do
    if behavior_candidate?(value), do: {value, path}
  end

  defp structured_behavior_cursor(_value, []), do: nil

  @doc false
  def structured_tuple_role([{:symbol, tag}, _payload], 1), do: {:tagged_tuple_payload, tag}

  def structured_tuple_role([{:literal, tag}, _payload], 1) when is_atom(tag),
    do: {:tagged_tuple_payload, Atom.to_string(tag)}

  def structured_tuple_role(_values, index), do: {:tuple, index}

  @doc false
  def structured_map_key({:symbol, key}), do: key
  def structured_map_key(_key), do: nil

  defp find_value_completion(node, parents) do
    path = Enum.reverse([node | parents])
    last_index = length(node.arguments) - 1

    node.arguments
    |> Enum.with_index()
    |> Enum.find_value(fn
      {{:option, key, value}, _} ->
        option_completion(key, value, path)

      {value, index}
      when is_list(value) and index == last_index and
             node.name not in ["use_options", "new_type", "enum"] ->
        fallback = argument_completion(value, {:argument, index}, path)
        keyword_argument_completion(value, index + 1, path, fallback)

      {value, index} ->
        argument_completion(value, {:argument, index}, path)
    end)
  end

  defp keyword_argument_completion(entries, count, path, fallback) do
    if Enum.all?(entries, &(&1 == @completion_marker or match?({:option, _, _}, &1))) do
      options = for {:option, key, value} <- entries, do: {key, value}

      context =
        if @completion_marker in entries do
          used =
            Enum.map(options, fn
              {{kind, key}, _} when kind in [:symbol, :string] -> key
              {key, _} -> key
            end)

          {{:keyword_option_keys, count, used}, path}
        else
          Enum.find_value(options, fn {key, value} -> option_completion(key, value, path) end)
        end

      if context, do: {{:keyword_argument, count, context, fallback}, path}, else: fallback
    else
      fallback
    end
  end

  defp option_completion(key, value, path)
       when key in ["default", "update_default"] do
    if cursor = default_value_cursor(value, 0),
      do: {{:typed_default, key, cursor, :inline}, path},
      else: argument_completion(value, {:option, key}, path)
  end

  defp option_completion({kind, key}, value, path)
       when kind in [:symbol, :string] and key in ["default", "update_default"],
       do: option_completion(key, value, path)

  defp option_completion(key, @completion_marker, path) when key in @sort_options,
    do: {{:expression, [{:sort_fields, []}]}, path}

  defp option_completion(key, @completion_marker, path) do
    if filter = structured_filter_cursor(@completion_marker, {:option, key}, path) do
      {{:expression, [filter]}, path}
    else
      declaration_option_completion(key, path)
    end
  end

  defp option_completion("upsert_condition", value, path) do
    case expression_or_binding(value, path) do
      {{:expression, segments}, path} -> {{:expression, [:upsert_condition | segments]}, path}
      other -> other
    end
  end

  defp option_completion(key, {:symbol, @completion_marker} = value, path) do
    argument_completion(value, {:option, key}, path) ||
      option_completion(key, @completion_marker, path)
  end

  defp option_completion(key, value, path), do: argument_completion(value, {:option, key}, path)

  defp default_value_cursor(@completion_marker, depth), do: {:bare, depth}
  defp default_value_cursor({:symbol, @completion_marker}, depth), do: {:symbol, depth}
  defp default_value_cursor({:list, entries}, depth), do: default_value_cursor(entries, depth)

  defp default_value_cursor(entries, depth) when is_list(entries),
    do: Enum.find_value(entries, &default_value_cursor(&1, depth + 1))

  defp default_value_cursor(_value, _depth), do: nil

  defp declaration_option_completion(key, path),
    do:
      use_extension_completion(@completion_marker, {:option, key}, path) ||
        reactor_reference_completion(@completion_marker, {:option, key}, path) ||
        signal_payload_completion(@completion_marker, {:option, key}, path) ||
        identity_completion(@completion_marker, {:option, key}, path) ||
        interface_completion(@completion_marker, {:option, key}, path) ||
        publication_completion(@completion_marker, {:option, key}, path) ||
        declaration_load_completion(@completion_marker, {:option, key}, path) ||
        multitenancy_attribute_completion(@completion_marker, {:option, key}, path) ||
        relationship_attribute_completion(@completion_marker, {:option, key}, path) ||
        declared_aggregate_completion(@completion_marker, {:option, key}, path) ||
        action_field_completion(@completion_marker, {:option, key}, path) ||
        {{:value, key}, path}

  defp argument_completion(value, position, path) do
    cond do
      schema_binding = schema_binding_completion(value, position, path) ->
        schema_binding

      signal = signal_completion(value, position, path) ->
        signal

      payload = signal_payload_completion(value, position, path) ->
        payload

      fragments = fragment_completion(value, position, path) ->
        fragments

      extension = use_extension_completion(value, position, path) ->
        extension

      pipelines = pipeline_completion(value, position, path) ->
        pipelines

      reactor = reactor_reference_completion(value, position, path) ->
        reactor

      inputs = reactor_input_completion(value, position, path) ->
        inputs

      identity = identity_completion(value, position, path) ->
        identity

      fields = multitenancy_attribute_completion(value, position, path) ->
        fields

      fields = action_field_completion(value, position, path) ->
        fields

      interface = interface_completion(value, position, path) ->
        interface

      publication = publication_completion(value, position, path) ->
        publication

      fields = field_policy_completion(value, position, path) ->
        fields

      load = declaration_load_completion(value, position, path) ->
        load

      relationship = relationship_attribute_completion(value, position, path) ->
        relationship

      aggregate = declared_aggregate_completion(value, position, path) ->
        aggregate

      sort = structured_sort_cursor(value, position, List.last(path)) ->
        {{:expression, [sort]}, path}

      filter = structured_filter_cursor(value, position, path) ->
        {{:expression, [filter]}, path}

      cursor = constraint_cursor(value, position, path) ->
        {{:type_constraints, cursor}, path}

      list = literal_list_cursor(value) ->
        if List.last(path).name not in ["use_options", "new_type", "enum"],
          do: {{:schema_list_element, position, list}, path}

      spelling = array_element_cursor(value) ->
        case position do
          {:option, key} -> {{:array_option, key, spelling}, path}
          {:argument, index} -> {{:array_argument, index, spelling}, path}
        end

      true ->
        expression_or_binding(value, path)
    end
  end

  defp declaration_load_completion(value, position, path) do
    declarations = Enum.reject(path, &(&1.name == "dsl"))

    case {position, declarations} do
      {{:option, "load"}, [_root, %Node{name: "calculations"}, %Node{name: "calculate"}]} ->
        if segments = query_load_cursor(value, :load), do: {{:expression, segments}, path}

      {{:argument, 0},
       [_root, %Node{name: "calculations"}, %Node{name: "calculate"}, %Node{name: "load"}]} ->
        if segments = query_load_cursor(value, :load), do: {{:expression, segments}, path}

      _ ->
        nil
    end
  end

  defp publication_completion(value, position, path) do
    case Enum.reject(path, &(&1.name == "dsl")) do
      [_root, %Node{name: "pub_sub"}, %Node{name: name} = publication | rest]
      when name in ["publish", "publish_all"] ->
        publication
        |> publication_slot(position, value, rest)
        |> publication_value(value, publication, path)

      _ ->
        nil
    end
  end

  defp publication_slot(_publication, {:argument, 0}, _value, [%Node{name: key}]), do: key
  defp publication_slot(_publication, {:option, key}, _value, []), do: option_key(key)

  defp publication_slot(%Node{arguments: arguments, name: name}, {:argument, index}, value, []) do
    positional = Enum.reject(arguments, &match?({:option, _, _}, &1))
    subject = if name == "publish", do: "action", else: "type"

    subject_index =
      case positional do
        [_, _, _] -> 1
        [event, second] when is_binary(event) and not is_list(second) -> 1
        [_, _] when index == 1 and value == {:symbol, @completion_marker} -> 1
        _ -> 0
      end

    cond do
      index == subject_index -> subject
      index == subject_index + 1 -> "topic"
      true -> nil
    end
  end

  defp publication_slot(_publication, _position, _value, _rest), do: nil

  defp publication_value("action", value, _publication, path) do
    if cursor_placeholder?(value), do: {{:publication_actions, nil, []}, path}
  end

  defp publication_value("type", value, _publication, path) do
    if cursor_placeholder?(value),
      do: {{:expression, [{:aggregate_values, ~w(:create :update :destroy)}]}, path}
  end

  defp publication_value("except", values, %Node{name: "publish_all"} = publication, path)
       when is_list(values) do
    {cursors, selected} = Enum.split_with(values, &cursor_placeholder?/1)
    positional = Enum.reject(publication.arguments, &match?({:option, _, _}, &1))

    type =
      case positional do
        [_, type, _] -> type
        [type | _] -> type
        _ -> nil
      end

    type = option_key(type)

    if cursors != [] && type in ["create", "update", "destroy"],
      do: {{:publication_actions, type, Enum.map(selected, &option_key/1)}, path}
  end

  defp publication_value("transform", value, _publication, path) do
    if cursor_placeholder?(value), do: {{:expression, [:query_calculations]}, path}
  end

  defp publication_value("topic", value, _publication, path) when is_list(value) do
    case publication_topic_cursor(value, false) do
      nil -> nil
      nested? -> {{:expression, [{:publication_topic, nested?}]}, path}
    end
  end

  defp publication_value("load", value, _publication, path) do
    if segments = query_load_cursor(value, :load), do: {{:expression, segments}, path}
  end

  defp publication_value(_key, _value, _publication, _path), do: nil

  defp field_policy_completion(value, {:argument, 0}, path) do
    case Enum.reverse(path) do
      [%Node{name: name}, %Node{name: "field_policies"} | _]
      when name in ["field_policy", "field_policy_bypass"] ->
        case literal_list_cursor(value) do
          {_spelling, selected} -> {{:field_policy_fields, selected}, path}
          nil -> if cursor_placeholder?(value), do: {{:field_policy_fields, []}, path}
        end

      _ ->
        nil
    end
  end

  defp field_policy_completion(_value, _position, _path), do: nil

  defp publication_topic_cursor(values, nested?) do
    Enum.reduce_while(values, nil, fn value, _ ->
      result =
        cond do
          cursor_placeholder?(value) -> nested?
          is_list(value) -> publication_topic_cursor(value, true)
          true -> nil
        end

      if is_nil(result), do: {:cont, nil}, else: {:halt, result}
    end)
  end

  defp interface_completion(value, position, [root | path] = cursor) do
    path = path |> Enum.reject(&(&1.name == "dsl")) |> Enum.reverse()

    with {key, [%Node{name: name} = definition | parents]} <- interface_option(position, path),
         {kind, reference} <- interface_kind(name),
         target when not is_nil(target) <- interface_resource(root, parents) do
      case key do
        ^reference ->
          if cursor_placeholder?(value), do: {{:interface_targets, kind, target}, cursor}

        "get_by" when kind == :actions ->
          {cursors, selected} = Enum.split_with(List.wrap(value), &cursor_placeholder?/1)

          if cursors != [], do: {{:interface_lookup, target, definition, selected}, cursor}

        "get_by_identity" when kind == :actions ->
          if cursor_placeholder?(value), do: {{:interface_targets, :identities, target}, cursor}

        "exclude_inputs" ->
          {cursors, selected} = Enum.split_with(List.wrap(value), &cursor_placeholder?/1)

          if cursors != [],
            do: {{:interface_args, kind, target, definition, :excluded_input, selected}, cursor}

        {:transform_target, _input} = role ->
          if cursor_placeholder?(value),
            do: {{:interface_args, kind, target, definition, role, []}, cursor}

        "default_options" when kind == :actions ->
          case interface_default_query_cursor(value, []) ||
                 constraint_entries(value, []) do
            nil -> nil
            context -> {{:interface_defaults, target, definition, context}, cursor}
          end

        "args" ->
          case interface_args_cursor(value) do
            {role, selected} ->
              {{:interface_args, kind, target, definition, role, selected}, cursor}

            nil ->
              nil
          end

        _ ->
          nil
      end
    else
      _ -> nil
    end
  end

  defp interface_default_query_cursor({:list, options}, path),
    do: interface_default_query_cursor(options, path)

  defp interface_default_query_cursor(options, path) when is_list(options) do
    Enum.find_value(options, fn
      {:option, key, value} ->
        path = path ++ [{option_key(key), nil}]

        case option_key(key) do
          "query" ->
            arguments = List.wrap(value)

            case query_build_behavior_cursor(arguments) do
              {:behavior_scope, segments} ->
                {:resource_options, path, segments}

              nil ->
                if segments = query_build_cursor(arguments),
                  do: {:resource_options, path, segments}

              context ->
                {:resource_behavior, path, context}
            end

          "private_arguments" ->
            with {:map, entries} <- value,
                 selection when not is_nil(selection) <- argument_map_cursor(entries) do
              {:private_arguments, path, selection}
            else
              _ -> nil
            end

          "load" ->
            if segments = query_load_cursor(value, :load),
              do: {:resource_options, path, segments}

          key when key in ["bulk_options", "stream_options", "page"] ->
            interface_default_query_cursor(value, path)

          "filter" ->
            if segments = aggregate_option_cursor({:option, "filter", value}),
              do: {:resource_options, path, segments}

          _ ->
            nil
        end

      _ ->
        nil
    end)
  end

  defp interface_default_query_cursor(_value, _path), do: nil

  defp interface_option({:option, "to"}, [
         %Node{name: "transform"},
         %Node{name: "custom_input", arguments: [input | _]} | path
       ]),
       do: {{:transform_target, input}, path}

  defp interface_option({:argument, 0}, [
         %Node{name: "to"},
         %Node{name: "transform"},
         %Node{name: "custom_input", arguments: [input | _]} | path
       ]),
       do: {{:transform_target, input}, path}

  defp interface_option({:option, key}, path), do: {key, path}
  defp interface_option({:argument, 0}, [%Node{name: key} | path]), do: {key, path}
  defp interface_option(_, _), do: nil

  defp interface_kind("define"), do: {:actions, "action"}
  defp interface_kind("define_calculation"), do: {:calculations, "calculation"}
  defp interface_kind(_), do: nil

  defp interface_resource(root, [%Node{name: "code_interface"}]), do: root

  defp interface_resource(_, [
         %Node{name: "resource", arguments: [target]},
         %Node{name: "resources"}
       ]) do
    case expression_target(target) do
      {:module, name} when is_binary(name) -> name
      _ -> nil
    end
  end

  defp interface_resource(_, _), do: nil

  defp interface_args_cursor({:list, args}), do: interface_args_cursor(args)

  defp interface_args_cursor(args) when is_list(args) do
    args
    |> Enum.with_index()
    |> Enum.find_value(fn {arg, index} ->
      if role = interface_arg_cursor(arg), do: {role, List.delete_at(args, index)}
    end)
  end

  defp interface_args_cursor(_), do: nil

  defp interface_arg_cursor({:tuple, [tag, arg | _]}) do
    case option_key(tag) do
      "optional" -> interface_arg_cursor(arg)
      "arg" -> if cursor_placeholder?(arg), do: :arg
      "ref" -> if cursor_placeholder?(arg), do: :ref
      _ -> nil
    end
  end

  defp interface_arg_cursor(value) do
    if cursor_placeholder?(value), do: :plain
  end

  def behavior_cursor({:list, list}, kind), do: behavior_cursor(list, kind)

  def behavior_cursor(list, kind) when is_list(list),
    do: Enum.find_value(list, &behavior_cursor(&1, kind))

  def behavior_cursor({:call, "implementation", _arguments}, _kind), do: nil

  def behavior_cursor({:call, name, arguments}, kind) do
    cond do
      Behaviors.validation_combiner?(kind, name) ->
        behavior_cursor(arguments, kind)

      kind &&
          (Behaviors.builtin?(kind, name) || Behaviors.qualified_builtin_namespace?(kind, name)) ->
        builtin_callback_binding(name, arguments, kind) ||
          builtin_schema_binding(name, arguments, kind) ||
          builtin_policy_cursor(name, arguments, kind) ||
          validation_action_cursor(name, arguments, kind) ||
          managed_relationship_cursor(name, arguments, kind) ||
          cascade_action_cursor(name, arguments, kind) ||
          reactor_module_cursor(name, arguments, kind) ||
          builtin_argument_cursor(name, arguments, kind)

      true ->
        arguments
        |> Enum.with_index()
        |> Enum.find_value(fn
          {{:option, key, value}, _index} ->
            behavior_argument_cursor(value, kind, name, {:option, option_key(key)})

          {value, index} ->
            if cursor_placeholder?(value) do
              supplied = Enum.take(arguments, index)
              named = for {:option, key, _value} <- supplied, do: option_key(key)
              {:behavior_argument, kind, name, {:remaining, index - length(named), named}}
            else
              behavior_argument_cursor(value, kind, name, {:argument, index})
            end
        end)
    end
  end

  def behavior_cursor(value, kind) do
    if cursor_placeholder?(value), do: {:behavior_names, kind}
  end

  defp behavior_argument_cursor(value, kind, name, position) do
    case behavior_binding_cursor(value, []) do
      {spelling, path} ->
        {:behavior_binding, kind, name, position, spelling, path}

      _ ->
        cond do
          cursor_placeholder?(value) ->
            {:behavior_argument, kind, name, position}

          list = literal_list_cursor(value) ->
            {:behavior_list_argument, kind, name, position, list}

          match?({:call, _, _}, value) && behavior_cursor(value, nil) ->
            {:nested_behavior, kind, name, position, value, []}

          true ->
            case structured_behavior_cursor(value, []) do
              {child, path} ->
                {:nested_behavior, kind, name, position, child, Enum.reverse(path)}

              nil ->
                nil
            end
        end
    end
  end

  defp behavior_binding_cursor({:call, "implementation", _} = value, path) do
    case binding_completion(value) do
      {:binding, spelling} -> {spelling, Enum.reverse(path)}
      _ -> nil
    end
  end

  defp behavior_binding_cursor({:list, values}, path), do: behavior_binding_cursor(values, path)

  defp behavior_binding_cursor(values, path) when is_list(values) do
    Enum.find_value(values, fn
      {:option, key, value} ->
        behavior_binding_cursor(value, [{:keyword_value, option_key(key)} | path])

      value ->
        behavior_binding_cursor(value, [:list | path])
    end)
  end

  defp behavior_binding_cursor({:tuple, values}, path) do
    values
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} ->
      behavior_binding_cursor(value, [structured_tuple_role(values, index) | path])
    end)
  end

  defp behavior_binding_cursor({:map, entries}, path) do
    Enum.find_value(entries, fn
      {:option, key, value} ->
        behavior_binding_cursor(value, [{:map_value, option_key(key)} | path])

      {kind, key, value} when kind in [:entry, :map_entry] ->
        behavior_binding_cursor(key, [:map_key | path]) ||
          behavior_binding_cursor(value, [{:map_value, structured_map_key(key)} | path])

      _ ->
        nil
    end)
  end

  defp behavior_binding_cursor(_, _), do: nil

  defp schema_binding_completion(value, position, path) do
    with {binding, form} <- binding_slot(value),
         {:binding, spelling} <- binding_completion(binding),
         {option, owner_path} <- binding_schema_option(position, path) do
      {{:schema_binding, option, spelling, form}, owner_path}
    else
      _ -> nil
    end
  end

  def schema_binding_cursor(value) do
    with {binding, form} <- binding_slot(value),
         {:binding, spelling} <- binding_completion(binding) do
      {spelling, form, 0}
    else
      _ -> nested_schema_binding_cursor(value)
    end
  end

  defp nested_schema_binding_cursor({:list, items}), do: nested_schema_binding_cursor(items)

  defp nested_schema_binding_cursor(items) when is_list(items) do
    Enum.find_value(items, fn item ->
      case schema_binding_cursor(item) do
        {spelling, form, depth} -> {spelling, form, depth + 1}
        nil -> nil
      end
    end)
  end

  defp nested_schema_binding_cursor(_value), do: nil

  defp binding_slot({:call, "implementation", _} = binding), do: {binding, :value}

  defp binding_slot({:tuple, [{:call, "implementation", _} = binding | _]}),
    do: {binding, :module_with_options}

  defp binding_slot(_), do: nil

  defp binding_schema_option({:argument, 0}, [_, _ | _] = path),
    do: {List.last(path).name, Enum.drop(path, -1)}

  defp binding_schema_option({:option, option}, path), do: {option_key(option), path}

  defp binding_schema_option(_position, _path), do: nil

  defp signal_completion(value, position, path) do
    if cursor_placeholder?(value) do
      case {position, Enum.reverse(path)} do
        {{:argument, 0}, [%Node{name: "from"}, %Node{name: "signals_in"} | _]} ->
          {:signal_modules, path}

        {{:argument, 0}, [%Node{name: "emit"}, %Node{name: action}, %Node{name: "actions"} | _]}
        when action in ["action", "create", "update", "destroy"] ->
          {:signal_modules, path}

        {{:argument, 1},
         [
           %Node{name: "emit", arguments: [module | _]},
           %Node{name: action},
           %Node{name: "actions"} | _
         ]}
        when action in ["action", "create", "update", "destroy"] ->
          {{:signal_names, module}, path}

        {{:argument, 0},
         [
           %Node{name: "on"},
           %Node{name: "from", arguments: [module | _]},
           %Node{name: "signals_in"} | _
         ]} ->
          {{:signal_names, module}, path}

        _ ->
          nil
      end
    end
  end

  defp signal_payload_completion(value, position, path) do
    case {position, Enum.reverse(path)} do
      {{:option, key},
       [
         %Node{name: "on"} = listener,
         %Node{name: "from", arguments: [module | _]},
         %Node{name: "signals_in"} | _
       ]} ->
        listener_mapping_cursor(option_key(key), value, module, listener, path)

      {{:argument, 0},
       [
         %Node{name: key},
         %Node{name: "on"} = listener,
         %Node{name: "from", arguments: [module | _]},
         %Node{name: "signals_in"} | _
       ]}
      when key in ["inputs", "args", "get_by", "action", "read_action", "argument"] ->
        listener_mapping_cursor(key, value, module, listener, path)

      {{:option, key},
       [%Node{name: "emit"} = emit, %Node{name: action}, %Node{name: "actions"} | _]} ->
        signal_payload_cursor(option_key(key), value, emit, action, path)

      {{:argument, 0},
       [
         %Node{name: key},
         %Node{name: "emit"} = emit,
         %Node{name: action},
         %Node{name: "actions"} | _
       ]}
      when key in ["fields", "values", "phase"] ->
        signal_payload_cursor(key, value, emit, action, path)

      _ ->
        nil
    end
  end

  defp listener_mapping_cursor(key, value, _module, listener, path)
       when key in ["action", "read_action", "argument"] do
    if cursor_placeholder?(value), do: {{:listener_action, key, listener}, path}
  end

  defp listener_mapping_cursor(key, {:list, entries}, module, listener, path),
    do: listener_mapping_cursor(key, entries, module, listener, path)

  defp listener_mapping_cursor(
         key,
         entries,
         module,
         %Node{arguments: [signal, _ | _]} = listener,
         path
       )
       when key in ["inputs", "args", "get_by"] and is_list(entries) do
    case signal_mapping_key_cursor(entries) do
      {:ok, spelling, selected} ->
        {{:listener_mapping_keys, module, signal, key, listener, spelling, selected}, path}

      :error ->
        Enum.find_value(entries, fn
          {:option, _key, value} ->
            if cursor_placeholder?(value), do: {{:listener_signal_fields, module, signal}, path}

          {:tuple, [_, value]} ->
            if cursor_placeholder?(value), do: {{:listener_signal_fields, module, signal}, path}

          _ ->
            nil
        end)
    end
  end

  defp listener_mapping_cursor(_key, _entries, _module, _listener, _path), do: nil

  defp signal_payload_cursor(
         "phase",
         value,
         %Node{arguments: [module, signal | _]},
         _action,
         path
       ) do
    if cursor_placeholder?(value), do: {{:signal_phase, module, signal}, path}
  end

  defp signal_payload_cursor(key, {:list, values}, emit, action, path),
    do: signal_payload_cursor(key, values, emit, action, path)

  defp signal_payload_cursor(
         key,
         entries,
         %Node{arguments: [module, signal | _]},
         action,
         path
       )
       when key in ["fields", "values"] and is_list(entries) do
    case signal_mapping_key_cursor(entries) do
      {:ok, spelling, selected} ->
        {{:signal_payload_keys, module, signal, key, action, spelling, selected}, path}

      :error ->
        Enum.find_value(entries, &signal_payload_value(key, &1, {module, signal, action}, path))
    end
  end

  defp signal_payload_cursor(_key, _value, _emit, _action, _path), do: nil

  defp signal_mapping_key_cursor(entries) do
    case Enum.split_with(entries, &signal_key_placeholder?/1) do
      {[cursor | _], selected} ->
        selected = for entry <- selected, name = signal_payload_key(entry), do: name

        spelling =
          case cursor do
            {:tuple, _} -> :tuple_key
            {:symbol, _} -> :symbol
            _ -> :entry
          end

        {:ok, spelling, selected}

      {[], _} ->
        :error
    end
  end

  defp signal_key_placeholder?({:tuple, [key | _]}), do: cursor_placeholder?(key)
  defp signal_key_placeholder?(entry), do: cursor_placeholder?(entry)

  defp signal_payload_key({:option, key, _}), do: option_key(key)
  defp signal_payload_key({:tuple, [key, _]}), do: signal_payload_key(key)
  defp signal_payload_key({:symbol, name}), do: name
  defp signal_payload_key(_value), do: nil

  defp signal_payload_value("fields", {:tuple, [key, value]}, action, path),
    do: signal_payload_value("fields", {:option, key, value}, action, path)

  defp signal_payload_value("fields", {:option, _key, value}, {_, _, "action"}, path) do
    if cursor_placeholder?(value), do: {:signal_result_fields, path}
  end

  defp signal_payload_value("fields", {:option, _key, value}, {_, _, action}, path)
       when action in ["create", "update", "destroy"] do
    if cursor_placeholder?(value), do: {{:expression, [:attribute_field]}, path}
  end

  defp signal_payload_value(
         "values",
         {:option, _key, {:call, "previous", [field]}},
         {_, _, action},
         path
       )
       when action in ["update", "destroy"] do
    if cursor_placeholder?(field), do: {{:expression, [:attribute_field]}, path}
  end

  defp signal_payload_value("values", {:option, key, value}, {module, signal, action}, path) do
    if cursor = default_value_cursor(value, 0) do
      {{:signal_argument_value, module, signal, option_key(key), action, cursor}, path}
    end
  end

  defp signal_payload_value(_key, _entry, _action, _path), do: nil

  defp use_extension_completion(value, position, path) do
    case {position, Enum.reverse(path)} do
      {{:option, key}, [%Node{name: "use_options"} | _]} ->
        use_extension_cursor(key, value, path)

      {{:argument, 0}, [%Node{name: key}, %Node{name: "use_options"} | _]} ->
        use_extension_cursor(key, value, path)

      _ ->
        nil
    end
  end

  defp use_extension_cursor(key, value, path)
       when key in ~w(extensions data_layer authorizers notifiers) do
    values =
      case value do
        {:list, entries} -> entries
        other -> List.wrap(other)
      end

    {cursors, selected} = Enum.split_with(values, &cursor_placeholder?/1)

    case cursors do
      [{:symbol, @completion_marker} | _] -> {{:use_extension, key, :symbol, selected}, path}
      [_ | _] -> {{:use_extension, key, :bare, selected}, path}
      [] -> nil
    end
  end

  defp use_extension_cursor(_key, _value, _path), do: nil

  defp fragment_completion(value, position, path) when is_list(value) do
    case {position, Enum.reverse(path)} do
      {{:option, "fragments"}, [%Node{name: "use_options"} | _]} ->
        fragment_list_cursor(value, path)

      {{:argument, 0}, [%Node{name: "fragments"}, %Node{name: "use_options"} | _]} ->
        fragment_list_cursor(value, path)

      _ ->
        nil
    end
  end

  defp fragment_completion(_value, _position, _path), do: nil

  defp fragment_list_cursor(values, path) do
    {cursor, selected} = Enum.split_with(values, &cursor_placeholder?/1)
    if cursor != [], do: {{:fragment_modules, selected}, path}
  end

  defp pipeline_completion(value, {:argument, 0}, path) do
    case Enum.reject(path, &(&1.name == "dsl")) do
      [_root, %Node{name: "actions"}, %Node{name: action}, %Node{name: "pipe_through"}]
      when action in ["action", "create", "read", "update", "destroy"] ->
        {cursor, selected} = Enum.split_with(List.wrap(value), &cursor_placeholder?/1)
        if cursor != [], do: {{:pipelines, selected}, path}

      _ ->
        nil
    end
  end

  defp pipeline_completion(_value, _position, _path), do: nil

  defguardp reactor_root?(root)
            when root.name == "reactor" or
                   (root.name == "fragment" and tl(root.arguments) == ["for", "reactor"])

  defp reactor_reference_completion(value, position, [%Node{} = root | _] = path)
       when reactor_root?(root) do
    case {position, List.last(path).name} do
      {{:argument, 0}, "return"} ->
        if cursor_placeholder?(value), do: {{:reactor_reference, "return"}, Enum.drop(path, -1)}

      {{:option, "return"}, owner} when owner in ["map", "matches?", "default", "transaction"] ->
        if cursor_placeholder?(value), do: {{:reactor_reference, "return"}, path}

      {{:argument, 0}, "wait_for"} ->
        {cursor, selected} = Enum.split_with(List.wrap(value), &cursor_placeholder?/1)
        if cursor != [], do: {{:reactor_reference, {:wait_for, selected}}, path}

      _ ->
        if kind = reactor_template_cursor(value),
          do: {{:reactor_reference, kind}, path}
    end
  end

  defp reactor_reference_completion(_value, _position, _path), do: nil

  defp reactor_template_cursor({:call, kind, [reference | _]})
       when kind in ["input", "result", "element"] do
    if cursor_placeholder?(reference), do: kind
  end

  defp reactor_template_cursor({:call, "implementation", _}), do: nil

  defp reactor_template_cursor({:option, _, value}), do: reactor_template_cursor(value)

  defp reactor_template_cursor(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> reactor_template_cursor()

  defp reactor_template_cursor(values) when is_list(values),
    do: Enum.find_value(values, &reactor_template_cursor/1)

  defp reactor_template_cursor(_), do: nil

  defp reactor_input_completion(value, {:argument, 0}, [%Node{} = root | _] = path)
       when reactor_root?(root) do
    case Enum.take(path, -2) do
      [%Node{name: kind, arguments: [_, target | _]} = step, %Node{name: "argument"}]
      when kind in ["compose", "recurse"] and is_binary(target) ->
        if cursor_placeholder?(value), do: {{:reactor_inputs, target, step}, path}

      _ ->
        nil
    end
  end

  defp reactor_input_completion(_value, _position, _path), do: nil

  defp identity_completion(value, position, path) do
    case {position, Enum.reject(path, &(&1.name == "dsl"))} do
      {{:argument, 1}, [_root, %Node{name: "identities"}, %Node{name: "identity"}]} ->
        {cursor, selected} = Enum.split_with(List.wrap(value), &cursor_placeholder?/1)
        if cursor != [], do: {{:list_element, position, selected}, path}

      {{:option, key}, [_root, %Node{name: "actions"}, %Node{name: "create"}]} ->
        if option_key(key) == "upsert_identity" && cursor_placeholder?(value),
          do: {:identity_names, path}

      {{:argument, 0},
       [_root, %Node{name: "actions"}, %Node{name: "create"}, %Node{name: "upsert_identity"}]} ->
        if cursor_placeholder?(value), do: {:identity_names, path}

      _ ->
        nil
    end
  end

  defp multitenancy_attribute_completion(value, position, path) do
    case {position, Enum.reject(path, &(&1.name == "dsl"))} do
      {{:argument, 0}, [_root, %Node{name: "multitenancy"}, %Node{name: "attribute"}]} ->
        if cursor_placeholder?(value), do: {{:list_element, position, []}, path}

      {{:option, "attribute"}, [_root, %Node{name: "multitenancy"}]} ->
        if cursor_placeholder?(value), do: {{:list_element, position, []}, path}

      _ ->
        nil
    end
  end

  defp action_field_completion(value, position, path) do
    case {position, Enum.reject(path, &(&1.name == "dsl"))} do
      {{:argument, 0}, [_root, %Node{name: "actions"}, %Node{name: "defaults"}]}
      when is_list(value) ->
        Enum.find_value(value, fn
          {:option, key, fields} ->
            if option_key(key) in ["create", "update"],
              do: field_list_cursor(fields, :default_action_inputs, path)

          _ ->
            nil
        end)

      {{:argument, 0},
       [_root, %Node{name: "actions"}, %Node{name: "create"}, %Node{name: "upsert_fields"}]} ->
        upsert_field_cursor(value, position, path)

      {{:option, "upsert_fields"}, [_root, %Node{name: "actions"}, %Node{name: "create"}]} ->
        upsert_field_cursor(value, position, path)

      {{:argument, 0},
       [_root, %Node{name: "actions"}, %Node{name: "read"}, %Node{name: "get_by"}]} ->
        read_lookup_cursor(value, path)

      {{:option, "get_by"}, [_root, %Node{name: "actions"}, %Node{name: "read"}]} ->
        read_lookup_cursor(value, path)

      _ ->
        nil
    end
  end

  defp read_lookup_cursor({:list, values}, path), do: read_lookup_cursor(values, path)

  defp read_lookup_cursor(values, path) do
    {cursor, selected} = Enum.split_with(List.wrap(values), &cursor_placeholder?/1)
    if cursor != [], do: {{:expression, [{:read_lookup_fields, selected}]}, path}
  end

  defp upsert_field_cursor({:tuple, [tag, fields]}, position, path) do
    if option_key(tag) in ["replace", "replace_all_except"],
      do: field_list_cursor(fields, position, path)
  end

  defp upsert_field_cursor(_value, _position, _path), do: nil

  @doc false
  def literal_list_cursor({:list, values}), do: literal_list_cursor(values)

  def literal_list_cursor(values) when is_list(values) do
    case Enum.split_with(values, &cursor_placeholder?/1) do
      {[{:symbol, @completion_marker} | _], selected} -> {:symbol, selected}
      {[_ | _], selected} -> {:bare, selected}
      {[], _} -> nil
    end
  end

  def literal_list_cursor(_value), do: nil

  defp field_list_cursor({:list, values}, position, path),
    do: field_list_cursor(values, position, path)

  defp field_list_cursor(values, position, path) do
    {cursor, selected} = Enum.split_with(List.wrap(values), &cursor_placeholder?/1)
    if cursor != [], do: {{:list_element, position, selected}, path}
  end

  @relationship_attribute_options %{
    "source_attribute" => :source,
    "destination_attribute" => :destination,
    "source_attribute_on_join_resource" => :join,
    "destination_attribute_on_join_resource" => :join
  }

  defp relationship_attribute_completion(value, position, path) do
    case {position, Enum.reject(path, &(&1.name == "dsl"))} do
      {{:option, key}, [_root, %Node{name: "relationships"}, relationship]} ->
        relationship_attribute_slot(option_key(key), value, relationship, path)

      {{:argument, 0}, [_root, %Node{name: "relationships"}, relationship, %Node{name: key}]} ->
        relationship_attribute_slot(key, value, relationship, path)

      _ ->
        nil
    end
  end

  defp relationship_attribute_slot("temporal_keys", value, %Node{name: kind} = relationship, path)
       when kind in ["belongs_to", "has_one", "has_many"] do
    case value do
      {:tuple, values} ->
        case Enum.find_index(values, &cursor_placeholder?/1) do
          index when index in [0, 1] -> {{:temporal_keys, index, relationship}, path}
          _ -> nil
        end

      value ->
        if cursor_placeholder?(value), do: {{:temporal_keys, :tuple, relationship}, path}
    end
  end

  defp relationship_attribute_slot("through", value, %Node{name: kind} = relationship, path)
       when kind in ["has_one", "has_many"] do
    values =
      case value do
        {:list, values} -> values
        value -> List.wrap(value)
      end

    {prefix, cursor} = Enum.split_while(values, &(!cursor_placeholder?(&1)))

    if cursor != [] do
      case prefix do
        [] ->
          {{:relationship_hops, [], relationship}, path}

        _ ->
          with {:path, hops} <- expression_target(prefix) do
            {{:relationship_hops, hops, relationship}, path}
          end
      end
    end
  end

  defp relationship_attribute_slot("read_action", value, relationship, path) do
    if cursor_placeholder?(value), do: {{:relationship_read, :actions, relationship}, path}
  end

  defp relationship_attribute_slot("read_action_arguments", {:map, entries}, relationship, path) do
    if selection = argument_map_cursor(entries),
      do: {{:relationship_read, selection, relationship}, path}
  end

  defp relationship_attribute_slot(key, value, %Node{name: kind} = relationship, path)
       when kind in ~w(belongs_to has_one has_many many_to_many) do
    if cursor_placeholder?(value) do
      case Map.get(@relationship_attribute_options, key) do
        :join when kind == "many_to_many" ->
          {{:relationship_attributes, :join, relationship}, path}

        scope when scope in [:source, :destination] ->
          {{:relationship_attributes, scope, relationship}, path}

        _ ->
          nil
      end
    end
  end

  defp relationship_attribute_slot(_key, _value, _relationship, _path), do: nil

  @declared_aggregates Enum.map(Ash.Expr.aggregate_kinds(), &Atom.to_string/1)
  @positional_aggregate_fields ~w(first sum list max min avg)

  defp declared_aggregate_completion(value, position, path) do
    case Enum.reject(path, &(&1.name == "dsl")) do
      [_root, %Node{name: "aggregates"}, %Node{name: name} = aggregate | tail]
      when name in @declared_aggregates ->
        declared_aggregate_slot(value, position, aggregate, tail, path)

      _ ->
        nil
    end
  end

  defp declared_aggregate_slot(value, {:argument, 1}, _aggregate, [], path) do
    case declared_path_cursor(value) do
      [{:aggregate_target, relationships, spelling}] ->
        {{:declared_aggregate_target, relationships, spelling}, path}

      nil ->
        nil
    end
  end

  defp declared_aggregate_slot(value, {:argument, 2}, %Node{name: kind}, [], path)
       when kind in @positional_aggregate_fields do
    if cursor_placeholder?(value), do: {{:expression, [:aggregate_field]}, path}
  end

  defp declared_aggregate_slot(value, {:option, key}, aggregate, [], path),
    do: declared_aggregate_option(value, key, aggregate, path)

  defp declared_aggregate_slot(
         value,
         {:argument, 0},
         %Node{arguments: [_, target | _]},
         [%Node{name: "join_filter"}],
         path
       ) do
    with {:path, relationships} <- expression_target(target),
         [{:aggregate_target, prefix, spelling}] <- declared_path_cursor(value),
         true <- Enum.take(relationships, length(prefix)) == prefix,
         next when is_binary(next) <- Enum.at(relationships, length(prefix)) do
      {{:expression, [{:join_target, next, spelling}]}, path}
    else
      _ -> nil
    end
  end

  defp declared_aggregate_slot(value, {:argument, 0}, aggregate, [%Node{name: key}], path),
    do: declared_aggregate_option(value, key, aggregate, path)

  defp declared_aggregate_slot(_value, _position, _aggregate, _tail, _path), do: nil

  defp declared_aggregate_option(value, "field", %Node{name: kind}, path) when kind != "exists" do
    if cursor_placeholder?(value), do: {{:expression, [:aggregate_field]}, path}
  end

  defp declared_aggregate_option(value, "read_action", _aggregate, path) do
    if cursor_placeholder?(value), do: {{:expression, [:aggregate_read_action]}, path}
  end

  defp declared_aggregate_option(_value, _key, _aggregate, _path), do: nil

  defp declared_path_cursor({:reference, [_, _ | _]}), do: nil

  defp declared_path_cursor(value) when is_binary(value) do
    if !String.contains?(value, "."), do: aggregate_target_cursor(value)
  end

  defp declared_path_cursor(value), do: aggregate_target_cursor(value)

  defp structured_sort_cursor(value, {:argument, 0}, %Node{name: name})
       when name in @sort_options,
       do: sort_cursor(value)

  defp structured_sort_cursor(value, {:option, key}, _node) when key in @sort_options,
    do: sort_cursor(value)

  defp structured_sort_cursor(_value, _position, _node), do: nil

  defp sort_cursor({:option, @completion_marker, _}), do: {:sort_fields, []}

  defp sort_cursor({:option, key, value}), do: sort_value_cursor(option_key(key), value)

  defp sort_cursor({:tuple, [field, value]}),
    do: sort_cursor(field) || sort_value_cursor(field, value)

  defp sort_cursor({:list, values}), do: sort_cursor(values)
  defp sort_cursor(values) when is_list(values), do: Enum.find_value(values, &sort_cursor/1)

  defp sort_cursor({:symbol, name}), do: sort_cursor(name)
  defp sort_cursor({:reference, path}), do: sort_field_cursor(path)
  defp sort_cursor(name) when is_binary(name), do: sort_field_cursor(String.split(name, "."))
  defp sort_cursor(_value), do: nil

  defp sort_value_cursor(field, {:tuple, [inputs]}), do: sort_calculation_cursor(field, inputs)

  defp sort_value_cursor(field, {:tuple, [inputs, direction]}) do
    sort_direction_cursor(direction) || sort_calculation_cursor(field, inputs)
  end

  defp sort_value_cursor(field, value) do
    sort_direction_cursor(value) || sort_calculation_cursor(field, value)
  end

  defp sort_calculation_cursor(field, {kind, entries}) when kind in [:map, :list],
    do: sort_calculation_cursor(field, entries)

  defp sort_calculation_cursor(field, entries) when is_list(entries) do
    field = option_key(field)

    if is_binary(field) and Enum.any?(entries, &filter_key_placeholder?/1) do
      {relationships, name} = call_path(field)
      {:sort_calculation_inputs, name, relationships, selected_query_keys(entries)}
    end
  end

  defp sort_calculation_cursor(_field, _entries), do: nil

  defp sort_field_cursor(path) do
    case List.pop_at(path, -1) do
      {@completion_marker, relationships} -> {:sort_fields, relationships}
      _ -> nil
    end
  end

  defp sort_direction_cursor(value) do
    if value in [
         @completion_marker,
         {:symbol, @completion_marker},
         {:reference, [@completion_marker]}
       ],
       do: :sort_directions
  end

  defp argument_map_cursor(entries) do
    entries_with_keys =
      for {kind, key, value} <- entries,
          kind in [:option, :entry, :map_entry],
          name = filter_key_name(key),
          do: {name, value}

    if Enum.any?(entries, &filter_key_placeholder?/1) do
      {:arguments, Enum.map(entries_with_keys, &elem(&1, 0))}
    else
      Enum.find_value(entries_with_keys, fn {name, value} ->
        if cursor = default_value_cursor(value, 0), do: {:argument_value, name, cursor}
      end)
    end
  end

  defp structured_filter_cursor(value, {:argument, 0}, path) do
    case List.last(path) do
      %Node{name: name} when name in ["filter", "base_filter"] -> filter_cursor(value)
      _ -> nil
    end
  end

  defp structured_filter_cursor(value, {:argument, 1}, path) do
    case List.last(path) do
      %Node{name: "join_filter"} -> filter_cursor(value)
      _ -> nil
    end
  end

  defp structured_filter_cursor(value, {:option, key}, path) do
    case List.last(path) do
      %Node{name: name} when name in ["filter", "base_filter", "join_filter"] ->
        filter_cursor({:option, key, value})

      _ when key in ["filter", "base_filter"] ->
        filter_cursor(value)

      _ ->
        nil
    end
  end

  defp structured_filter_cursor(_value, _position, _path), do: nil

  defp constraint_cursor(value, {:option, key}, _path)
       when key in ["constraints", {:symbol, "constraints"}, {:string, "constraints"}],
       do: constraint_entries(value, [])

  defp constraint_cursor(value, {:argument, 0}, path) do
    if List.last(path).name == "constraints", do: constraint_entries(value, [])
  end

  defp constraint_cursor(_value, _position, _path), do: nil

  defp constraint_entries(values, path), do: List.first(constraint_entry_contexts(values, path))

  defp constraint_entry_contexts(values, path) when is_list(values) do
    entries = for {:option, key, value} <- values, do: {option_key(key), value}

    list = if entries == [], do: literal_list_cursor(values)

    cond do
      list ->
        [{:list_or_keys, Enum.reverse(path), list}]

      @completion_marker in values || List.keymember?(entries, @completion_marker, 0) ->
        used = for {key, _} <- entries, key != @completion_marker, do: key
        [{:keys, Enum.reverse(path), used}]

      true ->
        Enum.flat_map(entries, fn {key, value} ->
          case {value, array_element_cursor(value)} do
            {@completion_marker, _} -> [{:value, Enum.reverse(path), {key, :bare}}]
            {{:symbol, @completion_marker}, _} -> [{:value, Enum.reverse(path), {key, :symbol}}]
            {_, nil} -> constraint_entry_contexts(value, [constraint_step(key, entries) | path])
            {_, spelling} -> [{:array_element, Enum.reverse(path), {key, spelling}}]
          end
        end)
    end
  end

  defp constraint_entry_contexts(_value, _path), do: []

  defp constraint_step("constraints" = key, entries), do: {key, List.keyfind(entries, "type", 0)}

  defp constraint_step("inner_constraints" = key, entries),
    do: {key, List.keyfind(entries, "inner_type", 0)}

  defp constraint_step(key, _entries), do: {key, nil}

  defp filter_cursor(value, visibility \\ :all) do
    case filter_value_cursor(value, []) do
      {selectors, spelling, selected} ->
        {:filter_values, Enum.reverse(selectors), spelling, selected, visibility}

      nil ->
        if selectors = filter_key_cursor(value, []) do
          key_kind = if visibility == :public, do: :filter_input_keys, else: :filter_keys
          {key_kind, selectors}
        end
    end
  end

  defp filter_value_cursor({kind, entries}, selectors) when kind in [:list, :map],
    do: filter_value_cursor(entries, selectors)

  defp filter_value_cursor(entries, selectors) when is_list(entries),
    do: Enum.find_value(entries, &filter_value_cursor(&1, selectors))

  defp filter_value_cursor({kind, key, value}, selectors)
       when kind in [:option, :entry, :map_entry] do
    case filter_key_name(key) do
      nil ->
        nil

      group when group in ["and", "or", "not"] ->
        filter_value_cursor(value, selectors)

      key ->
        selectors = [key | selectors]
        candidate = if key == "in", do: membership_cursor(value), else: comparison_literal(value)

        case candidate do
          {spelling, selected} -> {selectors, spelling, selected}
          nil -> filter_value_cursor(value, selectors)
        end
    end
  end

  defp filter_value_cursor(_value, _selectors), do: nil

  defp filter_key_name({kind, name})
       when kind in [:symbol, :string, :literal] and is_binary(name),
       do: name

  defp filter_key_name(name) when is_binary(name), do: name
  defp filter_key_name(_key), do: nil

  defp filter_key_cursor({kind, entries}, selectors) when kind in [:list, :map],
    do: filter_key_cursor(entries, selectors)

  defp filter_key_cursor(entries, selectors) when is_list(entries) do
    if Enum.any?(entries, &filter_key_placeholder?/1) do
      Enum.reverse(selectors)
    else
      Enum.find_value(entries, &filter_key_cursor(&1, selectors))
    end
  end

  defp filter_key_cursor({kind, key, value}, selectors)
       when kind in [:option, :map_entry, :entry] do
    case filter_key_name(key) do
      nil -> nil
      group when group in ["and", "or", "not"] -> filter_key_cursor(value, selectors)
      field -> filter_key_cursor(value, [field | selectors])
    end
  end

  defp filter_key_cursor(_value, _selectors), do: nil

  defp filter_key_placeholder?({:option, @completion_marker, _}), do: true

  defp filter_key_placeholder?(entry),
    do: entry in [@completion_marker, {:reference, [@completion_marker]}]

  defp array_element_cursor({:tuple, [array, element]})
       when array in ["array", {:symbol, "array"}] do
    case element do
      @completion_marker -> :bare
      {:symbol, @completion_marker} -> :symbol
      value -> array_element_cursor(value)
    end
  end

  defp array_element_cursor(_value), do: nil

  defp expression_or_binding(value, path) do
    binding_completion(value) ||
      case expression_completion(value) do
        nil -> nil
        segments -> {{:expression, segments}, path}
      end
  end

  defp builtin_callback_binding(name, arguments, kind) do
    with {index, arity} <- Declarations.builtin_callback(kind, name),
         {:call, "implementation", _} = callback <- Enum.at(arguments, index),
         {:binding, spelling} <- binding_completion(callback) do
      {:binding, spelling, arity}
    end
  end

  defp builtin_schema_binding(name, arguments, kind) do
    arguments
    |> Enum.with_index()
    |> Enum.find_value(fn
      {{:call, "implementation", _} = value, index} ->
        with {:binding, spelling} <- binding_completion(value),
             type when not is_nil(type) <- Behaviors.builtin_binding_type(kind, name, index) do
          {:builtin_schema_binding, type, spelling}
        else
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp builtin_field_cursor(name, arguments, kind) do
    arguments
    |> Enum.with_index()
    |> Enum.find_value(fn {value, index} ->
      case Behaviors.builtin_field_argument(kind, name, index) do
        {groups, shape} ->
          cond do
            cursor_placeholder?(value) ->
              {:behavior_fields, groups, []}

            shape == :list && match?({:list, _}, value) ->
              {:list, values} = value

              if Enum.any?(values, &cursor_placeholder?/1), do: {:behavior_fields, groups, values}

            true ->
              nil
          end

        nil ->
          nil
      end
    end)
  end

  defp builtin_policy_cursor(name, [target | options], :policy_check) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Policy.Check.Builtins.", "")

    case name do
      "signal_in" ->
        policy_reference_cursor(target, options, :signal_modules, :signal_names)

      "accessing_from" ->
        policy_reference_cursor(
          target,
          options,
          :policy_source_resource,
          :policy_source_relationships
        )

      "just_created_with_action" ->
        if options == [] and cursor_placeholder?(target),
          do: {:behavior_scope, [{:policy_actions, ["create"], []}]}

      name when name in ["action", "action_type", "resource"] ->
        if options == [], do: policy_selector_cursor(name, target)

      "selecting" ->
        if options == [] and cursor_placeholder?(target),
          do: {:behavior_scope, [{:query_fields, :load, []}]}

      "changing_attributes" ->
        changing_attributes_cursor(builtin_option_entries([target | options]))

      "loading" ->
        with [] <- options,
             [{:aggregate_target, path, _spelling}] <- declared_path_cursor(target) do
          {:behavior_scope, [{:policy_load_path, path}]}
        else
          _ -> nil
        end

      name when name in ["relates_to_actor_via", "can_read"] ->
        case aggregate_target_cursor(target) do
          [{:aggregate_target, [], _}] ->
            {:behavior_scope, [{:relationship_target, [], :symbol}]}

          [{:aggregate_target, path, :list}] ->
            {:behavior_scope, [{:relationship_target, path, :list}]}

          _ when name == "can_read" ->
            policy_read_action_cursor(target, options)

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp builtin_policy_cursor(_name, _arguments, _kind), do: nil

  defp changing_attributes_cursor(entries) do
    case Enum.find(entries, &(cursor_placeholder?(&1) || filter_key_placeholder?(&1))) do
      nil ->
        Enum.find_value(entries, fn
          {:option, _, {:list, options}} ->
            if Enum.any?(options, &filter_key_placeholder?/1) do
              {:builtin_options, Behaviors.changing_attributes_options(),
               {:keys, named_option_keys(options)}}
            end

          _ ->
            nil
        end)

      cursor ->
        selected =
          Enum.flat_map(entries -- [cursor], fn
            {:symbol, name} -> [name]
            {:option, key, _} -> [option_key(key)]
            _ -> []
          end)

        spelling = if match?({:symbol, _}, cursor), do: :symbol, else: :both
        {:behavior_scope, [{:policy_changing_attributes, selected, spelling}]}
    end
  end

  defp validation_action_cursor(name, [target], :validation)
       when name in [
              "action_is",
              "Ash.Resource.Validation.Builtins.action_is",
              "Elixir.Ash.Resource.Validation.Builtins.action_is"
            ],
       do: policy_selector_cursor("action_is", target)

  defp validation_action_cursor(_name, _arguments, _kind), do: nil

  defp policy_selector_cursor(name, {:list, entries}), do: policy_selector_cursor(name, entries)

  defp policy_selector_cursor(name, argument) do
    {cursor, selected} = Enum.split_with(List.wrap(argument), &cursor_placeholder?/1)

    if cursor != [] do
      case name do
        "action" ->
          {:behavior_scope, [{:policy_actions, :all, Enum.map(selected, &option_key/1)}]}

        "action_is" ->
          {:behavior_scope, [{:validation_actions, Enum.map(selected, &option_key/1)}]}

        "action_type" ->
          {:policy_reference, {:policy_action_types, Enum.map(selected, &option_key/1)}}

        "resource" ->
          {:policy_reference,
           {:policy_selector_resources, Enum.map(selected, &policy_module_name/1)}}
      end
    end
  end

  defp policy_module_name({:reference, parts}), do: Enum.join(parts, ".")
  defp policy_module_name(name), do: name

  defp policy_reference_cursor(target, options, resource_context, reference_context) do
    if cursor_placeholder?(target) do
      {:policy_reference, resource_context}
    else
      case options do
        [reference] ->
          if cursor_placeholder?(reference), do: {:policy_reference, {reference_context, target}}

        _ ->
          nil
      end
    end
  end

  defp policy_read_action_cursor(target, [{:list, options}]),
    do: policy_read_action_cursor(target, options)

  defp policy_read_action_cursor(target, options) do
    with {:path, [_ | _] = relationships} <- expression_target(target),
         true <-
           Enum.any?(options, fn
             {:option, key, value} -> option_key(key) == "action" && cursor_placeholder?(value)
             _ -> false
           end) do
      {:behavior_scope, relationships ++ [:aggregate_read_action]}
    else
      _ -> nil
    end
  end

  defp managed_relationship_cursor(name, arguments, :change)
       when name in [
              "manage_relationship",
              "Ash.Resource.Change.Builtins.manage_relationship",
              "Elixir.Ash.Resource.Change.Builtins.manage_relationship"
            ] do
    {positional, options} = builtin_option_arguments(arguments, 1..2)

    with {:symbol, relationship} <- managed_relationship_name(positional) do
      Enum.find_value(builtin_option_entries(options), fn
        {:option, key, {:tuple, [{:symbol, operation} | arguments]}} ->
          with index when is_integer(index) <- Enum.find_index(arguments, &cursor_placeholder?/1) do
            {:behavior_scope,
             [
               {:managed_action, relationship, option_key(key), operation, index,
                length(arguments)}
             ]}
          end

        {:option, key, value} ->
          if option_key(key) in ["value_is_key", "order_is_key"] && cursor_placeholder?(value),
            do: {:behavior_scope, [{:enter, {:path, [relationship]}}, :attribute_field]}

        _ ->
          nil
      end)
    else
      _ -> nil
    end
  end

  defp managed_relationship_cursor(_name, _arguments, _kind), do: nil

  defp managed_relationship_name([argument, {:literal, nil}]), do: argument
  defp managed_relationship_name(positional), do: List.last(positional)

  defp cascade_action_cursor(name, [{:symbol, relationship} | options], :change) do
    name =
      name
      |> String.replace_prefix("Elixir.", "")
      |> String.replace_prefix("Ash.Resource.Change.Builtins.", "")

    with type when not is_nil(type) <-
           %{"cascade_update" => "update", "cascade_destroy" => "destroy"}[name] do
      Enum.find_value(builtin_option_entries(options), fn
        {:option, key, value} ->
          if(cursor_placeholder?(value)) do
            case option_key(key) do
              "action" ->
                {:behavior_scope, [{:related_change_actions, relationship, type}]}

              "read_action" ->
                {:behavior_scope, [{:related_change_actions, relationship, "read"}]}

              _ ->
                nil
            end
          end

        _ ->
          nil
      end)
    end
  end

  defp cascade_action_cursor(_name, _arguments, _kind), do: nil

  defp reactor_module_cursor(name, [module | _], :action_implementation) do
    name = String.replace_prefix(name, "Elixir.", "")
    builtins = inspect(Ash.Resource.Actions.Implementation.Builtins)

    if name in ["reactor", builtins <> ".reactor"] and cursor_placeholder?(module),
      do: :reactor_module
  end

  defp reactor_module_cursor(_name, _arguments, _kind), do: nil

  defp builtin_argument_cursor(name, [load], :change)
       when name in [
              "load",
              "Ash.Resource.Change.Builtins.load",
              "Elixir.Ash.Resource.Change.Builtins.load"
            ] do
    if segments = query_load_cursor(load, :load), do: {:behavior_scope, segments}
  end

  defp builtin_argument_cursor(name, [fields], :change)
       when name in [
              "select",
              "ensure_selected",
              "Ash.Resource.Change.Builtins.select",
              "Ash.Resource.Change.Builtins.ensure_selected",
              "Elixir.Ash.Resource.Change.Builtins.select",
              "Elixir.Ash.Resource.Change.Builtins.ensure_selected"
            ] do
    if segments = query_fields_cursor(fields, :selection), do: {:behavior_scope, segments}
  end

  defp builtin_argument_cursor(name, [{:list, _} = fields | _], :calculation)
       when name in [
              "concat",
              "Ash.Resource.Calculation.Builtins.concat",
              "Elixir.Ash.Resource.Calculation.Builtins.concat"
            ] do
    if segments = query_fields_cursor(fields, :load), do: {:behavior_scope, segments}
  end

  defp builtin_argument_cursor(name, arguments, :preparation)
       when name in [
              "build",
              "Ash.Resource.Preparation.Builtins.build",
              "Elixir.Ash.Resource.Preparation.Builtins.build"
            ] do
    query_build_behavior_cursor(arguments) ||
      case query_build_cursor(arguments) do
        nil -> builtin_option_cursor(name, arguments, :preparation)
        segments -> {:behavior_scope, segments}
      end
  end

  defp builtin_argument_cursor(name, arguments, kind) do
    fields = builtin_field_cursor(name, arguments, kind)
    options = builtin_option_cursor(name, arguments, kind)

    case {fields, options} do
      {{:behavior_fields, _, _} = fields, {:builtin_options, schema, {:keys, used}}} ->
        {:behavior_field_or_option, fields, schema, used}

      {fields, options} ->
        fields || options
    end
  end

  defp query_build_behavior_cursor(arguments) do
    arguments
    |> builtin_option_entries()
    |> Enum.find_value(fn
      {:option, "calculate", {:tuple, [_, _, implementation | _]}} ->
        query_implementation_cursor(implementation, :calculation, Ash.Resource.Calculation)

      {:option, "aggregate", {:tuple, [_, {:symbol, "custom"}, _, options]}} ->
        options =
          case options do
            {:list, values} -> values
            values -> List.wrap(values)
          end

        Enum.find_value(options, fn
          {:option, key, value} when key in ["implementation", {:symbol, "implementation"}] ->
            query_implementation_cursor(
              value,
              :custom_aggregate,
              Ash.Resource.Aggregate.CustomAggregate
            )

          _ ->
            nil
        end)

      _ ->
        nil
    end)
  end

  defp query_implementation_cursor(value, kind, module) do
    # Let the query cursor choose the resource for an expression inside a helper.
    if is_nil(expression_completion(value)) do
      case schema_binding_cursor(value) do
        {spelling, form, 0} -> {:typed_binding, [{:spark_behaviour, module}], spelling, form}
        _ -> behavior_cursor(value, kind)
      end
    end
  end

  defp builtin_option_cursor(name, arguments, kind) do
    with {positional, schema} <- Behaviors.builtin_options(kind, name),
         {required, supplied} <- builtin_option_arguments(arguments, positional),
         false <- Enum.any?(required, &cursor_placeholder?/1) do
      entries = builtin_option_entries(supplied)

      cond do
        Enum.any?(entries, &filter_key_placeholder?/1) ->
          {:builtin_options, schema, {:keys, named_option_keys(entries)}}

        true ->
          Enum.find_value(entries, fn
            {:option, key, value} ->
              key = option_key(key)

              if Behaviors.comparison_operand?(kind, name, key) &&
                   reference_operand_cursor?(value) do
                {:behavior_fields, [:action_inputs], []}
              else
                cond do
                  cursor_placeholder?(value) ->
                    {:builtin_options, schema, {:value, key}}

                  list = literal_list_cursor(value) ->
                    {:builtin_options, schema, {:list, key, list}}

                  true ->
                    nil
                end
              end

            _ ->
              nil
          end)
      end
    else
      _ -> nil
    end
  end

  defp reference_operand_cursor?({:tuple, [{:symbol, "ref"}, field]}),
    do: cursor_placeholder?(field)

  defp reference_operand_cursor?(value), do: cursor_placeholder?(value)

  defp builtin_option_entries([{:list, entries}]), do: entries
  defp builtin_option_entries([entries]) when is_list(entries), do: entries
  defp builtin_option_entries(entries), do: entries

  # manage_relationship can take a relationship name before its keyword options.
  defp builtin_option_arguments([argument, {:symbol, name} = relationship | options], 1..2//1)
       when name != @completion_marker,
       do: {[argument, relationship], options}

  defp builtin_option_arguments([argument, {:literal, nil} = relationship | options], 1..2//1),
    do: {[argument, relationship], options}

  defp builtin_option_arguments(arguments, 1..2//1), do: Enum.split(arguments, 1)

  defp builtin_option_arguments(arguments, positional), do: Enum.split(arguments, positional)

  @query_selections ~w(select deselect ensure_selected)

  defp query_build_cursor(arguments) do
    arguments
    |> builtin_option_entries()
    |> Enum.find_value(fn
      {:option, key, value} when key in @sort_options or key == "distinct" ->
        sort_completion_segments(value, key) || expression_completion(value)

      {:option, key, value} when key in @query_selections ->
        query_fields_cursor(value, :selection)

      {:option, key, value} when key in ["load", "strict_load"] ->
        query_load_cursor(value, :load)

      {:option, key, _} = option when key in ["filter", "filter_input"] ->
        aggregate_option_cursor(option)

      {:option, "aggregate", {:tuple, [_, _, target | options]}} ->
        aggregate_target_cursor(target) ||
          aggregate_value_cursor(target, builtin_option_entries(options))

      {:option, "calculate", {:tuple, [_, type | entries]}} ->
        cast_type_cursor(type) || expression_completion(entries)

      value ->
        expression_completion(value)
    end)
  end

  defp expression_completion({:call, "build", options}), do: query_build_cursor(options)

  defp expression_completion({:call, "Ash.Query." <> _, _}), do: nil

  defp expression_completion({:call, "arg", [_]} = call), do: field_cursor(call)

  defp expression_completion({:call, "Ash.Sort.expr_sort", [expression | type]}) do
    field_cursor(expression) || Enum.find_value(type, &sort_type_cursor/1)
  end

  defp expression_completion({:call, "calc", [expression | options]}) do
    field_cursor(expression) ||
      Enum.find_value(options, fn
        {:option, "type", target} -> cast_type_cursor(target)
        _ -> nil
      end)
  end

  defp expression_completion({:call, name, arguments})
       when name in ["expr", "where", "or_where"],
       do: field_cursor(arguments)

  defp expression_completion({:call, _name, arguments}),
    do: expression_completion(arguments)

  defp expression_completion(value) when is_list(value),
    do: Enum.find_value(value, &expression_completion/1)

  defp expression_completion(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> expression_completion()

  defp expression_completion(_), do: nil

  defp query_fields_cursor({:list, fields}, purpose), do: query_fields_cursor(fields, purpose)

  defp query_fields_cursor(fields, purpose) when is_list(fields) do
    if Enum.any?(fields, &cursor_placeholder?/1) do
      [{:query_fields, purpose, selected_query_keys(fields)}]
    end
  end

  defp query_fields_cursor(field, purpose) do
    if cursor_placeholder?(field), do: [{:query_fields, purpose, []}]
  end

  defp query_load_cursor({:list, loads}, purpose), do: query_load_cursor(loads, purpose)

  defp query_load_cursor(loads, purpose) when is_list(loads) do
    query_fields_cursor(loads, purpose) || Enum.find_value(loads, &query_load_cursor(&1, purpose))
  end

  defp query_load_cursor({:option, key, entries}, :load) when is_list(entries),
    do: query_load_cursor({:option, key, {:list, entries}}, :load)

  defp query_load_cursor({:option, key, {kind, entries} = value}, :load)
       when kind in [:list, :map] do
    name = option_key(key)

    if Enum.any?(entries, &filter_key_placeholder?/1) do
      [{:query_load_entry, name, selected_query_keys(entries), kind}]
    else
      nested_query_load_cursor(name, value, :load)
    end
  end

  defp query_load_cursor({:option, key, {:tuple, [entries | rest]}}, :load) when is_list(entries),
    do: query_load_cursor({:option, key, {:tuple, [{:list, entries} | rest]}}, :load)

  defp query_load_cursor({:option, key, {:tuple, [{kind, entries} | rest]}}, :load)
       when kind in [:list, :map] do
    name = option_key(key)

    cond do
      Enum.any?(entries, &filter_key_placeholder?/1) ->
        [{:query_load_entry, name, selected_query_keys(entries), :map}]

      match?([_through], rest) ->
        [through] = rest

        case through do
          {:list, loads} ->
            if Enum.any?(loads, &filter_key_placeholder?/1) do
              [{:query_load_entry, name, selected_query_keys(loads), :load_through}]
            else
              nested_query_load_cursor(name, through, :load, :calculation)
            end

          _ ->
            nested_query_load_cursor(name, through, :load, :calculation)
        end

      true ->
        nil
    end
  end

  defp query_load_cursor({:option, key, value}, purpose),
    do: nested_query_load_cursor(option_key(key), value, purpose)

  defp query_load_cursor(value, purpose),
    do: query_fields_cursor(value, purpose) || expression_completion(value)

  defp nested_query_load_cursor(name, value, purpose, kind \\ :value) do
    case query_load_cursor(value, purpose) do
      cursor when is_list(cursor) -> [{:load_through, name, kind} | cursor]
      nil -> nil
    end
  end

  defp selected_query_keys(entries) do
    Enum.flat_map(entries, fn
      {:symbol, name} -> [name]
      {:option, key, _} -> [option_key(key)]
      {:entry, {kind, name}, _} when kind in [:literal, :symbol] and is_binary(name) -> [name]
      _ -> []
    end)
  end

  defp filter_input_cursor(value) do
    if cursor_placeholder?(value) do
      [{:filter_input_keys, []}]
    else
      if segment = filter_cursor(value, :public), do: [segment]
    end
  end

  defp sort_completion_segments(value, "sort_input") do
    if cursor = quoted_sort_cursor(value) || sort_cursor(value), do: [:public_sort, cursor]
  end

  defp sort_completion_segments(value, _key) do
    if cursor = sort_cursor(value) do
      [cursor]
    end
  end

  defp quoted_sort_cursor({:list, values}), do: quoted_sort_cursor(values)

  defp quoted_sort_cursor(values) when is_list(values),
    do: Enum.find_value(values, &quoted_sort_cursor/1)

  defp quoted_sort_cursor({kind, value}) when kind in [:string, :literal] and is_binary(value) do
    field = value |> String.split(",") |> List.last() |> String.replace(~r/^(?:\+\+|--|[+-])/, "")

    case sort_field_cursor(String.split(field, ".", trim: true)) do
      {:sort_fields, relationships} -> {:quoted_sort_fields, relationships}
      nil -> nil
    end
  end

  defp quoted_sort_cursor(_value), do: nil

  defp field_cursor({:reference, ["arg", @completion_marker]}),
    do: [{:argument, :dot}]

  defp field_cursor({:reference, [scope | _]}) when scope in ["actor", "arg", "context"], do: nil

  defp field_cursor({:reference, segments}) do
    case List.pop_at(segments, -1) do
      {@completion_marker, path} -> path
      _ -> nil
    end
  end

  defp field_cursor({:operator, operator, left, right})
       when operator in [:==, :!=, :<, :>, :<=, :>=, :in] do
    if operator == :in do
      comparison_cursor(left, membership_cursor(right))
    else
      comparison_cursor(left, comparison_literal(right)) ||
        comparison_cursor(right, comparison_literal(left))
    end || field_cursor(left) || field_cursor(right)
  end

  defp field_cursor({:operator, :|>, value, {:call, "type", [target | options]}}),
    do: field_cursor(value) || cast_type_cursor(target) || field_cursor(options)

  defp field_cursor({:operator, :|>, value, {:call, "call", [target | arguments]}}),
    do: field_cursor(value) || field_cursor({:call, "call", [target, value | arguments]})

  defp field_cursor({:operator, :|>, value, {:call, name, arguments}}),
    do: field_cursor(value) || field_cursor({:call, name, [value | arguments]})

  defp field_cursor({:call, "type", [value, target | options]}),
    do: field_cursor(value) || cast_type_cursor(target) || field_cursor(options)

  defp field_cursor({:call, "arg", [{:reference, [@completion_marker]}]}),
    do: [{:argument, :symbol}]

  defp field_cursor({:call, "arg", [{kind, @completion_marker}]})
       when kind in [:literal, :symbol],
       do: [{:argument, :quoted}]

  defp field_cursor({:call, "ref", [{:list, _} = path | arguments]}) do
    case aggregate_target_cursor(path) do
      [{:aggregate_target, relationships, spelling}] ->
        [{:relationship_target, relationships, spelling}]

      _ ->
        field_cursor(path) ||
          case arguments do
            [field] -> if cursor_placeholder?(field), do: reference_field_cursor(path)
            _ -> nil
          end
    end
  end

  defp field_cursor({:call, name, [field]}) when name in ["ref", "atomic_ref"] do
    if cursor_placeholder?(field) do
      [if(name == "ref", do: :reference_field, else: :atomic_reference_field)]
    end
  end

  defp field_cursor({:call, "upsert_conflict", [field]}) do
    if cursor_placeholder?(field), do: [:upsert_conflict_field]
  end

  defp field_cursor({:call, name, [expr]}) when name in ["parent", "source", "parent_expr"],
    do: scoped_cursor(expr, :parent)

  defp field_cursor({:call, "exists", [target | expressions]}) do
    aggregate_target_cursor(target) ||
      case expression_target(target) do
        nil -> nil
        target -> scoped_cursor(expressions, {:enter, target})
      end
  end

  @inline_aggregates ["custom_aggregate" | @declared_aggregates -- ["exists", "custom"]]

  defp field_cursor({:call, name, [target | options]}) when name in @inline_aggregates,
    do: aggregate_target_cursor(target) || aggregate_call_cursor(name, target, options)

  defp field_cursor({:call, "call", [{kind, name} = target | arguments]})
       when kind in [:symbol, :quoted_call_target] do
    if name == @completion_marker do
      [:query_calculations]
    else
      {relationships, name} = explicit_expression_path(target)

      case {relationships, name} do
        {[], helper} when helper in ["parent", "source", "parent_expr"] ->
          field_cursor({:call, helper, arguments})

        {path, helper} when helper in ["exists" | @inline_aggregates] ->
          field_cursor({:call, Enum.join(path ++ [helper], "."), arguments})

        _ ->
          fallback =
            calculation_call_cursor(name, relationships, arguments) || field_cursor(arguments)

          expression_argument_cursor(name, relationships, arguments, fallback) || fallback
      end
    end
  end

  defp field_cursor({:call, "call", [target | _]}) do
    if cursor_placeholder?(target), do: [:query_calculations]
  end

  defp field_cursor({:call, name, [target | arguments]}) do
    case call_path(name) do
      {at_path, "exists"} ->
        case aggregate_target_cursor(target) do
          [{:aggregate_target, path, spelling}] ->
            at_path ++ [{:relationship_target, path, spelling}]

          nil ->
            case expression_target(target) do
              {:path, path} -> scoped_cursor(arguments, {:enter, {:path, at_path ++ path}})
              _ -> nil
            end
        end

      {at_path, aggregate} when aggregate in @inline_aggregates ->
        case aggregate_target_cursor(target) do
          [{:aggregate_target, path, spelling}] ->
            at_path ++ [{:relationship_target, path, spelling}]

          nil ->
            if segments = aggregate_call_cursor(aggregate, target, arguments),
              do: [{:enter, {:path, at_path}} | segments]
        end

      _ ->
        ordinary_call_cursor(name, [target | arguments])
    end
  end

  defp field_cursor({:call, _name, []}), do: nil

  defp field_cursor(values) when is_list(values), do: Enum.find_value(values, &field_cursor/1)

  defp field_cursor(value) when is_tuple(value), do: value |> Tuple.to_list() |> field_cursor()

  defp field_cursor(_), do: nil

  defp comparison_cursor(reference, {spelling, selected}) do
    if path = expression_reference_path(reference),
      do: [{:comparison_values, path, spelling, selected}]
  end

  defp comparison_cursor(_reference, nil), do: nil

  @doc false
  def expression_reference_path({:reference, [first | _] = path})
      when first not in ["actor", "arg", "context", @completion_marker],
      do: path

  def expression_reference_path({:call, name, [{:symbol, field}]})
      when name in ["ref", "atomic_ref"] and field != @completion_marker,
      do: [field]

  def expression_reference_path({:call, "ref", [{:list, _} = path, {:symbol, field}]})
      when field != @completion_marker do
    case expression_target(path) do
      {:path, path} -> path ++ [field]
      _ -> nil
    end
  end

  def expression_reference_path({:call, name, [value]})
      when name in ["parent", "source", "parent_expr"] do
    if path = expression_reference_path(value), do: [:parent | path]
  end

  def expression_reference_path(_), do: nil

  defp comparison_literal(value) do
    case expression_argument_path(value) do
      [] -> {:bare, []}
      :symbol -> {:symbol, []}
      nil when value == @completion_marker -> {:bare, []}
      _ -> nil
    end
  end

  defp membership_cursor({:list, entries}), do: membership_cursor(entries)

  defp membership_cursor(entries) when is_list(entries) do
    case Enum.find_value(entries, &comparison_literal/1) do
      {spelling, []} -> {spelling, Enum.reject(entries, &cursor_placeholder?/1)}
      nil -> nil
    end
  end

  defp membership_cursor(_value), do: nil

  defp reference_field_cursor({:list, []}), do: [:reference_field]

  defp reference_field_cursor(path) do
    case expression_target(path) do
      {:path, _} = target -> [{:enter, target}, :reference_field]
      _ -> nil
    end
  end

  defp inline_aggregate_implementation_cursor("custom_aggregate", options) do
    Enum.find_value(options, fn
      {:option, key, value} ->
        if option_key(key) == "implementation" do
          value =
            case value do
              {:inline_aggregate_implementation, call, _token} -> call
              value -> value
            end

          if cursor = behavior_cursor(value, :custom_aggregate), do: [cursor]
        end

      _ ->
        nil
    end)
  end

  defp inline_aggregate_implementation_cursor(_name, _options), do: nil

  defp aggregate_call_cursor(name, target, [{:list, options}]),
    do: aggregate_call_cursor(name, target, options)

  defp aggregate_call_cursor(name, target, options) do
    if expression_target(target) && Enum.any?(options, &cursor_placeholder?/1) do
      [{:aggregate_options, name, named_option_keys(options)}]
    else
      aggregate_value_cursor(target, options) ||
        inline_aggregate_implementation_cursor(name, options)
    end
  end

  defp aggregate_value_cursor(target, options) do
    Enum.find_value(options, &aggregate_join_filters_cursor/1) ||
      with scope when not is_nil(scope) <- expression_target(target),
           segments when is_list(segments) <- Enum.find_value(options, &aggregate_option_cursor/1) do
        [{:enter, scope} | segments]
      else
        _ -> nil
      end
  end

  defp aggregate_join_filters_cursor({:option, "join_filters", {:map, filters}}) do
    Enum.find_value(filters, fn
      {kind, path, filter} when kind in [:entry, :map_entry] ->
        aggregate_join_filter_cursor(path, filter)

      {:option, key, filter} ->
        aggregate_join_filter_cursor({:symbol, option_key(key)}, filter)
    end)
  end

  defp aggregate_join_filters_cursor(_), do: nil

  defp aggregate_join_filter_cursor(path, filter) do
    with {:path, relationships} <- expression_target(path),
         segments when is_list(segments) <- aggregate_option_cursor({:option, "filter", filter}) do
      # Enter each join so parent expressions see the preceding resource.
      Enum.map(relationships, &{:enter, {:path, [&1]}}) ++ segments
    else
      _ -> nil
    end
  end

  defp aggregate_option_cursor(
         {:option, "implementation", {:inline_aggregate_implementation, call, _tokens}}
       ),
       do: expression_completion(call)

  defp aggregate_option_cursor({:option, "implementation", value}),
    do: expression_completion(value)

  defp aggregate_option_cursor({:option, "expr", expression}), do: field_cursor(expression)
  defp aggregate_option_cursor({:option, "expr_type", type}), do: sort_type_cursor(type)

  defp aggregate_option_cursor({:option, "filter", filter}) do
    case filter_cursor(filter) do
      nil -> field_cursor(filter)
      segment -> [segment]
    end
  end

  defp aggregate_option_cursor({:option, "filter_input", value}), do: filter_input_cursor(value)

  defp aggregate_option_cursor({:option, "query", {:list, options}}),
    do: aggregate_option_cursor({:option, "query", options})

  defp aggregate_option_cursor({:option, "query", options}) when is_list(options) do
    if Enum.any?(options, &cursor_placeholder?/1),
      do: [{:query_build_options, named_option_keys(options)}],
      else: Enum.find_value(options, &aggregate_option_cursor/1)
  end

  defp aggregate_option_cursor({:option, key, value}) when key in @sort_options,
    do: sort_completion_segments(value, key) || field_cursor(value)

  defp aggregate_option_cursor({:option, "query", value}),
    do: expression_completion(value) || field_cursor(value)

  defp aggregate_option_cursor({:option, "field", value}) do
    if cursor_placeholder?(value), do: [:aggregate_field]
  end

  defp aggregate_option_cursor({:option, "read_action", value}) do
    if cursor_placeholder?(value), do: [:aggregate_read_action]
  end

  defp aggregate_option_cursor({:option, key, value})
       when key in [
              "uniq?",
              "include_nil?",
              "filterable?",
              "sortable?",
              "sensitive?",
              "authorize?"
            ] do
    if cursor_placeholder?(value), do: [{:aggregate_values, ["false", "true"]}]
  end

  defp aggregate_option_cursor({:option, "multitenancy", value}) do
    if cursor_placeholder?(value), do: [{:aggregate_values, [":bypass"]}]
  end

  defp aggregate_option_cursor({:option, key, value}) do
    case option_key(key) do
      key when key in @query_selections -> query_fields_cursor(value, :selection)
      key when key in ["load", "strict_load"] -> query_load_cursor(value, :load)
      _ -> nil
    end
  end

  defp aggregate_option_cursor(_), do: nil

  defp aggregate_target_cursor({:reference, parts}), do: aggregate_path_cursor(parts, :bare)

  defp aggregate_target_cursor({:symbol, path}), do: aggregate_path_cursor([path], :symbol)

  defp aggregate_target_cursor(path) when is_binary(path),
    do: aggregate_path_cursor(String.split(path, "."), :bare)

  defp aggregate_target_cursor({:list, values}), do: aggregate_target_cursor(values)

  defp aggregate_target_cursor(values) when is_list(values) do
    with {cursor, prefix} <- List.pop_at(values, -1),
         true <- cursor_placeholder?(cursor) do
      case prefix do
        [] ->
          [{:aggregate_target, [], :list}]

        [_ | _] ->
          case expression_target(prefix) do
            {:path, path} -> [{:aggregate_target, path, :list}]
            _ -> nil
          end
      end
    else
      _ -> nil
    end
  end

  defp aggregate_target_cursor(_), do: nil

  defp aggregate_path_cursor(parts, spelling) do
    case List.pop_at(parts, -1) do
      {@completion_marker, path} -> [{:aggregate_target, path, spelling}]
      _ -> nil
    end
  end

  defp sort_type_cursor({:tuple, [type | _]} = specifier) do
    cast_type_cursor(specifier) || cast_type_cursor(type)
  end

  defp sort_type_cursor(type), do: cast_type_cursor(type)

  defp cast_type_cursor({:tuple, [array, element]})
       when array in [{:symbol, "array"}, {:reference, ["array"]}],
       do: cast_type_cursor(element)

  defp cast_type_cursor(value) do
    if cursor_placeholder?(value), do: [:cast_type]
  end

  @doc false
  def cursor_placeholder?(value),
    do:
      value in [
        @completion_marker,
        {:reference, [@completion_marker]},
        {:symbol, @completion_marker}
      ]

  defp named_option_keys(options) do
    for {:option, key, _} <- options, do: option_key(key)
  end

  defp option_key({kind, key}) when kind in [:symbol, :string], do: key
  defp option_key(key), do: key

  defp scoped_cursor(expression, scope) do
    case field_cursor(expression) do
      nil -> nil
      path -> [scope | path]
    end
  end

  defp ordinary_call_cursor(name, arguments) do
    if name not in [
         "actor",
         "arg",
         "context",
         "ref",
         "atomic_ref",
         "tenant",
         "combinations",
         "exists",
         "parent",
         "source",
         "parent_expr"
       ] do
      {relationships, name} = call_path(name)

      fallback =
        calculation_call_cursor(name, relationships, arguments) || field_cursor(arguments)

      expression_argument_cursor(name, relationships, arguments, fallback) || fallback
    end
  end

  defp expression_argument_cursor(name, relationships, arguments, fallback) do
    {positional, options} = Enum.split_while(arguments, &(not match?({:option, _, _}, &1)))
    arguments = if options == [], do: positional, else: positional ++ [{:list, options}]

    arguments
    |> Enum.with_index()
    |> Enum.find_value(fn {argument, index} ->
      case expression_argument_path(argument) do
        nil -> nil
        path -> [{:expression_argument, name, relationships, index, arguments, path, fallback}]
      end
    end)
  end

  defp expression_argument_path({:list, entries}) do
    Enum.find_value(entries, fn
      {:option, key, value} ->
        case expression_argument_path(value) do
          {:argument, _} = target -> {:keyword_value, option_key(key), target}
          {:field_reference, _, _} = target -> {:keyword_value, option_key(key), target}
          path when path == :symbol or is_list(path) -> {:keyword_value, option_key(key), path}
          _ -> nil
        end

      entry ->
        if cursor_placeholder?(entry), do: {:keyword_options, named_option_keys(entries)}
    end)
  end

  defp expression_argument_path({:symbol, @completion_marker}), do: :symbol

  defp expression_argument_path({:reference, ["arg", @completion_marker]}),
    do: {:argument, :dot}

  defp expression_argument_path({:call, "arg", [_]} = argument) do
    case field_cursor(argument) do
      [{:argument, _} = target] -> target
      _ -> nil
    end
  end

  defp expression_argument_path({:call, name, _} = argument)
       when name in ["ref", "atomic_ref"] do
    case field_cursor(argument) do
      [_ | _] = path ->
        case List.pop_at(path, -1) do
          {purpose, scope} when purpose in [:reference_field, :atomic_reference_field] ->
            {:field_reference, purpose, scope}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp expression_argument_path({:reference, _} = argument) do
    with path when is_list(path) <- field_cursor(argument),
         true <- Enum.all?(path, &is_binary/1) do
      path
    else
      _ -> nil
    end
  end

  defp expression_argument_path({:call, name, [value]})
       when name in ["parent", "source", "parent_expr"] do
    case expression_argument_path(value) do
      {:argument, _} = target -> target
      {:field_reference, purpose, scope} -> {:field_reference, purpose, [:parent | scope]}
      path when is_list(path) -> [:parent | path]
      _ -> nil
    end
  end

  defp expression_argument_path(_argument), do: nil

  defp call_path(name) do
    {path, [name]} = name |> String.split(".") |> Enum.split(-1)
    {path, name}
  end

  defp calculation_call_cursor(name, relationships, [{:list, entries}]),
    do: calculation_call_cursor(name, relationships, entries)

  defp calculation_call_cursor(name, relationships, arguments) do
    if Enum.any?(arguments, &cursor_placeholder?/1) and
         Enum.all?(arguments, &(cursor_placeholder?(&1) or match?({:option, _, _}, &1))) do
      [{:calculation_call_inputs, name, relationships, selected_query_keys(arguments)}]
    end
  end

  def expression_target({:reference, [<<initial, _::binary>> | _] = path})
      when initial in ?A..?Z,
      do: {:module, Enum.join(path, ".")}

  def expression_target({:reference, [_ | _] = path}), do: {:path, path}
  def expression_target({:symbol, name}), do: {:path, [name]}
  def expression_target({:list, values}), do: expression_target(values)

  def expression_target({:literal, [_ | _] = values}) do
    if Enum.all?(values, &is_atom/1), do: {:path, Enum.map(values, &Atom.to_string/1)}
  end

  def expression_target([_ | _] = values) do
    Enum.reduce_while(values, [], fn
      {:reference, path}, names -> {:cont, Enum.reverse(path, names)}
      {:symbol, name}, names -> {:cont, [name | names]}
      name, names when is_binary(name) -> {:cont, [name | names]}
      _, _names -> {:halt, nil}
    end)
    |> case do
      nil -> nil
      names -> {:path, Enum.reverse(names)}
    end
  end

  def expression_target(<<initial, _::binary>> = name) when initial in ?A..?Z,
    do: {:module, name}

  def expression_target(name) when is_binary(name), do: {:path, String.split(name, ".")}
  def expression_target(_), do: nil

  @doc false
  def binding_completion({:call, "implementation", [{:reference, [@completion_marker]} | _]}),
    do: {:binding, :bare}

  def binding_completion({:call, "implementation", [{kind, @completion_marker} | _]})
      when kind in [:literal, :symbol],
      do: {:binding, :quoted}

  def binding_completion({:call, name, [{:call, "implementation", _} = binding | arguments]})
      when name in ["lazy", "fragment"] do
    case binding_completion(binding) do
      {:binding, spelling} ->
        kind = if name == "lazy", do: :lazy, else: :fragment
        {:expression_binding, kind, spelling}

      nil ->
        binding_completion(arguments)
    end
  end

  def binding_completion(values) when is_list(values),
    do: Enum.find_value(values, &binding_completion/1)

  def binding_completion(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> binding_completion()

  def binding_completion(_), do: nil

  @closers %{"(" => ")", "[" => "]", "{" => "}", "do" => "end"}
  defp completion_closers([], stack), do: {:ok, stack}

  defp completion_closers([{word, _}, {":", _} | rest], stack) when word in ["do", "end"],
    do: completion_closers(rest, stack)

  defp completion_closers([{word, _} | rest], stack) when is_map_key(@closers, word),
    do: completion_closers(rest, [Map.fetch!(@closers, word) | stack])

  defp completion_closers([{closer, _} | rest], [closer | stack]),
    do: completion_closers(rest, stack)

  defp completion_closers([{closer, _} | _], _stack) when closer in [")", "]", "}", "end"],
    do: :invalid

  defp completion_closers([_ | rest], stack), do: completion_closers(rest, stack)

  def project_declarations(sources),
    do: Enum.flat_map(sources, fn source -> source |> tokens() |> type_inventory() end)

  def declaration_at(nodes, %Node{name: name, line: line, column: column} = position) do
    Enum.find_value(List.wrap(nodes), fn
      %Node{name: ^name, line: ^line, column: ^column} = declaration -> declaration
      %Node{children: children} -> declaration_at(children, position)
    end)
  end

  def diagnostic_module_names(source) do
    tokens = tokens(source)

    headings =
      for [{kind, {line, column}}, {name, _} | _] <- root_starts(tokens), module_name?(name) do
        %Node{name: kind, arguments: [name], line: line, column: column}
      end

    declarations = diagnostic_declarations(tokens, headings)

    names =
      for %Node{name: kind, arguments: [name | _]} <- declarations,
          kind in @root_declarations,
          module_name?(name),
          do: name

    Enum.map(names ++ Map.keys(Signals.generated_type_owners(declarations)), &Module.concat([&1]))
  end

  defp diagnostic_declarations(tokens, headings) do
    {nodes, _errors} = recover_declarations(tokens, "diagnostics.spark", [], [])

    (nodes ++ headings)
    |> Enum.uniq_by(&{&1.line, &1.column})
    |> Enum.sort_by(&{&1.line, &1.column})
    |> resolve_declarations(tokens, :editor)
  rescue
    # This inventory only protects the partial native compile. The original
    # parse has already reported source errors with the real file location.
    _ in [Error, CompileError] -> headings
  end

  def resource_fragments(%Node{children: children}) when is_list(children),
    do: List.wrap(resource_options(children, %{})["fragments"])

  def resource_fragments(_), do: []

  def project_names(sources, groups) do
    token_lists = Enum.map(sources, &tokens/1)
    inventories = Enum.map(token_lists, &type_inventory/1)
    declarations = List.flatten(inventories)
    source_inventories = Enum.zip(token_lists, inventories)

    Map.new(groups, fn group ->
      {group, project_names(group, declarations, source_inventories)}
    end)
  end

  defp project_names(:domain, declarations, _token_lists) do
    declared = declared_modules(declarations, "domain")

    referenced =
      for %Node{name: "resource", children: children} <- declarations,
          is_list(children),
          name = resource_options(children, %{})["domain"],
          is_binary(name) and module_name?(name),
          do: name

    declared ++ referenced
  end

  defp project_names(:resource, declarations, _token_lists),
    do: declared_modules(declarations, "resource")

  defp project_names(:reactor, declarations, _token_lists),
    do: declared_modules(declarations, "reactor")

  defp project_names(:type, declarations, source_inventories) do
    names =
      Enum.flat_map(source_inventories, fn {tokens, nodes} ->
        resolved =
          for %Node{name: kind, arguments: [module | _], line: line, column: column} <- nodes,
              kind in ["enum", "new_type", "typed_struct"],
              module_name?(module),
              into: %{},
              do: {{line, column}, module}

        type_names(tokens, resolved, [])
      end)

    fragments =
      for %Node{name: "fragment", arguments: [name, "for", "resource"], children: children} <-
            declarations,
          is_binary(name) and module_name?(name) and is_list(children),
          into: %{},
          do: {name, resource_options(children, %{})}

    embedded =
      for %Node{name: "resource", arguments: [name], children: children} <- declarations,
          is_binary(name) and module_name?(name) and is_list(children),
          embeds_type?(resource_options(children, %{}), fragments, MapSet.new()),
          do: name

    names ++ embedded ++ Map.keys(Signals.generated_type_owners(declarations))
  end

  defp declared_modules(declarations, kind) do
    for %Node{name: ^kind, arguments: [name], children: children} <- declarations,
        is_binary(name) and module_name?(name) and is_list(children),
        do: name
  end

  defp type_names(
         [{kind, {line, _}} = heading, {"(", _}, {name, {line, _}} = module | rest],
         resolved,
         names
       )
       when kind in ["enum", "new_type"] and is_binary(name),
       do: type_names([heading, module | rest], resolved, names)

  defp type_names(
         [{kind, {line, _} = position}, {name, {line, _}} | rest],
         resolved,
         names
       )
       when kind in ["enum", "new_type", "typed_struct"] and is_binary(name) do
    names =
      if module_name?(name) and root_heading?(kind, rest),
        do: [Map.get(resolved, position, name) | names],
        else: names

    type_names(rest, resolved, names)
  end

  defp type_names([_ | rest], resolved, names), do: type_names(rest, resolved, names)
  defp type_names([], _resolved, names), do: names

  defp type_inventory(tokens) do
    case parse_type_inventory(tokens) do
      {:ok, nodes} -> nodes
      :invalid -> recover_type_inventory(tokens)
    end
  end

  defp recover_type_inventory(tokens) do
    {_, nodes} =
      tokens
      |> root_starts()
      |> Enum.reduce({nil, []}, fn [{kind, {line, _}} | _] = tail, {next_line, nodes} ->
        nodes =
          if kind in [
               "resource",
               "domain",
               "fragment",
               "new_type",
               "enum",
               "typed_struct",
               "signals"
             ] do
            declaration =
              if next_line do
                Enum.take_while(tail, fn {_, {token_line, _}} -> token_line < next_line end)
              else
                tail
              end

            case parse_type_inventory(declaration) do
              {:ok, captured} -> captured ++ nodes
              :invalid -> nodes
            end
          else
            nodes
          end

        {line, nodes}
      end)

    nodes
  end

  defp parse_type_inventory(tokens) do
    {nodes, []} = declarations(tokens, "completion.spark", nil, [])
    {:ok, resolve_declarations(nodes, tokens, :editor)}
  rescue
    Error -> :invalid
  end

  defp resolve_declarations(nodes, tokens, mode) do
    nodes = nodes |> Aliases.resolve(mode) |> resolve_local_modules()

    if Enum.any?(tokens, &match?({"@", _}, &1)), do: Constants.resolve(nodes, mode), else: nodes
  end

  # Resolve relative modules before compiling or indexing fields. Keep the
  # declaration's own name absolute, and give each fragment its own scope.
  defp resolve_local_modules(nodes) do
    Enum.map(nodes, fn
      %Node{name: kind, arguments: [name | _]} = node
      when kind in @root_declarations and is_binary(name) ->
        resolve_local_module(node, name)

      node ->
        node
    end)
  end

  defp resolve_local_module(%Node{arguments: arguments, children: children} = node, module),
    do: %{
      node
      | arguments: resolve_local_module(arguments, module),
        lexical_module: module,
        children: resolve_local_module(children, module),
        expression_argument_calls:
          resolve_local_argument_scopes(node.expression_argument_calls, module)
    }

  defp resolve_local_module({:local_module, relative_name}, module),
    do: module <> "." <> relative_name

  defp resolve_local_module({:local_module_reference, relative_name}, module),
    do: {:reference, String.split(module <> "." <> relative_name, ".")}

  defp resolve_local_module({:literal, _} = literal, _module), do: literal

  defp resolve_local_module(values, module) when is_list(values),
    do: Enum.map(values, &resolve_local_module(&1, module))

  defp resolve_local_module(value, module) when is_tuple(value),
    do: value |> Tuple.to_list() |> resolve_local_module(module) |> List.to_tuple()

  defp resolve_local_module(value, _module), do: value

  defp resolve_local_argument_scopes(calls, module) do
    Enum.map(calls, fn {scopes, call} ->
      scopes =
        Enum.map(scopes, fn
          {:local_module_reference, suffix} -> {:module, module <> "." <> suffix}
          scope -> scope
        end)

      {scopes, call}
    end)
  end

  def local_module_suffix("__MODULE__." <> suffix) do
    if module_name?(suffix), do: suffix
  end

  def local_module_suffix(_name), do: nil

  def constant_reference!([{name, _} | rest], file, position, kind) do
    if Identifier.field?(name),
      do:
        {{:constant_reference, String.normalize(name, :nfc), {"@" <> name, position}, kind}, rest},
      else: error!(file, {"@", position}, "expected a module attribute name")
  end

  def constant_reference!([], file, position, _kind),
    do: error!(file, {"@", position}, "expected a module attribute name")

  def reject_capture!(file, position) do
    error!(
      file,
      {"&", position},
      "reference a named host function with implementation(name)"
    )
  end

  def module_name?(name) when is_binary(name),
    do: Regex.match?(~r/\A[A-Z][A-Za-z_0-9]*(?:\.[A-Z][A-Za-z_0-9]*)*\z/, name)

  def module_name?(_), do: false

  defp resource_options(children, options) do
    Enum.reduce(children, options, fn
      %Node{name: "storage", arguments: [value]}, options ->
        Map.put(options, "data_layer", value)

      %Node{name: "domain", arguments: [value | _]}, options ->
        Map.put(options, "domain", value)

      %Node{name: "use_options", arguments: inline, children: block}, options ->
        Enum.reduce(inline ++ List.wrap(block), options, &resource_option/2)

      %Node{name: "dsl", children: children}, options when is_list(children) ->
        resource_options(children, options)

      _, options ->
        options
    end)
  end

  defp resource_option({:option, {kind, key}, value}, options) when kind in [:string, :symbol],
    do: resource_option({:option, key, value}, options)

  defp resource_option({:option, "fragments", value}, options) do
    fragments = List.wrap(value)
    Map.update(options, "fragments", fragments, &Enum.uniq(&1 ++ fragments))
  end

  defp resource_option({:option, key, value}, options) when key in ["data_layer", "domain"],
    do: Map.put(options, key, value)

  defp resource_option(%Node{name: name, arguments: [value]}, options),
    do: resource_option({:option, name, value}, options)

  defp resource_option(_, options), do: options

  defp embeds_type?(%{"data_layer" => value}, _fragments, _visited),
    do: value in ["embedded", {:symbol, "embedded"}]

  defp embeds_type?(options, fragments, visited) do
    options
    |> Map.get("fragments")
    |> List.wrap()
    |> Enum.any?(fn name ->
      with false <- MapSet.member?(visited, name),
           {:ok, options} <- Map.fetch(fragments, name) do
        embeds_type?(options, fragments, MapSet.put(visited, name))
      else
        _ -> false
      end
    end)
  end

  def expression_tokens(source, position), do: tokens(source, position)

  defp tokens(source, position \\ {1, 0}), do: elem(lex(source, position, nil), 0)

  defp lex(source, position, paths) do
    {tokens, _position} =
      @token |> Regex.scan(source, capture: :first) |> Enum.flat_map_reduce(position, &tokenize/2)

    continue_paths(tokens, paths, [])
  end

  defp tokenize([text], {line, _} = position) when text in ["\r\n", "\n", "\r"],
    do: {[{:end_line, position}], {line + 1, 0}}

  defp tokenize([~s|f"| <> _ = text], position),
    do: {[{text, position}], advance(text, position)}

  defp tokenize([<<delimiter, _::binary>> = text], position) when delimiter in [?", ?'],
    do: {[{text, position}], advance(text, position)}

  defp tokenize([<<"~", kind, _::binary>> = text], position) when Literal.is_static_sigil(kind),
    do: {[{text, position}], advance(text, position)}

  defp tokenize([<<":", delimiter, _::binary>> = text], position)
       when delimiter in [?", ?'],
       do: {[{text, position}], advance(text, position)}

  defp tokenize(["?" <> _ = text], position),
    do: {[{text, position}], advance(text, position)}

  defp tokenize([text], {line, column} = position) do
    tokens = if ignored?(text), do: [], else: [{text, position}]
    {tokens, {line, column + utf16_length(text)}}
  end

  defp advance(text, {line, column}) do
    parts = Regex.split(@newline, text)
    next_line = line + length(parts) - 1
    next_column = utf16_length(List.last(parts))
    next_column = if next_line == line, do: column + next_column, else: next_column
    {next_line, next_column}
  end

  def adjacent?({text, {line, column}}, {_, {line, following_column}}),
    do: column + utf16_length(text) == following_column

  def adjacent?(_, _), do: false

  @doc false
  def utf16_length(text) do
    for <<codepoint::utf8 <- text>>, reduce: 0 do
      length -> length + if(codepoint > 0xFFFF, do: 2, else: 1)
    end
  end

  defp continue_paths([{prefix, position} = token, {:end_line, _} | _] = tokens, paths, acc)
       when is_binary(prefix) do
    [_ | rest] = tokens

    with true <- Regex.match?(@continued_path, prefix),
         [{suffix, _} = part | remaining] when is_binary(suffix) <- skip_lines(rest),
         true <- Regex.match?(@word, suffix) do
      paths = if paths, do: Map.update(paths, position, [part, token], &[part | &1])
      continue_paths([{prefix <> suffix, position} | remaining], paths, acc)
    else
      _ -> continue_paths(rest, paths, [token | acc])
    end
  end

  defp continue_paths([token | rest], paths, acc), do: continue_paths(rest, paths, [token | acc])
  defp continue_paths([], paths, acc), do: {Enum.reverse(acc), paths}

  defp record_continued_paths(nodes, paths) when map_size(paths) == 0, do: nodes

  defp record_continued_paths(nodes, paths) do
    Enum.map(nodes, fn node ->
      %{
        node
        | expression_call_tokens: locate_continued_tokens(node.expression_call_tokens, paths),
          expression_reference_tokens:
            locate_continued_tokens(node.expression_reference_tokens, paths),
          expression_input_tokens:
            Enum.map(node.expression_input_tokens, fn {name, token, keys} ->
              [token] = locate_continued_tokens([token], paths)
              {name, token, keys}
            end),
          children: node.children && record_continued_paths(node.children, paths)
      }
    end)
  end

  defp locate_continued_tokens(tokens, paths) do
    Enum.map(tokens, fn {name, position} = token ->
      case Map.fetch(paths, position) do
        {:ok, parts} -> {name, position, Enum.reverse(parts)}
        :error -> token
      end
    end)
  end

  def number(value) when is_binary(value) do
    if Regex.match?(@number, value),
      do: parse_number(String.replace(value, "_", "")),
      else: :error
  end

  @radices %{"b" => 2, "o" => 8, "x" => 16}

  defp parse_number("-" <> magnitude) do
    with {:ok, number} <- parse_number(magnitude), do: {:ok, -number}
  end

  defp parse_number(<<"0", prefix::binary-size(1), digits::binary>>)
       when is_map_key(@radices, prefix),
       do: {:ok, String.to_integer(digits, Map.fetch!(@radices, prefix))}

  defp parse_number(value) do
    case Integer.parse(value) do
      {number, ""} ->
        {:ok, number}

      _ ->
        case Float.parse(value) do
          {number, ""} -> {:ok, number}
          _ -> :error
        end
    end
  end

  def string!(~s|"""| <> content = token, file, position) do
    cond do
      not String.ends_with?(content, ~s|"""|) ->
        error!(file, {~s|"""|, position}, "unclosed multiline string")

      Regex.match?(~r/\A[ \t]*(?:\r\n|\n)/, content) ->
        Literal.string_heredoc!(token, file, position)

      true ->
        binary_part(content, 0, byte_size(content) - 3)
    end
  end

  def string!(token, file, position), do: Literal.quoted_text!(token, file, position)

  def quoted_key!(token, file, position) do
    name = string!(token, file, position)

    if String.valid?(name),
      do: {:string, name},
      else: error!(file, {token, position}, "quoted option keys require valid UTF-8")
  end

  def template_parts!(~s|f"| <> template, file, position),
    do: split_template!(template, file, advance(~s|f"|, position))

  def template_parts!(~s|"| <> template, file, position),
    do: split_template!(template, file, advance(~s|"|, position))

  defp split_template!(template, file, position) do
    content = binary_part(template, 0, byte_size(template) - 1)

    if parts = template_segments(content, position) do
      Enum.map(parts, fn
        {:text, text, position} -> {:text, string!(~s|"#{text}"|, file, position)}
        code -> code
      end)
    end
  end

  def heredoc_template_parts!(token, file, position) do
    with true <- String.contains?(token, ~S|#{|),
         [opening] <- Regex.run(~r/\A"""[ \t]*(?:\r\n|\n)/, token),
         true <- String.ends_with?(token, ~s|"""|),
         content =
           binary_part(token, byte_size(opening), byte_size(token) - byte_size(opening) - 3),
         parts when is_list(parts) <- template_segments(content, advance(opening, position)),
         [_ | _] = code <- Enum.filter(parts, &match?({:code, _, _}, &1)) do
      # Keep the original interpolation positions and let Elixir decode only the
      # surrounding text, using inert markers to preserve heredoc indentation.
      masked =
        Enum.map(parts, fn
          {:text, text, _} -> text
          {:code, _, _} -> ~S|#{0}|
        end)

      token = IO.iodata_to_binary([opening, masked, ~s|"""|])

      {decoded, []} =
        token
        |> Literal.string_heredoc!(file, position, :template)
        |> Enum.map_reduce(code, fn
          text, remaining when is_binary(text) -> {{:text, text}, remaining}
          _marker, [part | remaining] -> {part, remaining}
        end)

      decoded
    else
      _ -> nil
    end
  end

  defp template_segments(content, position) do
    {parts, ending} =
      @template_parts
      |> Regex.scan(content, capture: ["code", "text"])
      |> Enum.map_reduce(position, fn
        ["", text], position ->
          {{:text, text, position}, advance(text, position)}

        [code, ""], position ->
          inner = binary_part(code, 2, byte_size(code) - 3)
          {{:code, inner, advance(~S|#{|, position)}, advance(code, position)}
      end)

    if ending == advance(content, position), do: parts
  end

  def symbol!(":\"" <> _ = token, file, position),
    do: {:symbol, Literal.quoted_text!(token, file, position)}

  def symbol!(":'" <> _ = token, file, line) do
    <<":", key::binary>> = token
    quoted_symbol!(key, token, file, line)
  end

  def symbol!(":" <> name, _file, _line), do: {:symbol, String.normalize(name, :nfc)}

  defp quoted_symbol!(key, token, file, line) do
    {:literal, name} = Literal.static_sigil!("~s" <> key, file, line, token)
    {:symbol, name}
  end

  def symbol_key!("'" <> _ = token, file, line),
    do: quoted_symbol!(token, token, file, line)

  def symbol_key!(token, file, line) do
    {:symbol, name} = symbol = symbol!(token, file, line)
    if Identifier.name?(name), do: name, else: symbol
  end

  @doc false
  def block_keyword([{key, position} = token, {":", _} | rest], file, names)
      when is_binary(key) do
    name =
      case key do
        <<?", _::binary>> -> string!(key, file, position)
        "'" <> _ -> quoted_block_key!(key, file, position)
        ":" <> _ -> quoted_block_key!(key, file, position)
        _ -> key
      end

    if name in names, do: {name, token, rest}
  end

  def block_keyword(_tokens, _file, _names), do: nil

  defp quoted_block_key!(token, file, position) do
    case symbol_key!(token, file, position) do
      {:symbol, name} -> name
      name -> name
    end
  end

  @doc false
  def validate_bare_declaration!(%Node{name: name, file: file} = node) do
    cond do
      node.call_opener ->
        error!(file, node.call_opener, "write #{name} declarations without parentheses")

      match?({:keyword, _}, node.block_opener) ->
        {:keyword, opener} = node.block_opener
        error!(file, opener, "write #{name} blocks with 'do' and 'end'")

      match?({"{", _}, node.block_opener) ->
        error!(file, node.block_opener, "write #{name} blocks with 'do' and 'end'")

      true ->
        :ok
    end
  end

  def error!(file, {token, {line, column}}, description) when is_binary(token) do
    first_line = token |> String.split(@newline, parts: 2) |> hd()
    error!(file, {line, column, column + utf16_length(first_line)}, description)
  end

  def error!(file, {line, column, end_column}, description) do
    raise Error,
      file: file,
      line: line,
      column: column,
      end_column: end_column,
      description: description
  end

  def error!(file, {line, column}, description),
    do: error!(file, {line, column, column + 1}, description)

  def error!(file, line, description), do: error!(file, {line, nil, nil}, description)

  defp ignored?(text), do: String.starts_with?(text, ["#", " ", "\t"])

  defp declarations([{separator, _} | rest], file, block, nodes)
       when separator in [:end_line, ";"] do
    declarations(rest, file, block, nodes)
  end

  defp declarations([], _file, nil, nodes), do: {Enum.reverse(nodes), []}

  defp declarations([], file, {closer, opener}, _nodes) do
    error!(file, opener, "unclosed block; expected '#{closer}'")
  end

  defp declarations([{closer, _} | rest], _file, {closer, _}, nodes),
    do: {Enum.reverse(nodes), rest}

  defp declarations([{closer, _} = token | _], file, block, _nodes)
       when closer in ["end", "}"] do
    case block do
      nil -> error!(file, token, "unexpected '#{closer}'")
      {expected, _} -> error!(file, token, "expected '#{expected}', got '#{closer}'")
    end
  end

  defp declarations(tokens, file, block, nodes) do
    {node, rest} = declaration(tokens, file)
    declarations(rest, file, block, [node | nodes])
  end

  defp declaration([{"alias", {line, column}}, {prefix, position}, {"{", opening} | rest], file)
       when is_binary(prefix) do
    if not String.ends_with?(prefix, "."),
      do: error!(file, {prefix, position}, "expected a module prefix before the alias group")

    {members, rest} = values(rest, "}", file, opening)
    prefix = String.trim_trailing(prefix, ".")
    prefix = if suffix = local_module_suffix(prefix), do: {:local_module, suffix}, else: prefix

    {%Node{
       name: "alias",
       arguments: [{:alias_group, prefix, members}],
       file: file,
       line: line,
       column: column,
       end_column: column + 5
     }, rest}
  end

  defp declaration([{"@", {line, column} = position} | rest], file) do
    {{:constant_reference, name, _, :value}, tokens} =
      constant_reference!(rest, file, position, :value)

    {value, rest} = value(tokens, file)

    {%Node{
       name: "@",
       arguments: [name, value],
       file: file,
       line: line,
       column: column,
       end_column: column + 1 + utf16_length(name)
     }, rest}
  end

  defp declaration([{name, {line, column}} = token | tokens], file) do
    if !(is_binary(name) and name != "do" and Regex.match?(@word, name)),
      do: error!(file, token, "expected a declaration, got #{inspect(name)}")

    after_name = {line, column + utf16_length(name)}
    call_opener = if match?([{"(", ^after_name} | _], tokens), do: hd(tokens)

    {located_arguments, children, rest, block_opener} =
      declaration_arguments(tokens, file, after_name, name)

    unseparated_argument = unseparated_argument(tokens, located_arguments)

    trailing_keyword_locations =
      case List.last(located_arguments) do
        {{:located_keyword_list, entries}, _, _} -> option_locations(entries)
        _ -> []
      end

    {expression_calls, expression_references, expression_inputs, expression_argument_calls,
     sort_input_strings} =
      expression_tokens(located_arguments, tokens, children, rest, file)

    constraint_locations = constraint_locations(name, located_arguments, tokens, file)

    node = %Node{
      name: String.normalize(name, :nfc),
      arguments: Enum.map(located_arguments, &argument_value/1),
      children: children,
      file: file,
      line: line,
      column: column,
      end_column: column + utf16_length(name),
      call_opener: call_opener,
      block_opener: block_opener,
      unseparated_argument: unseparated_argument,
      argument_tokens:
        Enum.map(located_arguments, fn {_, token, position} -> {token, position} end),
      interface_argument_tokens: interface_argument_tokens(name, located_arguments, tokens),
      default_action_tokens: default_action_tokens(name, located_arguments, tokens, file),
      fragment_reference_tokens:
        fragment_reference_tokens(name, {line, column}, located_arguments, tokens, file),
      pipeline_reference_tokens: pipeline_reference_tokens(name, located_arguments, tokens),
      behavior_call_tokens: behavior_call_tokens(located_arguments, tokens),
      policy_action_type_tokens: action_helper_tokens(expression_calls, tokens, "action_type"),
      validation_action_tokens:
        expression_calls
        |> action_helper_tokens(tokens, "action_is")
        |> Map.values()
        |> List.flatten(),
      concat_argument_tokens:
        expression_calls
        |> action_helper_tokens(tokens, "concat")
        |> Map.values()
        |> List.flatten(),
      argument_reference_tokens: argument_reference_tokens(expression_calls, tokens, file),
      managed_relationship_tokens: managed_relationship_tokens(name, located_arguments, tokens),
      relationship_read_inputs: relationship_read_inputs(name, located_arguments, tokens, file),
      signal_mapping_tokens: signal_mapping_tokens(name, located_arguments, tokens, children),
      publication_tokens: publication_tokens(name, located_arguments, tokens, file),
      expression_call_tokens: expression_calls,
      expression_input_tokens: expression_inputs,
      expression_argument_calls: expression_argument_calls,
      sort_input_string_tokens: sort_input_strings,
      expression_reference_tokens: expression_references,
      aggregate_pagination_errors:
        aggregate_pagination_errors(name, located_arguments, expression_calls, tokens, file),
      reactor_reference_tokens:
        reactor_reference_tokens(name, located_arguments, expression_calls, tokens, file),
      option_locations: option_locations(located_arguments),
      pagination_option_ranges:
        pagination_option_ranges(name, located_arguments, children, tokens, file),
      constraint_locations: constraint_locations,
      constraint_value_ranges: constraint_value_ranges(tokens, constraint_locations),
      use_option_locations: use_option_locations(name, located_arguments, children, tokens, file),
      trailing_keyword_locations: trailing_keyword_locations
    }

    {node, rest}
  end

  defp unseparated_argument(tokens, [_first | arguments]),
    do: unseparated_argument(tokens, arguments, nil)

  defp unseparated_argument(_tokens, []), do: nil

  defp unseparated_argument(_, [], _previous), do: nil

  defp unseparated_argument([{:end_line, _} | rest], arguments, previous),
    do: unseparated_argument(rest, arguments, previous)

  defp unseparated_argument(
         [{text, position} = token | rest],
         [{_, _, position} | arguments],
         previous
       ) do
    if previous == ",", do: unseparated_argument(rest, arguments, text), else: token
  end

  defp unseparated_argument([{text, _} | rest], arguments, _previous),
    do: unseparated_argument(rest, arguments, text)

  defp unseparated_argument([], _arguments, _previous), do: nil

  defp argument_value({{:located_keyword_list, entries}, _, _}),
    do: Enum.map(entries, &elem(&1, 0))

  defp argument_value({value, _, _}), do: value

  defp option_locations(arguments) do
    for {{:option, name, _value}, token, {line, column}} <- arguments do
      {name, line, column, column + utf16_length(token)}
    end
  end

  # Keep ranges for nested schema keys without changing the value AST.
  defp constraint_locations(name, [{value, _, position}], tokens, file)
       when name in ["constraints", "default_options"] and
              (is_list(value) or (is_tuple(value) and elem(value, 0) == :located_keyword_list)),
       do:
         constraint_list_locations(at_position(tokens, position), file, nested_option_path(name))

  defp constraint_locations(name, arguments, tokens, file)
       when name in ["constraints", "default_options"],
       do: constraint_entry_locations(arguments, tokens, file, nested_option_path(name))

  defp constraint_locations("prepare", [{{:call, name, _}, _, position} | _], tokens, file) do
    with true <- name == "build" or String.ends_with?(name, ".build"),
         [_, {"(", _} | arguments] <- at_position(tokens, position) do
      for {key, {spelling, {line, column}}, _value} <- aggregate_keyword_entries(arguments, file) do
        {key, [{"build", nil}], line, column, column + utf16_length(spelling)}
      end
    else
      _ -> []
    end
  end

  defp constraint_locations(_name, arguments, tokens, file) do
    arguments
    |> Enum.flat_map(fn
      {{:located_keyword_list, entries}, _, _} -> entries
      entry -> [entry]
    end)
    |> Enum.flat_map(fn
      {{:option, key, value}, _, position}
      when is_list(value) ->
        key = option_key(key)

        if key in ["constraints", "default_options"],
          do: constraint_option_locations(tokens, position, file, nested_option_path(key)),
          else: []

      _ ->
        []
    end)
  end

  @doc false
  def locate_constraint_constants(%Node{name: name} = node, arguments) do
    locations =
      case {name, node.arguments, arguments} do
        {name, [original], [expanded]}
        when name in ["constraints", "default_options"] and
               (is_list(original) or elem(original, 0) == :constant_reference) ->
          constant_constraint_locations(original, expanded, nested_option_path(name), nil)

        {name, original, expanded} when name in ["constraints", "default_options"] ->
          constant_constraint_locations(original, expanded, nested_option_path(name), nil)

        {_, original, expanded} ->
          for {{:option, key, before}, {:option, _, after_expansion}} <-
                paired_option_values(original, expanded),
              key = option_key(key),
              key in ["constraints", "default_options"],
              location <-
                constant_constraint_locations(
                  before,
                  after_expansion,
                  nested_option_path(key),
                  nil
                ),
              do: location
      end

    ranges =
      Map.new(locations, fn {_, _, line, column, end_column} ->
        {{line, column}, {{line, column, end_column}, []}}
      end)

    %{
      node
      | constraint_locations: node.constraint_locations ++ locations,
        constraint_value_ranges: Map.merge(node.constraint_value_ranges, ranges)
    }
  end

  defp paired_option_values(original, expanded) do
    Enum.flat_map(Enum.zip(original, expanded), fn
      {before, after_expansion} when is_list(before) and is_list(after_expansion) ->
        Enum.zip(before, after_expansion)

      pair ->
        [pair]
    end)
  end

  defp constant_constraint_locations(
         {:constant_reference, _, {spelling, {line, column}}, _},
         expanded,
         path,
         nil
       ) do
    range = {line, column, column + utf16_length(spelling)}
    constant_constraint_locations(expanded, expanded, path, range)
  end

  defp constant_constraint_locations(original, expanded, path, range)
       when is_list(original) and is_list(expanded) do
    options = for {:option, key, value} <- expanded, do: {option_key(key), value}

    for {{:option, _, original}, {:option, key, value}} <- Enum.zip(original, expanded),
        key = option_key(key),
        location <-
          constant_constraint_location(key, path, range) ++
            constant_constraint_locations(
              original,
              value,
              [constraint_step(key, options) | path],
              range
            ),
        do: location
  end

  defp constant_constraint_locations(
         _original,
         {:map, entries},
         [{"private_arguments", _} | _] = path,
         {_, _, _} = range
       ) do
    for {kind, key, _} <- entries,
        kind in [:option, :map_entry],
        location <- constant_constraint_location(constraint_map_key(key), path, range),
        do: location
  end

  defp constant_constraint_locations(_original, _expanded, _path, _range), do: []

  defp constant_constraint_location(key, path, {line, column, end_column}),
    do: [{key, Enum.reverse(path), line, column, end_column}]

  defp constant_constraint_location(_key, _path, nil), do: []

  defp nested_option_path("constraints"), do: []
  defp nested_option_path("default_options"), do: [{"default_options", nil}]

  defp constraint_list_locations([{"[", opening} | rest], file, path) do
    {entries, _rest} = located_values(rest, "]", file, opening, [], nil)
    constraint_entry_locations(entries, rest, file, path)
  end

  defp constraint_list_locations(_tokens, _file, _path), do: []

  defp constraint_entry_locations(entries, tokens, file, path) do
    options = for {{:option, key, value}, _, _} <- entries, do: {option_key(key), value}

    Enum.flat_map(entries, fn
      {{:option, key, value}, token, {line, column} = position} ->
        key = option_key(key)
        location = {key, Enum.reverse(path), line, column, column + utf16_length(token)}

        if is_list(value) or (key == "private_arguments" and match?({:map, _}, value)) do
          child_path = [constraint_step(key, options) | path]
          [location | constraint_option_locations(tokens, position, file, child_path)]
        else
          [location]
        end

      _ ->
        []
    end)
  end

  defp constraint_option_locations(tokens, position, file, path) do
    case at_position(tokens, position) do
      [_, {":", _} | rest] -> nested_constraint_locations(skip_lines(rest), file, path)
      _ -> []
    end
  end

  defp nested_constraint_locations(
         [{"%", opening}, {"{", _} | tokens],
         file,
         [{"private_arguments", _} | _] = path
       ) do
    {entries, _rest} = located_values(tokens, "}", file, opening, [], nil)
    path = Enum.reverse(path)

    for {{kind, key, _}, token, {line, column}} <- entries,
        kind in [:option, :map_entry] do
      {name, spelling} =
        case key do
          {:constant_reference, _, {spelling, _}, _} -> {key, spelling}
          _ -> {constraint_map_key(key), token}
        end

      {name, path, line, column, column + utf16_length(spelling)}
    end
  end

  defp nested_constraint_locations(tokens, file, path),
    do: constraint_list_locations(tokens, file, path)

  @doc false
  def constraint_map_key({:string, name}), do: inspect(name)
  def constraint_map_key(key), do: filter_key_name(key)

  defp constraint_value_tokens(
         [{"@", _}, _, {"=>", _} | tokens],
         {:constant_reference, _, _, _},
         _path
       ),
       do: tokens

  defp constraint_value_tokens([_, {":", _} | tokens], _key, _path), do: tokens

  defp constraint_value_tokens([_, {"=>", _} | tokens], _key, path) do
    if match?({"private_arguments", _}, List.last(path)), do: tokens, else: []
  end

  defp constraint_value_tokens(_tokens, _key, _path), do: []

  defp constraint_value_ranges(tokens, locations) do
    for {key, path, line, column, _} <- locations,
        value = constraint_value_tokens(at_position(tokens, {line, column}), key, path),
        [start | _] = value <- [skip_lines(value)],
        into: %{} do
      members =
        case value do
          [{"[", _} | _] ->
            value
            |> first_argument_tokens()
            |> Enum.map(&constraint_token_range(&1, &1))

          _ ->
            []
        end

      {last, _} = scan_to_separator(value, [], ",", nil)
      {{line, column}, {constraint_token_range(start, last || start), members}}
    end
  end

  defp pagination_option_ranges("pagination", arguments, children, tokens, file) do
    inline =
      for {{:option, key, _}, _, position} <- arguments,
          [_, {":", _} | value] <- [at_position(tokens, position)] do
        key = option_key(key)
        {range, _} = option_value_location(skip_lines(value), key, file)
        {key, range}
      end

    block =
      for %Node{name: key, argument_tokens: [{_, start}], arguments: [_]} <- children || [] do
        {range, _} = option_value_location(at_position(tokens, start), key, file)
        {key, range}
      end

    Map.new(inline ++ block)
  end

  defp pagination_option_ranges(_name, _arguments, _children, _tokens, _file), do: %{}

  defp use_option_locations("use_options", arguments, children, tokens, file) do
    inline =
      for {{:option, key, _}, _, position} <- arguments,
          [_, {":", _} | value] <- [at_position(tokens, position)] do
        {position, option_value_location(skip_lines(value), option_key(key), file)}
      end

    block =
      for %Node{argument_tokens: [{_, start}], arguments: [_]} = option <- children || [] do
        {{option.line, option.column},
         option_value_location(at_position(tokens, start), option.name, file)}
      end

    Map.new(inline ++ block)
  end

  defp use_option_locations(_name, _arguments, _children, _tokens, _file), do: %{}

  defp option_value_location([first | _] = tokens, name, file) do
    {_, rest} = declaration_value(tokens, file, name, [])

    last =
      case rest do
        [{_, position} | _] -> tokens |> Enum.take_while(&(elem(&1, 1) < position)) |> List.last()
        [] -> List.last(tokens)
      end

    members =
      case tokens do
        [{"[", _} | _] ->
          Enum.map(first_argument_tokens(tokens), &constraint_token_range(&1, &1))

        _ ->
          []
      end

    {constraint_token_range(first, last || first), members}
  end

  defp constraint_token_range({_, {line, column}}, {last, {line, last_column}}),
    do: {line, column, last_column + utf16_length(last)}

  defp constraint_token_range({first, {line, column}}, _last),
    do: {line, column, column + utf16_length(first)}

  defp reactor_reference_tokens("wait_for", [{_, _, position} | _], _calls, tokens, file) do
    for token <- list_argument_tokens(at_position(tokens, position), file), do: {"result", token}
  end

  defp reactor_reference_tokens(_name, _arguments, calls, tokens, _file) do
    for {kind, position} <- calls,
        kind in ["input", "result", "element"],
        [_, {"(", _} | arguments] <- [at_position(tokens, position)],
        [{name, _} = token | _] <- [skip_lines(arguments)],
        is_binary(name) and (Identifier.path?(name) or String.starts_with?(name, ":")),
        do: {kind, token}
  end

  defp argument_reference_tokens(calls, tokens, file) do
    for {name, position} <- calls,
        name in ["arg", "Ash.Expr.arg", "Elixir.Ash.Expr.arg"],
        [_, {"(", _} | arguments] <- [at_position(tokens, position)],
        [{spelling, location} = token | rest] <- [skip_lines(arguments)],
        [{")", _} | _] <- [skip_lines(rest)],
        argument when is_binary(argument) <- [literal_argument_name(spelling, file, location)] do
      {argument, token}
    end
  end

  defp literal_argument_name(":" <> _ = spelling, file, location) do
    {:symbol, name} = symbol!(spelling, file, location)
    name
  end

  defp literal_argument_name(<<34, _::binary>> = spelling, file, location),
    do: string!(spelling, file, location)

  defp literal_argument_name(_, _file, _location), do: nil

  defp action_helper_tokens(calls, tokens, helper) do
    for {name, position} <- calls,
        name == helper or String.ends_with?(name, "." <> helper),
        [_, {"(", _} | arguments] <- [at_position(tokens, position)],
        into: %{} do
      {position, first_argument_tokens(skip_lines(arguments))}
    end
  end

  defp pipeline_reference_tokens("pipe_through", [{_, _, position} | _], tokens) do
    case at_position(tokens, position) do
      [{"[", _} | _] = list -> {:list, first_argument_tokens(list)}
      [_ | _] = value -> {:value, helper_argument_token(value)}
      [] -> nil
    end
  end

  defp pipeline_reference_tokens(_name, _arguments, _tokens), do: nil

  defp first_argument_tokens([{"[", _} | entries]) do
    entries
    |> Stream.unfold(fn entries ->
      case skip_lines(entries) do
        [] -> nil
        [{"]", _} | _] -> nil
        remaining -> {helper_argument_token(remaining), next_list_entry(remaining, [])}
      end
    end)
    |> Enum.to_list()
  end

  defp first_argument_tokens([_ | _] = tokens), do: [helper_argument_token(tokens)]
  defp first_argument_tokens([]), do: []

  defp helper_argument_token([{"@", position}, {name, _} | _]) when is_binary(name),
    do: {"@" <> name, position}

  defp helper_argument_token([token | _]), do: token

  defp at_position(tokens, position), do: Enum.drop_while(tokens, &(elem(&1, 1) != position))

  defp aggregate_pagination_errors(declaration, arguments, calls, tokens, file) do
    call_options =
      for {name, position} <- calls,
          kind = aggregate_call_kind(declaration, name),
          [_, {"(", _} | operands] <- [at_position(tokens, position)],
          options <- aggregate_options(kind, operands, file),
          do: options

    default_options = interface_aggregate_options(declaration, arguments, tokens, file)

    for options <- call_options ++ default_options,
        {"query", _, value} <- aggregate_keyword_entries(options, file),
        [{"[", _} | query] <- [skip_lines(value)],
        {key, {spelling, {line, column}}, value} <- aggregate_keyword_entries(query, file),
        key in ["limit", "offset"],
        {:ok, value} <- [static_pagination_value(skip_lines(value), file)],
        message = Ash.Query.Aggregate.pagination_error(String.to_existing_atom(key), value) do
      Error.exception(
        file: file,
        line: line,
        column: column,
        end_column: column + utf16_length(spelling),
        description: message
      )
    end
  end

  defp interface_aggregate_options("default_options", [{_, _, position}], tokens, file) do
    nested_query_aggregate_options(at_position(tokens, position), file)
  end

  defp interface_aggregate_options("define", arguments, tokens, file) do
    arguments
    |> Enum.flat_map(fn
      {{:located_keyword_list, entries}, _, _} -> entries
      entry -> [entry]
    end)
    |> Enum.flat_map(fn
      {{:option, key, _}, _, position} ->
        with "default_options" <- option_key(key),
             [_, {":", _} | value] <- at_position(tokens, position) do
          nested_query_aggregate_options(value, file)
        else
          _ -> []
        end

      _ ->
        []
    end)
  end

  defp interface_aggregate_options(_declaration, _arguments, _tokens, _file), do: []

  defp nested_query_aggregate_options(tokens, file) do
    for {"query", _, value} <- aggregate_keyword_entries(tokens, file),
        options <- query_aggregate_options(value, file),
        do: options
  end

  defp aggregate_call_kind("prepare", name)
       when name in [
              "build",
              "Ash.Resource.Preparation.Builtins.build",
              "Elixir.Ash.Resource.Preparation.Builtins.build"
            ],
       do: :preparation

  defp aggregate_call_kind(_declaration, name) do
    # exists/2 takes a filter directly, even when that filter has a :query key.
    if List.last(String.split(name, ".")) in ((@declared_aggregates -- ["exists"]) ++
                                                ["custom_aggregate"]),
       do: :expression
  end

  defp aggregate_options(:preparation, arguments, file),
    do: query_aggregate_options(arguments, file)

  defp aggregate_options(:expression, arguments, _file), do: [next_list_entry(arguments, [])]

  defp query_aggregate_options(tokens, file) do
    for {"aggregate", _, value} <- aggregate_keyword_entries(tokens, file),
        [{"{", _} | tuple] <- [skip_lines(value)],
        options when is_list(options) <- [Enum.at(keyword_entries(tuple), 3)],
        descendants = nested_query_aggregate_options(options, file),
        node <- [options | descendants],
        do: node
  end

  defp aggregate_keyword_entries(tokens, file) do
    decode_keyword_entries(keyword_entries(tokens), file)
  end

  defp decode_keyword_entries(entries, file) do
    for [{spelling, position} = token, {":", _} | value] <- entries,
        is_binary(spelling) do
      key =
        case spelling do
          "\"" <> _ ->
            option_key(quoted_key!(spelling, file, position))

          <<prefix, _::binary>> when prefix in [?', ?:] ->
            option_key(symbol_key!(spelling, file, position))

          _ ->
            spelling
        end

      {key, token, value}
    end
  end

  defp keyword_entries(tokens) do
    tokens =
      case skip_lines(tokens) do
        [{"[", _} | entries] -> entries
        entries -> entries
      end

    call_argument_entries(tokens)
  end

  defp static_pagination_value([_ | _] = tokens, file) do
    case value(tokens, file) do
      {{:literal, value}, _} -> {:ok, value}
      {{:symbol, _} = symbol, _} -> {:ok, symbol}
      {number, _} when is_binary(number) -> number(number)
      _ -> :error
    end
  rescue
    _ in Error -> :error
  end

  defp static_pagination_value([], _file), do: :error

  defp expression_tokens([], _tokens, _children, _rest, _file), do: {[], [], [], [], []}

  defp expression_tokens(_arguments, tokens, children, rest, file) do
    # Only scan the declaration header. Calls in nested DSL declarations belong
    # to their own nodes, even if a filter expression contains a do/end block.
    boundary =
      case children do
        [%Node{line: line, column: column} | _] ->
          {line, column}

        _ ->
          case rest do
            [{_, position} | _] -> position
            [] -> nil
          end
      end

    header = Enum.take_while(tokens, fn {_, position} -> position != boundary end)

    header
    |> Enum.chunk_every(2, 1, [nil])
    |> Enum.reduce({[], []}, fn
      [{<<quote, _::binary>>, _} = token, {separator, _}], {calls, references}
      when quote in [?", ?'] and separator in [":", "=>"] ->
        {calls, [token | references]}

      [{name, _} = token, {"(", _}], {calls, references} when is_binary(name) ->
        if Identifier.path?(name), do: {[token | calls], references}, else: {calls, references}

      [{name, _} = token, _next], {calls, references} when is_binary(name) ->
        if Identifier.path?(name) || (String.starts_with?(name, ":") && name != ":") do
          {calls, [token | references]}
        else
          {calls, references}
        end

      _, acc ->
        acc
    end)
    |> then(fn {calls, references} ->
      {Enum.reverse(calls), Enum.reverse(references), expression_inputs(header, file),
       expression_argument_calls(header, file), sort_input_strings(header)}
    end)
  end

  defp expression_argument_calls(tokens, file) do
    expression_argument_calls(tokens, [], [], file)
  end

  defp expression_argument_calls(
         [{name, position} = callee, {"(", _} = opener | arguments],
         preceding,
         scopes,
         file
       )
       when is_binary(name) do
    scopes = Enum.filter(scopes, fn {_first, last, _scope} -> position <= last end)
    history = [opener, callee | preceding]

    case keyword_call_target(name, arguments, file) do
      {target, operands} ->
        active =
          for {first, _last, transitions} <- Enum.reverse(scopes),
              first <= position,
              transition <- transitions,
              do: transition

        # A piped call receives the left-hand operand before its authored arguments.
        pipe = skip_lines(preceding)

        receiver =
          case pipe do
            [{"|>", _} | preceding] -> [pipe_receiver_tokens(preceding, [], [])]
            _ -> []
          end

        call = expression_call_arguments(target, operands, receiver, file)
        scopes = keyword_call_scope(target, operands, pipe, file) ++ scopes
        [{active, call} | expression_argument_calls(arguments, history, scopes, file)]

      nil ->
        expression_argument_calls(arguments, history, scopes, file)
    end
  end

  defp expression_argument_calls([token | rest], preceding, scopes, file),
    do: expression_argument_calls(rest, [token | preceding], scopes, file)

  defp expression_argument_calls([], _preceding, _scopes, _file), do: []

  defp keyword_call_target("call", arguments, file) do
    case explicit_expression_target(skip_lines(arguments), file) do
      {target, _token, operands} -> {target, operands}
      nil -> nil
    end
  end

  defp keyword_call_target(name, arguments, _file) do
    if Identifier.path?(name), do: {call_path(name), arguments}
  end

  defp keyword_call_scope(target, arguments, preceding, file) do
    case target do
      {[], name} when name in ["parent", "source", "parent_expr"] ->
        keyword_body_scope(arguments, ")", [:parent])

      {path, "exists"} ->
        case expression_scope_target(arguments, preceding, file) do
          {{:path, target}, body} ->
            keyword_body_scope(body, ")", [{:related, path ++ target}])

          {{kind, target}, body} when path == [] and kind in [:module, :local_module_reference] ->
            keyword_body_scope(body, ")", [{kind, target}])

          {_target, body} ->
            keyword_body_scope(body, ")", [:unknown])

          nil ->
            []
        end

      {path, aggregate} when aggregate in @inline_aggregates ->
        inline_aggregate_keyword_scopes(
          path,
          expression_scope_target(arguments, preceding, file),
          file
        )

      _ ->
        []
    end
  end

  defp inline_aggregate_keyword_scopes(_path, nil, _file), do: []

  defp inline_aggregate_keyword_scopes(path, {target, options}, file) do
    origin = {:aggregate_origin, path}

    target_scope =
      case target do
        {:path, target} -> {:related, target}
        {kind, _} = module when kind in [:module, :local_module_reference] -> module
        _ -> :unknown
      end

    aggregate_keyword_entries(options, file)
    |> Enum.flat_map(fn
      {key, _, value} when key in ["filter", "expr", "implementation"] ->
        keyword_body_scope(value, ",", [origin, target_scope])

      {"query", _, value} ->
        for {key, _, input} <- aggregate_keyword_entries(value, file),
            key in ["filter", "filter_input", "calculate", "sort", "sort_input"],
            scope <- keyword_body_scope(input, ",", [origin, target_scope]),
            do: scope

      {"join_filters", _, value} ->
        inline_join_keyword_scopes(value, origin, file)

      _ ->
        []
    end)
  end

  defp inline_join_keyword_scopes(value, origin, file) do
    case skip_lines(value) do
      [{"%", _}, {"{", _} | entries] ->
        for entry <- call_argument_entries(entries),
            {path, filter} <- inline_join_scope_entries(entry, file),
            scope <- keyword_body_scope(filter, ",", [origin | Enum.map(path, &{:related, [&1]})]),
            do: scope

      _ ->
        []
    end
  end

  defp inline_join_scope_entries(entry, file) do
    case decode_keyword_entries([entry], file) do
      [{key, _, value}] -> [{[key], value}]
      [] -> explicit_join_scope_entry(entry, file)
    end
  end

  defp explicit_join_scope_entry([{_, position} | _] = entry, file) do
    with {{:call, "expr", [path]}, tail} <- Expression.parse_inline!(entry, file, position),
         [{"=>", _} | filter] <- skip_lines(tail),
         {:path, path} <- expression_target(path) do
      [{path, filter}]
    else
      _ -> []
    end
  rescue
    _ in Error -> []
  end

  defp expression_scope_target(arguments, [{"|>", _} | preceding], file) do
    target =
      case pipe_receiver_tokens(preceding, [], []) |> skip_lines() do
        [{_, position} | _] = receiver ->
          case Expression.parse_inline!(receiver, file, position) do
            {{:call, "expr", [value]}, remaining} ->
              if skip_lines(remaining) == [], do: keyword_scope_target(value)

            _ ->
              nil
          end

        [] ->
          nil
      end

    {target, arguments}
  rescue
    _ in Error -> {nil, arguments}
  end

  defp expression_scope_target(arguments, _preceding, file) do
    with [{_, position} | _] <- skip_lines(arguments),
         {{:call, "expr", [target]}, tail} <- Expression.parse_inline!(arguments, file, position),
         [{",", _} | body] <- skip_lines(tail) do
      {keyword_scope_target(target), body}
    else
      _ -> nil
    end
  rescue
    _ in Error -> nil
  end

  defp keyword_scope_target({:local_module_reference, _} = target), do: target
  defp keyword_scope_target(target), do: expression_target(target)

  # Recover the authored left operand without treating a token inside a call
  # or collection as a delimiter. Use the expression parser's pipe precedence.
  @pipe_closers Map.put(@closers, "<<", ">>")

  defp pipe_receiver_tokens([{opener, _} = token | rest], [closer | stack], receiver)
       when is_map_key(@pipe_closers, opener) and :erlang.map_get(opener, @pipe_closers) == closer,
       do: pipe_receiver_tokens(rest, stack, [token | receiver])

  defp pipe_receiver_tokens([{closer, _} = token | rest], stack, receiver)
       when closer in [")", "]", "}", ">>", "end"],
       do: pipe_receiver_tokens(rest, [closer | stack], [token | receiver])

  defp pipe_receiver_tokens([{token, _} = entry | rest], [], receiver) do
    if token in ["(", "[", "{", "<<", "do", ",", ":", ";", "->", "=>", "else"] or
         Expression.pipe_receiver_boundary?(token),
       do: receiver,
       else: pipe_receiver_tokens(rest, [], [entry | receiver])
  end

  defp pipe_receiver_tokens([entry | rest], stack, receiver),
    do: pipe_receiver_tokens(rest, stack, [entry | receiver])

  defp pipe_receiver_tokens([], [], receiver), do: receiver
  defp pipe_receiver_tokens([], _stack, _receiver), do: []

  defp keyword_body_scope(tokens, separator, scopes) do
    with [{_, first} | _] = body <- skip_lines(tokens),
         {{_, last}, _} <- scan_to_separator(body, [], separator, nil) do
      [{first, last, scopes}]
    else
      _ -> []
    end
  end

  defp expression_call_arguments(target, arguments, receiver, file) do
    {positional, inline_options} =
      arguments
      |> call_argument_entries()
      |> Enum.split_while(&(not keyword_entry?(&1)))

    count = length(positional) + length(receiver)

    explicit =
      for {[{"[", _} | entries], index} <- Enum.with_index(positional, length(receiver)),
          options = keyword_call_options(call_argument_entries(entries), file),
          options != [],
          do: {index, options}

    operands = Enum.map(receiver ++ positional, &positional_call_argument(&1, file))

    case inline_options do
      [] ->
        {target, count, explicit, operands}

      entries ->
        {target, count + 1, explicit ++ [{count, keyword_call_options(entries, file)}], operands}
    end
  end

  defp positional_call_argument(tokens, file) do
    case skip_lines(tokens) do
      [{spelling, position} = first | _] = tokens when is_binary(spelling) ->
        {last, _rest} = scan_to_separator(tokens, [], ",", nil)

        {authored_expression_value(tokens, file, position),
         constraint_token_range(first, last || first)}

      _ ->
        {:dynamic, nil}
    end
  end

  defp call_argument_entries(tokens) do
    Stream.unfold(tokens, fn tokens ->
      case skip_lines(tokens) do
        [] -> nil
        [{close, _} | _] when close in [")", "]", "}"] -> nil
        tokens -> {tokens, next_list_entry(tokens, [])}
      end
    end)
  end

  defp keyword_entry?([{key, _}, {":", _} | _]), do: is_binary(key)
  defp keyword_entry?(_), do: false

  defp keyword_call_options(entries, file) do
    for {key, token, value_tokens} <- decode_keyword_entries(entries, file),
        [{spelling, position} = first | _] = value <- [skip_lines(value_tokens)],
        is_binary(spelling) do
      {last, _rest} = scan_to_separator(value, [], ",", nil)
      value_range = constraint_token_range(first, last || first)
      key_range = constraint_token_range(token, token)
      literal = authored_expression_value(value, file, position)
      {String.normalize(key, :nfc), key_range, literal, value_range}
    end
  end

  defp authored_expression_value(value, file, position) do
    case Expression.parse_inline!(value, file, position) do
      {{:call, "expr", [value]}, []} ->
        value

      {{:call, "expr", [value]}, [{separator, _} | _]}
      when separator in [",", ")", "]", "}", :end_line] ->
        value

      _ ->
        :dynamic
    end
  rescue
    _ in Error -> :dynamic
  end

  defp sort_input_strings(tokens) do
    for [{key, position}, {":", _}] <- Enum.chunk_every(tokens, 2, 1, :discard),
        key in ["sort_input", ~s("sort_input")],
        [_, _ | value] <- [at_position(tokens, position)],
        {~s(") <> _ = spelling, location} <- first_argument_tokens(skip_lines(value)),
        do: {spelling, location}
  end

  @doc false
  def sort_input_edit(source, cursor)
      when is_integer(cursor) and cursor >= 0 and cursor <= byte_size(source) do
    before = binary_part(source, 0, cursor)

    if String.contains?(before, "sort_input"), do: sort_input_edit_at_cursor(source, before)
  end

  def sort_input_edit(_source, _cursor), do: nil

  defp sort_input_edit_at_cursor(source, before) do
    lines = String.split(before, @newline)
    current_line = List.last(lines)
    line = length(lines)
    column = utf16_length(current_line)

    with true <- String.contains?(current_line, ~s(")),
         {spelling, start, closed?} <- sort_string_at_cursor(source, before, line, column),
         {decoded, offsets} <-
           Literal.quoted_string_offsets(spelling, "completion.spark", {line, start}),
         {offset, _} <- Enum.find(offsets, fn {_offset, raw} -> raw == column - start end),
         {left, right} <- sort_component(decoded, offset),
         {:ok, first} <- Map.fetch(offsets, left),
         {:ok, last} <- Map.fetch(offsets, right) do
      first_byte =
        byte_size(before) - byte_size(current_line) +
          utf16_prefix_bytes(current_line, start + first, 0)

      %{
        prefix: binary_part(before, 0, first_byte),
        raw_prefix: binary_part(before, first_byte, byte_size(before) - first_byte),
        decoded_prefix: binary_part(decoded, left, offset - left),
        range: %{
          start: %{line: line - 1, character: start + first},
          end: %{line: line - 1, character: start + last}
        },
        followed_by_dot?:
          binary_part(decoded, right, byte_size(decoded) - right) |> String.starts_with?("."),
        closed?: closed?
      }
    else
      _ -> nil
    end
  end

  defp sort_string_at_cursor(source, before, line, column) do
    Enum.find_value([{source, true}, {before <> ~s("), false}], fn {text, closed?} ->
      Enum.find_value(sort_input_strings(tokens(text)), fn
        {spelling, {^line, start}} when start < column ->
          if column < start + utf16_length(spelling), do: {spelling, start, closed?}

        _ ->
          nil
      end)
    end)
  end

  defp sort_component(decoded, offset) do
    before = binary_part(decoded, 0, offset)
    after_cursor = binary_part(decoded, offset, byte_size(decoded) - offset)
    entry_prefix = before |> String.split(",") |> List.last()
    entry_start = offset - byte_size(entry_prefix)
    entry = binary_part(decoded, entry_start, byte_size(decoded) - entry_start)
    direction = Regex.run(~r/^(?:\+\+|--|[+-])/, entry) || [""]
    path_start = entry_start + byte_size(hd(direction))

    if offset >= path_start do
      path_prefix = binary_part(decoded, path_start, offset - path_start)
      component = path_prefix |> String.split(".") |> List.last()
      trailing = after_cursor |> String.split([",", "."], parts: 2) |> hd() |> byte_size()
      {offset - byte_size(component), offset + trailing}
    end
  end

  defp utf16_prefix_bytes(_text, 0, bytes), do: bytes

  defp utf16_prefix_bytes(<<char::utf8, rest::binary>> = text, width, bytes),
    do:
      utf16_prefix_bytes(
        rest,
        width - if(char > 0xFFFF, do: 2, else: 1),
        bytes + byte_size(text) - byte_size(rest)
      )

  defp expression_inputs(tokens, file) do
    case tokens do
      [{name, _} = token, {"(", _} | rest] when is_binary(name) ->
        call = expression_input_call(name, token, skip_lines(rest), file)
        if call, do: [call | expression_inputs(rest, file)], else: expression_inputs(rest, file)

      [_ | rest] ->
        expression_inputs(rest, file)

      [] ->
        []
    end
  end

  defp expression_input_call("call", _callee, arguments, file) do
    case explicit_expression_target(arguments, file) do
      {{_path, name}, token, operands} -> {name, token, expression_input_keys(operands)}
      nil -> nil
    end
  end

  defp expression_input_call(name, token, arguments, _file) do
    if Identifier.path?(name) do
      {List.last(String.split(name, ".")), token, expression_input_keys(arguments)}
    end
  end

  defp explicit_expression_target([{":" <> text = spelling, position} = token | rest], file)
       when text != "" do
    {:symbol, name} = symbol!(spelling, file, position)

    target =
      case text do
        <<quote, _::binary>> when quote in [?', ?"] -> {:quoted_call_target, name}
        _ -> {:symbol, name}
      end

    case skip_lines(rest) do
      [{",", _} | operands] -> {explicit_expression_path(target), token, skip_lines(operands)}
      [{")", _} | _] = operands -> {explicit_expression_path(target), token, operands}
      _ -> nil
    end
  end

  defp explicit_expression_target(_tokens, _file), do: nil

  @doc false
  def explicit_expression_path({:quoted_call_target, name}), do: {[], name}
  def explicit_expression_path({:symbol, name}), do: call_path(name)

  defp expression_input_keys([{"[", _} | rest]), do: expression_input_keys(skip_lines(rest), "]")
  defp expression_input_keys(arguments), do: expression_input_keys(arguments, ")")

  defp expression_input_keys([{key, _}, {":", _} | _] = arguments, close) when is_binary(key),
    do: expression_input_keys(arguments, [close], [], true)

  defp expression_input_keys(_arguments, _close), do: []

  defp expression_input_keys([], _stack, keys, _at_key), do: Enum.reverse(keys)

  defp expression_input_keys([{close, _} | _], [close], keys, _at_key),
    do: Enum.reverse(keys)

  defp expression_input_keys([{close, _} | rest], [close | stack], keys, _at_key),
    do: expression_input_keys(rest, stack, keys, false)

  defp expression_input_keys([{key, _} = token, {":", _} | rest], [close], keys, true)
       when is_binary(key),
       do: expression_input_keys(rest, [close], [token | keys], false)

  defp expression_input_keys([{word, _}, {":", _} | rest], stack, keys, _at_key)
       when word in ["do", "end"],
       do: expression_input_keys(rest, stack, keys, false)

  defp expression_input_keys([{open, _} | rest], stack, keys, _at_key)
       when is_map_key(@closers, open),
       do: expression_input_keys(rest, [Map.fetch!(@closers, open) | stack], keys, false)

  defp expression_input_keys([{",", _} | rest], [close], keys, _at_key),
    do: expression_input_keys(skip_lines(rest), [close], keys, true)

  defp expression_input_keys([_ | rest], stack, keys, _at_key),
    do: expression_input_keys(rest, stack, keys, false)

  # Record call tokens separately so alias expansion and expression normalization
  # can keep using the value AST without carrying source metadata.
  defp behavior_call_tokens(arguments, tokens) do
    arguments
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {{_, _, position} = argument, index}, locations ->
      case argument_value(argument) do
        {:option, _, value} ->
          if contains_call?(value) do
            case at_position(tokens, position) do
              [_, {":", _} | rest] -> behavior_call_tokens(value, rest, [index], locations)
              _ -> locations
            end
          else
            locations
          end

        value ->
          if contains_call?(value),
            do: behavior_call_tokens(value, at_position(tokens, position), [index], locations),
            else: locations
      end
    end)
  end

  defp contains_call?({:call, _, _}), do: true

  defp contains_call?({kind, entries}) when kind in [:list, :tuple, :map],
    do: contains_call?(entries)

  defp contains_call?({kind, key, value}) when kind in [:option, :entry, :map_entry],
    do: contains_call?(key) or contains_call?(value)

  defp contains_call?(entries) when is_list(entries), do: Enum.any?(entries, &contains_call?/1)
  defp contains_call?(_value), do: false

  @doc false
  def helper_call_locations(value, tokens), do: behavior_call_tokens(value, tokens, [0], %{})

  defp behavior_call_tokens(value, tokens, path, locations) do
    case {value, skip_lines(tokens)} do
      {value, [{"(", _} | rest]} ->
        behavior_call_tokens(value, rest, path, locations)

      {{:tuple, [{:call, "implementation", _} = binding, _] = values}, [{"{", _} | rest]} ->
        locations = behavior_call_tokens(binding, rest, path, locations)
        behavior_list_call_tokens(values, rest, path, locations)

      {{:tuple, values}, [{"{", _} | rest]} ->
        behavior_list_call_tokens(values, rest, path, locations)

      {{:map, entries}, [{"%", _}, {"{", _} | rest]} ->
        behavior_list_call_tokens(entries, rest, path, locations)

      {{:option, _, value}, [key_token, {":", _} | rest]} ->
        locations = Map.put_new(locations, [:key | path], key_token)

        case skip_lines(rest) do
          [first | _] = value_tokens ->
            locations = Map.put_new(locations, [:value | path], argument_range(first, first))
            behavior_call_tokens(value, value_tokens, [1 | path], locations)

          [] ->
            locations
        end

      {{kind, key, value}, tokens} when kind in [:entry, :map_entry] ->
        locations = behavior_call_tokens(key, tokens, [0 | path], locations)

        behavior_call_tokens(
          value,
          tokens_after_separator(tokens, [], "=>"),
          [1 | path],
          locations
        )

      {{:tuple, [{:call, "implementation", _} = binding, _]}, tokens} ->
        behavior_call_tokens(binding, tokens, path, locations)

      {{:call, _, arguments}, [{name, _} = token | rest]} when is_binary(name) ->
        if Regex.match?(@word, name) do
          locations = Map.put(locations, path, token)

          locations =
            case skip_lines(rest) do
              [{"(", _} | argument_tokens] ->
                behavior_call_option_tokens(arguments, argument_tokens, path, locations)

              _ ->
                locations
            end

          case {arguments, skip_lines(rest)} do
            {arguments, [{"(", _} | argument_tokens]} ->
              behavior_list_call_tokens(arguments, argument_tokens, path, locations)

            {[argument], argument_tokens} ->
              behavior_call_tokens(argument, argument_tokens, [0 | path], locations)

            _ ->
              locations
          end
        else
          locations
        end

      {{:list, entries}, [{"[", _} | rest]} ->
        behavior_list_call_tokens(entries, rest, path, locations)

      {entries, [{"[", _} | rest]} when is_list(entries) ->
        behavior_list_call_tokens(entries, rest, path, locations)

      _ ->
        locations
    end
  end

  defp behavior_call_option_tokens([argument | args], tokens, path, locations) do
    case {argument, skip_lines(tokens)} do
      {{:option, key, _}, [key_token, {":", _} | rest] = entry} ->
        key = option_key(key)

        locations =
          case skip_lines(rest) do
            [value_token | _] = value_tokens ->
              {last, _rest} = scan_to_separator(value_tokens, [], ",", value_token)

              locations
              |> Map.put_new([{:option, key, :key} | path], key_token)
              |> Map.put_new([{:option, key, :value} | path], value_token)
              |> Map.put_new([{:argument_value, key} | path], argument_range(value_token, last))

            [] ->
              locations
          end

        behavior_call_option_tokens(args, next_list_entry(entry, []), path, locations)

      {{:list, options}, [{"[", _} | rest]} ->
        behavior_call_option_tokens(options, rest, path, locations)

      {_, [_ | _] = entry} ->
        behavior_call_option_tokens(args, next_list_entry(entry, []), path, locations)

      _ ->
        locations
    end
  end

  defp behavior_call_option_tokens([], _tokens, _path, locations), do: locations

  defp behavior_list_call_tokens(entries, tokens, path, locations) do
    {locations, _tokens} =
      entries
      |> Enum.with_index()
      |> Enum.reduce({locations, tokens}, fn {entry, index}, {locations, tokens} ->
        tokens = skip_lines(tokens)
        {last, rest} = scan_to_separator(tokens, [], ",", nil)

        locations =
          case tokens do
            [first | _] ->
              Map.put_new(locations, [{:argument, index} | path], argument_range(first, last))

            [] ->
              locations
          end

        {behavior_call_tokens(entry, tokens, [index | path], locations), rest}
      end)

    locations
  end

  defp argument_range({_token, {line, column}}, {last, {line, last_column}})
       when is_binary(last) do
    first_line = last |> String.split(@newline, parts: 2) |> hd()
    {line, column, last_column + utf16_length(first_line)}
  end

  defp argument_range(first, _last), do: first

  defp managed_relationship_tokens(
         "change",
         [{{:call, name, [_ | _] = arguments}, _, position} | _],
         tokens
       ) do
    with "manage_relationship" <- name |> String.split(".") |> List.last(),
         [call, {"(", _} | tokens] <- at_position(tokens, position),
         [argument_token | _] = tokens <- skip_lines(tokens) do
      {positional, options} = builtin_option_arguments(arguments, 1..2)
      option_tokens = next_list_entry(tokens, [])

      {relationship_token, option_tokens} =
        case {positional, skip_lines(option_tokens)} do
          {[_argument, relationship], [token | _] = remaining} ->
            token = if relationship == {:literal, nil}, do: argument_token, else: token
            {token, next_list_entry(remaining, [])}

          _ ->
            {argument_token, option_tokens}
        end

      managed_option_tokens(options, option_tokens, %{
        call: call,
        argument: argument_token,
        relationship: relationship_token
      })
    else
      _ -> %{}
    end
  end

  defp managed_relationship_tokens(_name, _arguments, _tokens), do: %{}

  defp managed_option_tokens([{:list, entries}], tokens, locations) do
    case skip_lines(tokens) do
      [{"[", _} | rest] -> managed_option_tokens(entries, rest, locations)
      _ -> locations
    end
  end

  defp managed_option_tokens([{:option, key, value} | entries], tokens, locations) do
    case skip_lines(tokens) do
      [token | _] = remaining ->
        key = option_key(key)
        locations = Map.put_new(locations, {:option, key}, token)
        locations = managed_tuple_tokens(value, remaining, key, locations)
        managed_option_tokens(entries, next_list_entry(remaining, []), locations)

      [] ->
        locations
    end
  end

  defp managed_option_tokens(_entries, _tokens, locations), do: locations

  defp managed_tuple_tokens(
         {:tuple, [_operation | arguments]},
         [_, {":", _} | rest],
         key,
         locations
       ) do
    case skip_lines(rest) do
      [{"{", _} | tokens] ->
        arguments
        |> Enum.with_index()
        |> Enum.reduce({locations, next_list_entry(tokens, [])}, fn {_argument, index},
                                                                    {locations, tokens} ->
          case skip_lines(tokens) do
            [token | _] = entry ->
              {Map.put(locations, {key, index}, token), next_list_entry(entry, [])}

            [] ->
              {locations, []}
          end
        end)
        |> elem(0)

      _ ->
        locations
    end
  end

  defp managed_tuple_tokens(_value, _tokens, _key, locations), do: locations

  defp publication_tokens(name, arguments, tokens, file)
       when name in ["publish", "publish_all"] do
    positional = Enum.reject(arguments, &match?({{:option, _, _}, _, _}, &1))

    topic =
      case positional do
        [_, {_, _, position}] ->
          publication_value_locations(at_position(tokens, position), file)

        [_, _, {_, _, position}] ->
          publication_value_locations(at_position(tokens, position), file)

        _ ->
          nil
      end

    exclusions =
      for {{:option, key, _}, _, position} <- arguments,
          option_key(key) == "except",
          [_, {":", _} | value] <- [at_position(tokens, position)],
          into: %{},
          do: {:except, publication_value_locations(skip_lines(value), file)}

    Map.put(exclusions, :topic, topic)
  end

  defp publication_tokens(name, [{_, _, position}], tokens, file)
       when name in ["topic", "except"] do
    key = if name == "topic", do: :topic, else: :except
    %{key => publication_value_locations(at_position(tokens, position), file)}
  end

  defp publication_tokens(_name, _arguments, _tokens, _file), do: %{}

  defp publication_value_locations([{"[", opening} | entries], file) do
    {values, _rest} = located_values(entries, "]", file, opening, [], nil)

    values
    |> Enum.with_index()
    |> Map.new(fn {{_, _, position}, index} ->
      {index, publication_value_locations(at_position(entries, position), file)}
    end)
  end

  defp publication_value_locations(tokens, _file), do: helper_argument_token(tokens)

  defp relationship_read_inputs("read_action_arguments", [{_, _, position}], tokens, file) do
    read_input_tokens(at_position(tokens, position), file)
  end

  defp relationship_read_inputs(name, arguments, tokens, file)
       when name in ~w(belongs_to has_one has_many many_to_many) do
    Enum.find_value(arguments, %{}, fn
      {{:option, key, _}, _, position} ->
        if option_key(key) == "read_action_arguments" do
          [_, {":", _} | value] = at_position(tokens, position)
          read_input_tokens(skip_lines(value), file)
        end

      _ ->
        nil
    end)
  end

  defp relationship_read_inputs(_name, _arguments, _tokens, _file), do: %{}

  defp read_input_tokens([{"%", opening}, {"{", _} | tokens], file) do
    {entries, _rest} = located_values(tokens, "}", file, opening, [], nil)

    Enum.reduce(entries, %{}, fn {entry, spelling, position}, locations ->
      token = {spelling, position}

      case read_input_key(entry) do
        {:invalid_key, _} = key ->
          {last, _rest} = scan_to_separator(at_position(tokens, position), [], "=>", nil)
          Map.put(locations, key, constraint_token_range(token, last || token))

        key when is_binary(key) ->
          separator = if match?({:option, _, _}, entry), do: ":", else: "=>"
          {_last, rest} = scan_to_separator(at_position(tokens, position), [], separator, nil)
          locations = Map.put(locations, key, token)

          case skip_lines(rest) do
            [first | _] = value ->
              {last, _rest} = scan_to_separator(value, [], ",", nil)
              Map.put(locations, {:value, key}, argument_range(first, last))

            [] ->
              locations
          end

        nil ->
          locations
      end
    end)
  end

  defp read_input_tokens([{"@", _} | _] = tokens, _file),
    do: %{constant: helper_argument_token(tokens)}

  defp read_input_tokens(_tokens, _file), do: %{}

  defp read_input_key({:option, key, _}), do: option_key(key)
  defp read_input_key({:map_entry, {:symbol, name}, _}), do: name

  defp read_input_key({:map_entry, {kind, key}, _})
       when kind in [:literal, :string] and not is_atom(key),
       do: {:invalid_key, inspect(key)}

  defp read_input_key({:map_entry, key, _}) when is_binary(key) do
    case number(key) do
      {:ok, number} -> {:invalid_key, inspect(number)}
      :error -> nil
    end
  end

  defp read_input_key(_), do: nil

  @signal_mapping_options ~w(fields values inputs args get_by)

  defp signal_mapping_tokens(name, arguments, tokens, children) when name in ["emit", "on"] do
    inline =
      for {{:option, key, _}, _, position} <- arguments,
          option = option_key(key),
          option in @signal_mapping_options,
          [_, {":", _} | rest] <- [at_position(tokens, position)],
          into: %{},
          do: {option, mapping_entries(rest)}

    Enum.reduce(children || [], inline, &Map.merge(&2, &1.signal_mapping_tokens))
  end

  defp signal_mapping_tokens(name, [{_, _, position}], tokens, _children)
       when name in @signal_mapping_options do
    %{name => mapping_entries(at_position(tokens, position))}
  end

  defp signal_mapping_tokens(_name, _arguments, _tokens, _children), do: %{}

  defp mapping_entries(tokens) do
    case skip_lines(tokens) do
      [{"[", _} | rest] -> mapping_entries(rest, 0, %{})
      _ -> %{}
    end
  end

  defp mapping_entries(tokens, index, locations) do
    case skip_lines(tokens) do
      [{"]", _} | _] ->
        locations

      [] ->
        locations

      [token | rest] = entry ->
        locations = Map.put(locations, index, mapping_entry(token, skip_lines(rest)))
        mapping_entries(next_list_entry(entry, []), index + 1, locations)
    end
  end

  defp mapping_entry({"{", _}, [key | _] = entry),
    do: mapping_locations(key, next_list_entry(entry, []))

  defp mapping_entry(key, [{":", _} | rest]), do: mapping_locations(key, rest)

  defp mapping_entry(token, _rest), do: %{key: token, value: token}

  defp mapping_locations(key, tokens) do
    tokens = skip_lines(tokens)
    value = if tokens != [], do: helper_argument_token(tokens)
    locations = %{key: key, value: value}

    with [{helper, _}, {"(", _} | arguments] <- tokens,
         key when not is_nil(key) <-
           %{"previous" => :previous_argument, "arg" => :action_argument}[helper],
         [argument | _] <- skip_lines(arguments) do
      Map.put(locations, key, argument)
    else
      _ -> locations
    end
  end

  defp default_action_tokens("defaults", [{_, _, position}], tokens, file) do
    case at_position(tokens, position) do
      [{"[", opening} | entries] ->
        {values, _rest} = located_values(entries, "]", file, opening, [], nil)

        for {{:option, type, _}, _, position} <- values,
            [_, {":", _} | fields] <- [at_position(entries, position)],
            into: %{} do
          {type, list_argument_tokens(skip_lines(fields), file)}
        end

      _ ->
        %{}
    end
  end

  defp default_action_tokens(_name, _arguments, _tokens, _file), do: %{}

  defp fragment_reference_tokens("fragments", key, [{_, _, position}], tokens, file) do
    %{key => list_argument_tokens(at_position(tokens, position), file)}
  end

  defp fragment_reference_tokens("use_options", _key, arguments, tokens, file) do
    for {{:option, key, _}, _, position} <- arguments,
        option_key(key) == "fragments",
        [_, {":", _} | values] <- [at_position(tokens, position)],
        into: %{} do
      {position, list_argument_tokens(skip_lines(values), file)}
    end
  end

  defp fragment_reference_tokens(_name, _key, _arguments, _tokens, _file), do: %{}

  defp list_argument_tokens([{"[", opening} | fields], file) do
    {values, _rest} = located_values(fields, "]", file, opening, [], nil)
    Enum.map(values, fn {_, token, position} -> {token, position} end)
  end

  defp list_argument_tokens([token | _], _file), do: [token]
  defp list_argument_tokens([], _file), do: []

  defp interface_argument_tokens("args", [{_, _, position}], tokens),
    do: interface_argument_list(at_position(tokens, position))

  defp interface_argument_tokens(name, arguments, tokens)
       when name in ["define", "define_calculation"] do
    with {{:option, "args", _}, _, position} <-
           Enum.find(arguments, &match?({{:option, "args", _}, _, _}, &1)),
         [_, {":", _} | values] <- at_position(tokens, position) do
      interface_argument_list(skip_lines(values))
    else
      _ -> %{}
    end
  end

  defp interface_argument_tokens(_name, _arguments, _tokens), do: %{}

  defp interface_argument_list([{"[", _} | entries]),
    do: interface_argument_list(entries, 0, %{})

  defp interface_argument_list(_tokens), do: %{}

  defp interface_argument_list(entries, index, locations) do
    case skip_lines(entries) do
      [] ->
        locations

      [{"]", _} | _] ->
        locations

      entry ->
        locations = Map.put(locations, index, interface_binding_token(entry))
        interface_argument_list(next_list_entry(entry, []), index + 1, locations)
    end
  end

  defp interface_binding_token([{opener, _} = token | members]) when opener in ["{", "("] do
    case skip_lines(next_list_entry(members, [])) do
      [] -> token
      binding -> interface_binding_token(binding)
    end
  end

  defp interface_binding_token([token | _]), do: token

  @value_closers %{"(" => ")", "[" => "]", "{" => "}", "<<" => ">>"}

  defp next_list_entry(tokens, stack), do: tokens_after_separator(tokens, stack, ",")

  defp tokens_after_separator(tokens, stack, separator) do
    {_last, rest} = scan_to_separator(tokens, stack, separator, nil)
    rest
  end

  defp scan_to_separator([{separator, _} | rest], [], separator, last), do: {last, rest}

  defp scan_to_separator([{close, _} | _], [], _separator, last)
       when close in ["]", ")", "}"],
       do: {last, []}

  defp scan_to_separator([{close, _} = token | rest], [close | stack], separator, _last),
    do: scan_to_separator(rest, stack, separator, token)

  defp scan_to_separator([{open, _} = token | rest], stack, separator, _last)
       when is_map_key(@value_closers, open),
       do: scan_to_separator(rest, [@value_closers[open] | stack], separator, token)

  defp scan_to_separator([{:end_line, _} | rest], stack, separator, last),
    do: scan_to_separator(rest, stack, separator, last)

  defp scan_to_separator([token | rest], stack, separator, _last),
    do: scan_to_separator(rest, stack, separator, token)

  defp scan_to_separator([], _stack, _separator, last), do: {last, []}

  defp declaration_arguments([{"(", position} | rest], file, position, name) do
    case located_values(rest, ")", file, position, [], name) do
      {:keyword_block, arguments, children, rest, opener} ->
        {arguments, children, rest, opener}

      {arguments, rest} ->
        case block_keyword(rest, file, ["do"]) do
          {"do", {_, position} = opener, body} ->
            {children, rest} = inline_block(body, file, position)

            case inline_block_suffix(rest, ")", file, position) do
              {options, rest} ->
                {arguments ++ options, children, rest, {:keyword, opener}}

              :none ->
                error!(
                  file,
                  List.first(skip_lines(rest), position),
                  "expected ')' after inline block"
                )
            end

          nil ->
            declaration_body(arguments, rest, file)
        end
    end
  end

  defp declaration_arguments(tokens, file, _position, name) do
    case arguments(tokens, file, [], name) do
      {:keyword_block, arguments, children, rest, opener} -> {arguments, children, rest, opener}
      {arguments, rest} -> declaration_body(arguments, rest, file)
    end
  end

  defp declaration_body(arguments, tokens, file) do
    rest = skip_lines(tokens)

    case block_keyword(rest, file, ["do"]) do
      {"do", {_, position} = opener, body} ->
        {children, rest} = inline_block(body, file, position)
        {options, rest} = inline_block_suffix(rest, nil, file, position)
        {arguments ++ options, children, rest, {:keyword, opener}}

      nil ->
        case rest do
          [{"do", _} = opener | rest] ->
            {children, rest} = declarations(rest, file, {"end", opener}, [])
            {arguments, children, rest, opener}

          [{"{", _} = opener | rest] ->
            {children, rest} = declarations(rest, file, {"}", opener}, [])
            {arguments, children, rest, opener}

          _ ->
            {arguments, nil, tokens, nil}
        end
    end
  end

  defp inline_block(tokens, file, position) do
    case skip_lines(tokens) do
      [{"(", _} = opener | rest] ->
        declarations(rest, file, {")", opener}, [])

      [] ->
        error!(file, position, "expected a declaration after 'do:'")

      [{separator, _} = token | _] when separator in ["end", "}", ")", ";"] ->
        error!(file, token, "expected a declaration after 'do:'")

      tokens ->
        {node, rest} = declaration(tokens, file)
        {[node], rest}
    end
  end

  defp inline_block_suffix(tokens, close, file, position) do
    case skip_lines(tokens) do
      [{",", _} | rest] ->
        {options, rest} =
          if close,
            do: located_values(rest, close, file, position, [], nil),
            else: arguments(skip_lines(rest), file, [], nil)

        Enum.each(options, fn
          {{:option, key, _}, _, _} when key not in ["do", {:symbol, "do"}, {:string, "do"}] ->
            :ok

          {_, token, location} ->
            error!(file, {token, location}, "expected a keyword option after 'do:'")
        end)

        {options, rest}

      [{^close, _} | rest] ->
        {[], rest}

      _ when is_nil(close) ->
        {[], tokens}

      _ ->
        :none
    end
  end

  defp arguments([{",", _} | rest], file, [_ | _] = arguments, name) do
    case skip_lines(rest) do
      [{"{", _} | _] = tokens -> take_argument(tokens, file, arguments, name)
      tokens -> arguments(tokens, file, arguments, name)
    end
  end

  defp arguments([{"[", opening} | rest] = tokens, file, arguments, name) when is_binary(name) do
    case keyword_block(rest, file, opening) do
      {:ok, options, children, rest, opener} ->
        case rest do
          [{boundary, _} | _] when boundary in [:end_line, ";", "end", "}", ")", "]"] ->
            {:keyword_block, Enum.reverse(arguments, options), children, rest, opener}

          [] ->
            {:keyword_block, Enum.reverse(arguments, options), children, [], opener}

          _ ->
            take_argument(tokens, file, arguments, name)
        end

      :none ->
        take_argument(tokens, file, arguments, name)
    end
  end

  defp arguments([{"end", _}, {":", _} | _] = tokens, file, arguments, name),
    do: take_argument(tokens, file, arguments, name)

  defp arguments([{"{", _} | rest] = tokens, file, arguments, name) do
    if tuple_argument?(skip_lines(rest), file) do
      take_argument(tokens, file, arguments, name)
    else
      {Enum.reverse(arguments), tokens}
    end
  end

  defp arguments([{value, _} | _] = rest, _file, arguments, _name)
       when value in [:end_line, ";", "do", "end", "}", ")", "]"],
       do: {Enum.reverse(arguments), rest}

  defp arguments([], _file, arguments, _name), do: {Enum.reverse(arguments), []}
  defp arguments(tokens, file, arguments, name), do: take_argument(tokens, file, arguments, name)

  # Commas and values that cannot start a declaration distinguish tuples
  # from legacy blocks. Empty braces and a single declaration stay blocks.
  defp tuple_argument?([], _file), do: false
  defp tuple_argument?([{"}", _} | _], _file), do: false

  defp tuple_argument?(tokens, file) do
    {first, rest} = value(tokens, file)

    case skip_lines(rest) do
      [{",", _} | _] ->
        true

      [{"}", _} | _] ->
        !legacy_declaration_head?(first) ||
          match?({:binding, _}, binding_completion(first))

      _ ->
        false
    end
  rescue
    Error -> false
  end

  defp legacy_declaration_head?(name) when is_binary(name),
    do: name not in ["true", "false", "nil", "__MODULE__"] and legacy_declaration_name?(name)

  defp legacy_declaration_head?({:call, name, _}) when Literal.is_constructor(name), do: false
  defp legacy_declaration_head?({:call, name, _}), do: legacy_declaration_name?(name)
  defp legacy_declaration_head?(_value), do: false

  defp legacy_declaration_name?(<<initial, _::binary>>) when initial in ?A..?Z, do: false
  defp legacy_declaration_name?(name), do: Identifier.name?(name)

  defp take_argument([{token, position} | _] = tokens, file, arguments, name) do
    if is_binary(name) && block_keyword(tokens, file, ["do"]) do
      {Enum.reverse(arguments), tokens}
    else
      {value, rest} = located_argument_value(tokens, file, name, arguments)
      arguments(rest, file, [{value, token, position} | arguments], name)
    end
  end

  @expression_positions %{
    "filter" => 0,
    "base_filter" => 0,
    "calculation" => 0,
    "authorize_if" => 0,
    "authorize_unless" => 0,
    "forbid_if" => 0,
    "forbid_unless" => 0,
    "upsert_condition" => 0,
    "join_filter" => 1,
    "calculate" => 2
  }

  @helper_argument_positions %{
    "change" => 0,
    "validate" => 0,
    "prepare" => 0,
    "run" => 0,
    "calculate" => 2,
    "calculation" => 0,
    "where" => 0,
    "policy" => 0,
    "policy_group" => 0,
    "bypass" => 0,
    "field_policy" => 1,
    "field_policy_bypass" => 1,
    "authorize_if" => 0,
    "authorize_unless" => 0,
    "forbid_if" => 0,
    "forbid_unless" => 0
  }

  defp declaration_value([{expr, position} | rest] = tokens, file, name, arguments) do
    arity = length(arguments)

    cond do
      @expression_positions[name] == arity and Expression.expr_spelling?(expr) ->
        body = skip_lines(rest)

        case {block_keyword(body, file, ["do"]), body} do
          {{"do", _, body}, _} ->
            Expression.parse_inline!(body, file, position, expr)

          {nil, [{"do", _} | body]} ->
            Expression.parse_block!(body, file, position, expr)

          _ ->
            case rest do
              [{start, _} | _]
              when start not in [:end_line, "(", "{", ")", "]", "}", ",", ";", ":", "end"] ->
                Expression.parse_inline!(rest, file, position, expr)

              _ ->
                value(tokens, file)
            end
        end

      @helper_argument_positions[name] == arity ->
        parenthesized_helper_value(tokens, file)

      true ->
        value(tokens, file)
    end
  end

  defp declaration_value(tokens, file, _name, _arguments), do: value(tokens, file)

  defp parenthesized_helper_value([{_, _}, {"{", _} | rest] = tokens, file) do
    if tuple_argument?(skip_lines(rest), file),
      do: Expression.require_call_parentheses!(tokens, file)

    value(tokens, file)
  end

  defp parenthesized_helper_value(tokens, file) do
    Expression.require_call_parentheses!(tokens, file)
    value(tokens, file)
  end

  defp located_argument_value([{"[", opening} | rest], file, name, _arguments)
       when is_binary(name) do
    {entries, rest} = located_values(rest, "]", file, opening, [], nil)

    if Enum.all?(entries, &match?({{:option, _, _}, _, _}, &1)) &&
         !match?([{operator, _} | _] when operator in ["..", "=>"], rest) do
      {{:located_keyword_list, entries}, rest}
    else
      finish_value(Enum.map(entries, &elem(&1, 0)), rest, file)
    end
  end

  defp located_argument_value(tokens, file, name, arguments),
    do: declaration_value(tokens, file, name, arguments)

  defp value(tokens, file) do
    {left, rest} = plain_value(tokens, file)
    finish_value(left, rest, file)
  end

  defp finish_value(left, rest, file) do
    {left, rest} = integer_range(left, rest, file)

    case skip_lines(rest) do
      [{"|>", _} = operator | _] ->
        error!(file, operator, Expression.query_call_message())

      _ ->
        case rest do
          [{"=>", position} | rest] ->
            {right, rest} = continued_value(rest, file, position)
            {{:map_entry, left, right}, rest}

          _ ->
            {left, rest}
        end
    end
  end

  defp integer_range(first, [{"..", _} = operator | rest], file) do
    first = range_integer!(first, file, operator)
    {last, rest} = range_endpoint(rest, file, operator)

    case rest do
      [{"//", _} = operator | rest] ->
        {step, rest} = range_endpoint(rest, file, operator)
        {{:integer_range, [first, last, step]}, rest}

      _ ->
        {{:integer_range, [first, last]}, rest}
    end
  end

  defp integer_range(value, tokens, _file), do: {value, tokens}

  defp range_endpoint(tokens, file, operator) do
    case skip_lines(tokens) do
      [token | _] = tokens ->
        {value, rest} = plain_value(tokens, file)
        {range_integer!(value, file, token), rest}

      [] ->
        error!(file, operator, "expected an integer in the range literal")
    end
  end

  defp range_integer!({:literal, number}, _file, _position) when is_integer(number),
    do: {:literal, number}

  defp range_integer!(value, file, position) do
    case is_binary(value) && number(value) do
      {:ok, number} when is_integer(number) -> {:literal, number}
      _ -> error!(file, position, "expected an integer in the range literal")
    end
  end

  defp continued_value(tokens, file, position) do
    case skip_lines(tokens) do
      [] -> error!(file, position, "expected a value")
      tokens -> value(tokens, file)
    end
  end

  defp option_value(tokens, file, position, {kind, key}) when kind in [:string, :symbol],
    do: option_value(tokens, file, position, key)

  defp option_value(tokens, file, position, key) do
    case skip_lines(tokens) do
      [] -> error!(file, position, "expected a value")
      tokens -> declaration_value(tokens, file, key, [])
    end
  end

  @doc false
  def tuple_value!(values, file, position) do
    {positional, options} = Enum.split_while(values, &(!match?({:option, _, _}, &1)))

    case options do
      [] ->
        {:tuple, positional}

      options ->
        if Enum.all?(options, &match?({:option, _, _}, &1)),
          do: {:tuple, positional ++ [{:list, options}]},
          else: error!(file, position, "keyword options must be last in a tuple")
    end
  end

  defp plain_value([{<<"~", kind, _::binary>> = token, position} | rest], file)
       when Literal.is_static_sigil(kind),
       do: {Literal.static_sigil!(token, file, position), rest}

  defp plain_value([{"<<", position} | rest], file), do: bitstring!(rest, file, position)
  defp plain_value([{"&", position} | _rest], file), do: reject_capture!(file, position)

  defp plain_value([{"@", position} | rest], file),
    do: constant_reference!(rest, file, position, :value)

  defp plain_value([{"[", line} | rest], file), do: values(rest, "]", file, line)

  defp plain_value([{open, line} | rest], file) when open in ["(", "{"] do
    {values, rest} = values(rest, Map.fetch!(@closers, open), file, line)
    {tuple_value!(values, file, line), rest}
  end

  defp plain_value([{"%", line}, {"{", _} | rest], file) do
    {values, rest} = values(rest, "}", file, line)
    {{:map, values}, rest}
  end

  defp plain_value([{"%", line}, {module, position}, {"{", _} | rest], file) do
    name = local_module_suffix(module)

    if !(name || (is_binary(module) and module_name?(module))),
      do: error!(file, position, "expected a struct module name")

    {values, rest} = values(rest, "}", file, line)
    module = if name, do: {:local_module, name}, else: module
    {{:struct, module, {:map, values}}, rest}
  end

  defp plain_value([{"-", _}, {"?" <> _ = token, position} | rest], file),
    do: {{:literal, -Literal.character!(token, file, position)}, rest}

  defp plain_value([{"-", line}, {number, _} | rest], file) do
    if !(is_binary(number) and Regex.match?(@number, number)),
      do: error!(file, line, "expected a number after '-'")

    {"-" <> number, rest}
  end

  defp plain_value([{":" <> _ = token, line}, {":", _} | rest], file) when token != ":" do
    key = symbol_key!(token, file, line)
    {value, rest} = option_value(rest, file, {token, line}, key)
    {{:option, key, value}, rest}
  end

  defp plain_value([{":" <> _ = name, line}, {"(", _} | rest], file)
       when Literal.is_constructor(name),
       do: Expression.parse_call!(name, rest, file, line)

  defp plain_value([{":" <> _ = symbol, line} | rest], file) when symbol != ":" do
    {symbol!(symbol, file, line), rest}
  end

  defp plain_value([{"'" <> _ = token, line}, {":", _} | rest], file) do
    key = symbol_key!(token, file, line)
    {value, rest} = option_value(rest, file, {token, line}, key)
    {{:option, key, value}, rest}
  end

  defp plain_value([{<<?", _::binary>> = token, position}, {":", _} | rest], file) do
    key = quoted_key!(token, file, position)
    {value, rest} = option_value(rest, file, {token, position}, key)
    {{:option, key, value}, rest}
  end

  defp plain_value([{name, _} = token, {":", _} | rest], file) when is_binary(name) do
    {key, []} = plain_value([token], file)
    {value, rest} = option_value(rest, file, token, key)
    {{:option, key, value}, rest}
  end

  defp plain_value([{"'" <> _ = token, position} | rest], file),
    do: {Literal.charlist!(token, file, position), rest}

  defp plain_value([{"?" <> _ = token, position} | rest], file),
    do: {{:literal, Literal.character!(token, file, position)}, rest}

  defp plain_value([{"\"" <> _ = string, line} | rest], file),
    do: {{:string, string!(string, file, line)}, rest}

  defp plain_value([{name, line}, {"(", _} | rest], file) when is_binary(name) do
    if !Regex.match?(@word, name), do: error!(file, line, "expected a function name")
    Expression.parse_call!(name, rest, file, line)
  end

  defp plain_value([{value, _} = token | rest], file) do
    if !(is_binary(value) and Regex.match?(@argument, value)),
      do: error!(file, token, "unexpected token #{inspect(value)}")

    value =
      case local_module_suffix(value) do
        nil -> String.normalize(value, :nfc)
        name -> {:local_module, name}
      end

    {value, rest}
  end

  def bitstring!(tokens, file, position) do
    {segments, rest} = bitstring_segments(skip_lines(tokens), file, position, [])
    {{:bitstring, segments}, rest}
  end

  defp bitstring_segments([{">>", _} | rest], _file, _opening, segments),
    do: {Enum.reverse(segments), rest}

  defp bitstring_segments([], file, opening, _segments),
    do: error!(file, {"<<", opening}, "expected '>>' to close the bitstring")

  defp bitstring_segments(tokens, file, opening, segments) do
    {value, rest} = bitstring_value(tokens, file)
    {specifiers, rest} = bitstring_specifiers(skip_lines(rest), file)
    segments = [{value, specifiers} | segments]

    case skip_lines(rest) do
      [{">>", _} | rest] ->
        {Enum.reverse(segments), rest}

      [{",", _} | rest] ->
        bitstring_segments(skip_lines(rest), file, opening, segments)

      [unexpected | _] ->
        error!(file, unexpected, "expected ',' or '>>' after the bitstring segment")

      [] ->
        error!(file, {"<<", opening}, "expected '>>' to close the bitstring")
    end
  end

  defp bitstring_value([{"<<", position} | rest], file), do: bitstring!(rest, file, position)

  defp bitstring_value([{~s|"| <> _ = string, position} | rest], file),
    do: {string!(string, file, position), rest}

  defp bitstring_value([{<<"~", kind, _::binary>> = token, position} | rest], file)
       when kind in [?s, ?S] do
    {:literal, value} = Literal.static_sigil!(token, file, position)
    {value, rest}
  end

  defp bitstring_value([{"-", _}, {digits, _} = token | rest], file) when is_binary(digits),
    do: {-bitstring_number(token, file), rest}

  defp bitstring_value([token | rest], file),
    do: {bitstring_number(token, file), rest}

  defp bitstring_number({"?" <> _ = token, position}, file),
    do: Literal.character!(token, file, position)

  defp bitstring_number({digits, _} = token, file) do
    case is_binary(digits) && number(digits) do
      {:ok, value} -> value
      _ -> error!(file, token, "expected a static number or string in the bitstring")
    end
  end

  # Elsewhere, adjacent colons can be the separator and a symbol's prefix.
  defp bitstring_specifiers([{":", _}, {":" <> name, {line, column}} | rest], file) do
    tokens = if name == "", do: skip_lines(rest), else: [{name, {line, column + 1}} | rest]
    {spec, rest} = bitstring_specifier(tokens, file, {line, column})
    bitstring_specifier_tail(rest, file, [spec])
  end

  defp bitstring_specifiers(tokens, _file), do: {[], tokens}

  defp bitstring_specifier_tail([{"-", position} | rest], file, specs) do
    {spec, rest} = bitstring_specifier(skip_lines(rest), file, position)
    bitstring_specifier_tail(rest, file, [spec | specs])
  end

  defp bitstring_specifier_tail(tokens, _file, specs), do: {Enum.reverse(specs), tokens}

  @bitstring_specifiers Map.new(
                          ~w(integer float binary bytes bitstring bits utf8 utf16 utf32
                             signed unsigned big little native)a,
                          &{Atom.to_string(&1), &1}
                        )

  defp bitstring_specifier([{name, position}, {"(", _} | rest], file, _)
       when name in ["size", "unit"] do
    with [number | rest] <- skip_lines(rest),
         [{")", _} | rest] <- skip_lines(rest) do
      {{String.to_existing_atom(name), [bitstring_size(number, file)]}, rest}
    else
      _ -> error!(file, {name, position}, "expected a literal integer in #{name}(...)")
    end
  end

  defp bitstring_specifier([{text, _} = token | rest], file, _) do
    case is_binary(text) && number(text) do
      {:ok, _} ->
        {bitstring_size(token, file), rest}

      _ ->
        case @bitstring_specifiers[text] do
          nil -> error!(file, token, "expected a bitstring type, size, or modifier")
          name -> {{name, nil}, rest}
        end
    end
  end

  defp bitstring_specifier([], file, position),
    do: error!(file, position, "expected a bitstring type, size, or modifier")

  defp bitstring_size({digits, _} = token, file) do
    case is_binary(digits) && number(digits) do
      {:ok, value} when is_integer(value) and value >= 0 -> value
      _ -> error!(file, token, "expected a non-negative integer bitstring size")
    end
  end

  defp values(tokens, close, file, line) do
    {located, rest} = located_values(tokens, close, file, line, [], nil)
    {Enum.map(located, &elem(&1, 0)), rest}
  end

  defp located_values(tokens, close, file, line, values, name) do
    case skip_lines(tokens) do
      [{^close, _} | rest] ->
        {Enum.reverse(values), rest}

      [{"[", opening} | rest] = tokens when close == ")" and is_binary(name) ->
        case keyword_block(rest, file, opening) do
          {:ok, options, children, rest, opener} ->
            case skip_lines(rest) do
              [{")", _} | rest] ->
                {:keyword_block, Enum.reverse(values, options), children, rest, opener}

              _ ->
                located_value(tokens, close, file, line, values, name)
            end

          :none ->
            located_value(tokens, close, file, line, values, name)
        end

      [_ | _] = tokens ->
        if is_binary(name) && block_keyword(tokens, file, ["do"]),
          do: {Enum.reverse(values), tokens},
          else: located_value(tokens, close, file, line, values, name)

      [] ->
        error!(file, line, "expected '#{close}'")
    end
  end

  defp located_value([{token, position} | _] = tokens, close, file, line, values, name) do
    {value, rest} = located_argument_value(tokens, file, name, values)
    values = [{value, token, position} | values]

    case skip_lines(rest) do
      [{^close, _} | rest] -> {Enum.reverse(values), rest}
      [{",", _} | rest] -> located_values(rest, close, file, line, values, name)
      [unexpected | _] -> error!(file, unexpected, "expected ',' or '#{close}'")
      [] -> error!(file, line, "expected ',' or '#{close}'")
    end
  end

  # The final keyword argument can contain the declaration block itself.
  # Other lists keep their original value representation.
  defp keyword_block(tokens, file, opening) do
    with {options, rest} <- located_values(tokens, "]", file, opening, [], ""),
         {"do", {_, position} = opener, body} <- block_keyword(rest, file, ["do"]),
         true <- Enum.all?(options, &match?({{:option, _, _}, _, _}, &1)),
         true <- keyword_declarations?(skip_lines(body)),
         {children, rest} <- inline_block(body, file, position),
         {suffix, rest} <- inline_block_suffix(rest, "]", file, position) do
      {:ok, options ++ suffix, children, rest, {:keyword, opener}}
    else
      _ -> :none
    end
  end

  defp keyword_declarations?([{"(", _} | entries]),
    do: grouped_declarations?(skip_lines(entries))

  defp keyword_declarations?([{name, _}, {next, _} | _])
       when is_binary(name) and name not in ["true", "false", "nil"] and
              next not in ["(", ":", ",", "]", ")", "}", "..", "=>", :end_line, ";"],
       do: Regex.match?(@word, name)

  defp keyword_declarations?(_), do: false

  defp grouped_declarations?([{")", _} | _]), do: true

  defp grouped_declarations?([{name, _}, {next, _} | _])
       when is_binary(name) and name not in ["true", "false", "nil"] and next not in [",", ")"],
       do: Regex.match?(@word, name)

  defp grouped_declarations?(_), do: false

  defp skip_lines([{:end_line, _} | rest]), do: skip_lines(rest)
  defp skip_lines(tokens), do: tokens
end
