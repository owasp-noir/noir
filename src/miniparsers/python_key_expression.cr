# Owned syntax plans for request keys. No tree-sitter node or evaluated
# binding survives parsing. A plan can be reused across scopes and scans.
module Noir::PythonRequestKeys
  enum ExpressionKind
    Literal
    Reference
    Concat
    Join
    Call
    Sequence
    Dictionary
    Index
    MappingKey
    Slice
  end

  class Expression
    # Plans are immutable after construction; leaves need no private array.
    EMPTY_PARTS = [] of Expression

    getter kind : ExpressionKind, text : String, parts : Array(Expression)
    getter keywords : Array(String?)?

    def initialize(@kind, @text = "", @parts = EMPTY_PARTS, @keywords = nil)
    end
  end

  class ExpressionBudget
    @remaining = MAX_SIZE

    def used : Int32
      MAX_SIZE - @remaining
    end

    def take : Bool
      @remaining -= 1
      @remaining >= 0
    end
  end

  record ExpressionPlan, expression : Expression?, nodes : Int32

  class IndexExpression < Expression
    getter index : Int32

    def initialize(@index, target : Expression)
      super(ExpressionKind::Index, parts: [target] of Expression)
    end
  end

  class SliceExpression < Expression
    getter first : Int32?, last : Int32?

    def initialize(@first, @last, target : Expression)
      super(ExpressionKind::Slice, parts: [target] of Expression)
    end
  end

  private MAX_PLANS        =  128
  private MAX_CACHED_NODES = 8192
  private REFERENCE        = /\A[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)*\z/
  private RESERVED         = Set{
    "False", "None", "True", "and", "as", "assert", "async", "await",
    "break", "class", "continue", "def", "del", "elif", "else", "except",
    "finally", "for", "from", "global", "if", "import", "in", "is", "lambda",
    "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with", "yield",
  }
  private RESERVED_COMPONENT = Regex.new("(?:\\A|\\.)(?:#{RESERVED.join('|')})(?:\\.|\\z)")
  @@expression_plans = {} of String => ExpressionPlan
  @@expression_nodes = 0
  @@expression_mutex = Mutex.new
  ExtractionResultCache.register_clearer do
    @@expression_mutex.synchronize do
      @@expression_plans.clear
      @@expression_nodes = 0
    end
    nil
  end

  private def plain_reference?(text : String) : Bool
    return false unless text.matches?(REFERENCE)
    !RESERVED.includes?(text) && (!text.includes?('.') || !text.matches?(RESERVED_COMPONENT))
  end

  private def expression_plan(text : String) : Expression?
    @@expression_mutex.synchronize do
      if cached = @@expression_plans[text]?
        return cached.expression
      end
    end
    source = "(#{text})"
    budget = ExpressionBudget.new
    plan = TS.parse_python(source) do |root|
      next if TS.node_has_error?(root) || TS.named_arg_count(root) != 1
      statement = TS.first_named_arg(root) || next
      node = TS.first_named_arg(statement) || next
      compile_expression(node, source, budget, 0)
    end
    entry = ExpressionPlan.new(plan, plan ? budget.used : 0)
    @@expression_mutex.synchronize do
      if cached = @@expression_plans[text]?
        return cached.expression
      end
      # Bound the entire retained syntax, allowing large valid expressions
      # to displace old plans instead of imposing a small per-key limit.
      while @@expression_plans.size >= MAX_PLANS || @@expression_nodes + entry.nodes > MAX_CACHED_NODES
        _, evicted = @@expression_plans.shift
        @@expression_nodes -= evicted.nodes
      end
      @@expression_plans[text] = entry
      @@expression_nodes += entry.nodes
      entry.expression
    end
  end

  private def reference_name(node : Node, source : String, depth = 0) : String?
    return if depth > 16
    node = TS.unwrap_expression(node)
    case TS.python_node_type(node)
    when "identifier"
      TS.node_text(node, source)
    when "attribute"
      owner = TS.field(node, "object") || return
      name = TS.field(node, "attribute") || return
      head = reference_name(owner, source, depth + 1) || return
      "#{head}.#{TS.node_text(name, source)}"
    end
  end

  private def compile_expression(node : Node, source : String, budget : ExpressionBudget, depth : Int32) : Expression?
    return if depth > 16 || !budget.take
    node = TS.unwrap_expression(node)
    kind = TS.python_node_type(node)
    case kind
    when "identifier", "attribute"
      name = reference_name(node, source) || return
      Expression.new(ExpressionKind::Reference, name)
    when "string"
      return unless supported_text_escapes?(node, source)
      if literal = TreeSitterPythonRouteExtractor.string_literal(node, source)
        Expression.new(ExpressionKind::Literal, literal)
      else
        compile_interpolation(node, source, budget, depth)
      end
    when "binary_operator", "concatenated_string"
      if kind == "binary_operator"
        op = TS.field(node, "operator") || return
        return unless TS.node_text(op, source) == "+"
      end
      parts = [] of Expression
      TS.each_named_arg(node) do |part|
        parts << (compile_expression(part, source, budget, depth + 1) || return)
      end
      Expression.new(ExpressionKind::Concat, parts: parts)
    when "call"
      compile_call(node, source, budget, depth)
    when "list", "tuple", "dictionary"
      parts = [] of Expression
      TS.each_named_arg(node) do |part|
        if kind == "dictionary"
          return unless TS.python_node_type(part) == "pair"
          key = TS.field(part, "key") || return
          value = TS.field(part, "value") || return
          parts << (compile_expression(key, source, budget, depth + 1) || return)
          parts << (compile_expression(value, source, budget, depth + 1) || return)
        else
          parts << (compile_expression(part, source, budget, depth + 1) || return)
        end
      end
      Expression.new(kind == "dictionary" ? ExpressionKind::Dictionary : ExpressionKind::Sequence, parts: parts)
    when "subscript"
      compile_selector(node, source, budget, depth)
    end
  end

  private def supported_text_escapes?(node : Node, source : String) : Bool
    start = LibTreeSitter.ts_node_start_byte(node).to_i
    size = LibTreeSitter.ts_node_end_byte(node).to_i - start
    return true unless source.to_slice[start, size].includes?('\\'.ord.to_u8)
    opener = TS.first_named_arg(node) || return false
    head = TS.node_text(opener, source)
    return true if head.includes?('r') || head.includes?('R')
    TS.each_named_arg(node) do |part|
      next unless TS.python_node_type(part) == "string_content"
      TS.node_text(part, source).scan(TreeSitterPythonRouteExtractor::TEXT_ESCAPE) do |match|
        escape = match[0]
        return false if escape == "\\N"
        next unless escape[1].in?('x', 'u', 'U')
        code = escape[2..].to_i64?(16)
        return false unless code && code <= Char::MAX_CODEPOINT
        return false if (0xD800..0xDFFF).includes?(code)
      end
    end
    true
  end

  private def compile_selector(node, source, budget, depth) : Expression?
    return unless TS.named_arg_count(node) == 2
    # Even one index followed by a comma denotes a tuple in Python.
    LibTreeSitter.ts_node_child_count(node).times do |i|
      child = LibTreeSitter.ts_node_child(node, i.to_u32)
      return if !LibTreeSitter.ts_node_is_named(child) && TS.python_node_type(child) == ","
    end
    target = compile_expression(TS.field(node, "value") || return, source, budget, depth + 1) || return
    subscript = TS.unwrap_expression(TS.field(node, "subscript") || return)
    if target.kind.dictionary?
      key = compile_expression(subscript, source, budget, depth + 1) || return
      return Expression.new(ExpressionKind::MappingKey, parts: [target, key] of Expression)
    end
    if TS.python_node_type(subscript) == "slice"
      bounds = TS.node_text(subscript, source).match(/\A\s*([+-]?\d+)?\s*:\s*([+-]?\d+)?\s*\z/) || return
      first = bounds[1]?.try(&.to_i?)
      last = bounds[2]?.try(&.to_i?)
      return if (bounds[1]? && first.nil?) || (bounds[2]? && last.nil?)
      return SliceExpression.new(first, last, target)
    end
    return unless TS.python_node_type(subscript).in?("integer", "unary_operator")
    text = TS.node_text(subscript, source).gsub(/\s+/, "")
    return unless text.matches?(/\A[+-]?\d+\z/)
    index = text.to_i? || return
    IndexExpression.new(index, target)
  end

  private def compile_call(node, source, budget, depth) : Expression?
    callee = TS.field(node, "function") || return
    args = TS.field(node, "arguments") || return
    if TS.python_node_type(callee) == "attribute" &&
       TS.field(callee, "attribute").try { |name| TS.node_text(name, source) == "join" }
      receiver = TS.field(callee, "object") || return
      separator = compile_expression(receiver, source, budget, depth + 1) || return
      if TS.named_arg_count(args) == 1 && (sequence = TS.first_named_arg(args))
        sequence = TS.unwrap_expression(sequence)
        if TS.python_node_type(sequence).in?("list", "tuple")
          parts = [separator] of Expression
          TS.each_named_arg(sequence) do |part|
            parts << (compile_expression(part, source, budget, depth + 1) || return)
          end
          return Expression.new(ExpressionKind::Join, parts: parts)
        end
      end
    end
    name = reference_name(callee, source) || return
    parts = [] of Expression
    keywords = [] of String?
    saw_keyword = false
    TS.each_named_arg(args) do |arg|
      keyword = nil
      if TS.python_node_type(arg) == "keyword_argument"
        saw_keyword = true
        key = TS.field(arg, "name") || return
        keyword = TS.node_text(key, source)
        arg = TS.field(arg, "value") || return
      elsif saw_keyword
        return
      end
      parts << (compile_expression(arg, source, budget, depth + 1) || return)
      keywords << keyword
    end
    Expression.new(ExpressionKind::Call, name, parts, keywords)
  end

  private def compile_interpolation(node, source, budget, depth) : Expression?
    parts = [] of Expression
    opener = ""
    TS.each_named_arg(node) do |child|
      case TS.python_node_type(child)
      when "string_start"
        opener = TS.node_text(child, source)
        return unless opener.matches?(/\A(?:[fF]|[fF][rR]|[rR][fF])['"]/)
      when "string_content"
        text = TS.node_text(child, source)
        return unless budget.take
        # Collapse doubled braces before escape decoding: two decoded
        # Unicode braces are two literal characters, not one escape.
        text = text.gsub("{{", "{").gsub("}}", "}")
        parts << Expression.new(ExpressionKind::Literal, TreeSitterPythonRouteExtractor.decode_text_content(text, opener))
      when "interpolation"
        return if TS.field(child, "format_specifier")
        if conversion = TS.field(child, "type_conversion")
          return unless TS.node_text(conversion, source) == "!s"
        end
        LibTreeSitter.ts_node_child_count(child).times do |i|
          token = LibTreeSitter.ts_node_child(child, i.to_u32)
          return if !LibTreeSitter.ts_node_is_named(token) && TS.python_node_type(token) == "="
        end
        expression = TS.field(child, "expression") || return
        parts << (compile_expression(expression, source, budget, depth + 1) || return)
      end
    end
    Expression.new(ExpressionKind::Concat, parts: parts)
  end

  private def bounded(value : String?) : String?
    value if value && value.bytesize <= MAX_SIZE
  end

  private def evaluate_plan(plan : Expression, lookup : Lookup, functions : Functions?, depth = 0) : String?
    return if depth > 16
    case plan.kind
    when .literal?
      bounded(plan.text)
    when .reference?
      bounded(lookup.call(plan.text))
    when .concat?
      buffer = String::Builder.new
      plan.parts.each do |part|
        value = evaluate_plan(part, lookup, functions, depth + 1) || return
        return if buffer.bytesize + value.bytesize > MAX_SIZE
        buffer << value
      end
      buffer.to_s
    when .join?
      separator = evaluate_plan(plan.parts.first, lookup, nil, depth + 1) || return
      buffer = String::Builder.new
      plan.parts.each_with_index do |part, i|
        next if i.zero?
        value = evaluate_plan(part, lookup, nil, depth + 1) || return
        return if buffer.bytesize + (i == 1 ? 0 : separator.bytesize) + value.bytesize > MAX_SIZE
        buffer << separator unless i == 1
        buffer << value
      end
      buffer.to_s
    when .call?
      evaluate_helper(plan, lookup, functions, depth) if functions
    when .index?
      evaluate_index(plan.as(IndexExpression), lookup, functions, depth)
    when .mapping_key?
      key = evaluate_plan(plan.parts[1], lookup, functions, depth + 1) || return
      value = nil
      pairs = plan.parts.first.parts
      i = 0
      while i < pairs.size
        name = evaluate_plan(pairs[i], lookup, functions, depth + 1) || return
        item = evaluate_plan(pairs[i + 1], lookup, functions, depth + 1) || return
        value = item if name == key
        i += 2
      end
      value
    when .slice?
      slice = plan.as(SliceExpression)
      value = evaluate_plan(plan.parts.first, lookup, functions, depth + 1) || return
      size = value.size
      first = slice_bound(slice.first || 0, size)
      last = slice_bound(slice.last || size, size)
      value[first, Math.max(last - first, 0)]
    end
  end

  private def slice_bound(index : Int32, size : Int32) : Int32
    index < 0 ? Math.max(size + index, 0) : Math.min(index, size)
  end

  private def evaluate_index(plan : IndexExpression, lookup, functions, depth) : String?
    target = plan.parts.first
    if target.kind.sequence?
      index = plan.index < 0 ? target.parts.size + plan.index : plan.index
      return unless 0 <= index < target.parts.size
      result = nil
      target.parts.each_with_index do |part, i|
        value = evaluate_plan(part, lookup, functions, depth + 1) || return
        result = value if i == index
      end
      result
    else
      value = evaluate_plan(target, lookup, functions, depth + 1) || return
      value[plan.index]?.try(&.to_s)
    end
  end

  private def evaluate_helper(plan, lookup, functions, depth) : String?
    fn = functions.call(plan.text) || return
    return unless plan.parts.size == fn.params.size
    values = {} of String => String
    plan.parts.each_with_index do |part, i|
      if key = plan.keywords.try(&.[i]?)
        return unless fn.params.includes?(key)
      else
        key = fn.params[i]
      end
      return if values.has_key?(key)
      values[key] = evaluate_plan(part, lookup, nil, depth + 1) || return
    end
    lookup_local = Lookup.new do |key|
      values.has_key?(key.partition('.')[0]) ? values[key]? : global(fn.globals, key)
    end
    resolve(fn.expression, lookup_local)
  end
end
