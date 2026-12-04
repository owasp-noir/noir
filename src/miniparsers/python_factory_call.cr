# Text-level helpers for a Python call whose value a function builds
# (`app.include_router(make_router("/v2"))`): the call's callee and
# arguments, and the span and return values of the function it names.
module Noir::PythonFactoryCall
  record Call, callee : String, args : String

  # `name(...)` or `module.name(...)` whose first `(` closes at the end.
  def self.parse_call(expression : String) : Call?
    expr = expression.strip
    head = expr.match(/\A([A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?)\s*\(/) || return
    depth = 0
    in_quote : Char? = nil
    escaped = false
    expr.each_char_with_index do |char, index|
      next if index < head[0].size - 1
      if in_quote
        if escaped
          escaped = false
        elsif char == '\\'
          escaped = true
        elsif char == in_quote
          in_quote = nil
        end
        next
      end
      case char
      when '\'', '"'
        in_quote = char
      when '('
        depth += 1
      when ')'
        depth -= 1
        return unless depth > 0 || index == expr.size - 1
        return Call.new(head[1], expr[head[0].size...index]) if depth == 0
      end
    end
    nil
  end

  # `{def line, body line range}` of the first `def name(...)` in `lines`.
  def self.function_span(lines : Array(String), name : String) : Tuple(Int32, Range(Int32, Int32))?
    header = /^(\s*)(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/
    start = lines.index(&.matches?(header)) || return
    indent = lines[start].size - lines[start].lstrip.size
    body_start = start
    while body_start < lines.size && !lines[body_start].sub(/\s+#.*$/, "").rstrip.ends_with?(':')
      body_start += 1
    end
    body_end = body_start + 1
    while body_end < lines.size
      line = lines[body_end]
      break if !line.blank? && line.size - line.lstrip.size <= indent
      body_end += 1
    end
    {start, (body_start + 1)...body_end}
  end

  # Names a function returns bare (`return router`), in source order.
  def self.returned_names(lines : Array(String), body : Range(Int32, Int32)) : Array(String)
    names = [] of String
    body.each do |index|
      if match = lines[index]?.try(&.match(/^\s*return\s+([A-Za-z_]\w*)\s*(?:#.*)?$/))
        names << match[1]
      end
    end
    names
  end
end
