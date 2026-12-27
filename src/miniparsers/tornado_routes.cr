require "./python_source_index"

module Noir::TornadoRoutes
  extend self
  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Node = LibTreeSitter::TSNode

  enum Kind
    Literal
    Name
    Concat
    Format
  end

  # A route pattern as a Python string expression. Names stay unresolved: the
  # adapter has the import graph. A literal's `text` keeps its spelling and
  # `value` is the decoded string, nil when an f-string or bytes literal has
  # none. `parts` are the operands of `+` or adjacency, or the left side of
  # `%`, whose arguments are the `text`.
  record Expr, kind : Kind, text : String = "", prefix : String = "", value : String? = nil, parts : Array(Expr) = [] of Expr do
    # The names the expression reads, f-string fields and `%` arguments too.
    def names : Array(String)
      own = case kind
            in .name?    then [text]
            in .literal? then prefix.downcase.includes?('f') ? text.scan(/\{([A-Za-z_][\w.]*)/).map(&.[1]) : [] of String
            in .format?  then text.scan(/[A-Za-z_][\w.]*/).map(&.[0])
            in .concat?  then [] of String
            end
      own + parts.flat_map(&.names)
    end
  end

  # `scope` is the row of the closest enclosing function or class, the key
  # `PythonSourceIndex` uses. `nested` marks a table in a lambda or
  # comprehension, whose own names no scope lists.
  record Route, row : Int32, expr : Expr, handler : String, scope : Int32?, nested : Bool = false do
    # The text of a pattern written as one literal, with or without `%`.
    def pattern : String?
      literal = @expr.kind.format? ? @expr.parts[0] : @expr
      literal.text if literal.kind.literal?
    end

    def format : String?
      @expr.text if @expr.kind.format?
    end
  end

  # A binding `PythonSourceIndex` does not record as a plain assignment: `+=`,
  # `:=`, a loop, `with`, `except` or `case` target, unpacking. The name is `*`
  # for a wildcard import. `declared` is the kind of a `global` or `nonlocal`
  # statement, which lets a function bind the name in another scope.
  record Rebinding, name : String, scope : Int32?, row : Int32, declared : String? = nil

  MAX_EXPRESSION_DEPTH = 32

  def extract(source : String) : Array(Route)
    result = [] of Route
    TS.parse_python(source) do |root|
      names = Set(String).new
      lists = [] of Tuple(String, Node)
      TS.walk(root) do |node|
        case TS.node_type(node)
        when "assignment"
          value = TS.field(node, "right") || next
          value = TS.unwrap_expression(value)
          next unless TS.node_type(value).in?("list", "tuple")
          key = AST.field_text(node, "left", source)
          lists << {key, value}
          names << key if handler_table?(key)
        when "call"
          function = TS.field(node, "function") || next
          name = TS.node_text(function, source).split('.').last
          next unless name.in?("Application", "add_handlers")
          args = AST.arguments(node)
          kw = args.find { |arg| TS.node_type(arg) == "keyword_argument" && AST.field_text(arg, "name", source) == "handlers" }
          table = kw ? TS.field(kw, "value") : args[name == "Application" ? 0 : 1]?
          next unless table
          table = TS.unwrap_expression(table)
          if TS.node_type(table) == "identifier"
            names << TS.node_text(table, source)
          elsif TS.node_type(table).in?("list", "tuple")
            collect(table, source, result)
          end
        end
      end
      lists.each { |name, table| collect(table, source, result) if names.includes?(name) }
    end
    result.sort_by!(&.row)
  end

  # The string expression in `text`, such as the value of an assignment.
  def expression(text : String) : Expr?
    source = "(#{text})"
    TS.parse_python(source) do |root|
      statement = TS.first_named_arg(root) || return
      return TS.first_named_arg(statement).try { |node| pattern_expr(node, source) }
    end
  end

  def rebindings(source : String) : Array(Rebinding)
    result = [] of Rebinding
    TS.parse_python(source) do |root|
      TS.walk(root) do |node|
        kind = TS.node_type(node)
        target = case kind
                 when "augmented_assignment", "for_statement" then TS.field(node, "left")
                 when "named_expression"                      then TS.field(node, "name")
                 when "as_pattern_target", "wildcard_import", "case_pattern", "global_statement", "nonlocal_statement"
                   node
                 when "assignment"
                   TS.field(node, "left").try { |left| left if TS.node_type(left).ends_with?("_pattern") || TS.node_type(left) == "pattern_list" }
                 end
        next unless target
        scope = enclosing(node)[0]
        declared = kind if kind.in?("global_statement", "nonlocal_statement")
        each_target(target, source) { |name| result << Rebinding.new(name, scope, TS.node_start_row(node), declared) }
      end
    end
    result
  end

  private def each_target(node : Node, source : String, &block : String ->) : Nil
    case TS.node_type(node)
    when "identifier", "attribute", "wildcard_import", "dotted_name"
      block.call(TS.node_text(node, source))
    when "subscript", "call"
    else
      TS.each_named_arg(node) { |item| each_target(item, source, &block) }
    end
  end

  # The enclosing definition's row, and whether a lambda or comprehension
  # lies in between.
  private def enclosing(node : Node) : Tuple(Int32?, Bool)
    nested = false
    while node = TS.parent(node)
      case TS.node_type(node)
      when "function_definition", "class_definition" then return {TS.node_start_row(node), nested}
      when "lambda", "generator_expression"          then nested = true
      when .ends_with?("_comprehension")             then nested = true
      end
    end
    {nil, nested}
  end

  private def pattern_expr(node : Node, source : String, depth : Int32 = 0) : Expr?
    return if depth > MAX_EXPRESSION_DEPTH
    node = TS.unwrap_expression(node)
    case TS.node_type(node)
    when "string"                  then literal(node, source)
    when "identifier", "attribute" then Expr.new(Kind::Name, TS.node_text(node, source))
    when "concatenated_string"
      parts = [] of Expr
      TS.each_named_arg(node) { |part| parts << (literal(part, source) || return) }
      Expr.new(Kind::Concat, parts: parts)
    when "binary_operator"
      left = pattern_expr(TS.field(node, "left") || return, source, depth + 1) || return
      case AST.field_text(node, "operator", source)
      when "%" then Expr.new(Kind::Format, AST.field_text(node, "right", source), parts: [left] of Expr)
      when "+"
        right = pattern_expr(TS.field(node, "right") || return, source, depth + 1) || return
        Expr.new(Kind::Concat, parts: [left, right] of Expr)
      end
    end
  end

  private def literal(node : Node, source : String) : Expr?
    start = TS.first_named_arg(node) || return
    quote = TS.node_text(start, source)
    prefix = quote.rstrip(%q('"))
    width = quote.bytesize - prefix.bytesize
    raw = TS.node_text(node, source)
    return if width < 1 || raw.bytesize < quote.bytesize + width
    text = raw.byte_slice(quote.bytesize, raw.bytesize - quote.bytesize - width)
    # Only an f-string without escapes is known to read as it is written.
    value = TreeSitterPythonRouteExtractor.string_literal(node, source)
    value ||= text if prefix.downcase.in?("f", "fr", "rf") && (prefix.size == 2 || !text.includes?('\\'))
    Expr.new(Kind::Literal, text, prefix, value)
  end

  private def handler_table?(name : String) : Bool
    key = name.downcase
    key == "patterns" || %w[handlers routes urls url_patterns urlpatterns].any? { |suffix| key.ends_with?(suffix) }
  end

  private def collect(table : Node, source : String, result : Array(Route)) : Nil
    scope, nested = enclosing(table)
    TS.each_named_arg(table) do |entry|
      case TS.node_type(entry)
      when "tuple"
        args = [] of Node
        TS.each_named_arg(entry) { |item| args << item }
      when "call"
        name = AST.field_text(entry, "function", source).split('.').last
        next unless name.in?("url", "URLSpec")
        args = AST.arguments(entry)
      else
        next
      end
      next unless args.size >= 2
      handler = TS.unwrap_expression(args[1])
      next unless TS.node_type(handler).in?("attribute", "identifier")
      ref = TS.node_text(handler, source)
      next unless ref.split('.').last[0]?.try(&.ascii_uppercase?)
      expr = pattern_expr(args[0], source) || next
      route = Route.new(TS.node_start_row(entry), expr, ref, scope, nested)
      result << route unless nested && route.pattern.nil?
    end
  end
end
