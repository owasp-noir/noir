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

  DEF_HEADER = /^\s*(?:async\s+)?def\s+[A-Za-z_]\w*\s*\(/

  # `{def line, body line range}` of the first `def name(...)` in `lines`.
  def self.function_span(lines : Array(String), name : String) : Tuple(Int32, Range(Int32, Int32))?
    header = /^(\s*)(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/
    start = lines.index(&.matches?(header)) || return
    {start, body_at(lines, start)}
  end

  # The lines of `body` (a function body, or `0...lines.size` for the
  # module) where `name` is that scope's own variable: a nested `def` that
  # assigns `name` binds a local of its own, so its lines are cut out, at
  # any depth. Ranges in source order.
  def self.owned_ranges(lines : Array(String), body : Range(Int32, Int32), name : String) : Array(Range(Int32, Int32))
    assignment = assignment_pattern(name)
    ranges = [] of Range(Int32, Int32)
    start = body.begin
    index = body.begin
    while index < body.end
      unless lines[index]?.try(&.matches?(DEF_HEADER))
        index += 1
        next
      end
      inner_body = body_at(lines, index)
      nested = inner_body.begin...Math.min(inner_body.end, body.end)
      inner = owned_ranges(lines, nested, name)
      binds = inner.any? { |own| own.any? { |line| lines[line].matches?(assignment) } }
      if binds
        ranges << (start...index) if index > start
        start = nested.end
      elsif !nested.empty? && inner != [nested]
        ranges << (start...nested.begin) if nested.begin > start
        ranges.concat(inner)
        start = nested.end
      end
      index = Math.max(nested.end, index + 1)
    end
    ranges << (start...body.end) if body.end > start
    ranges
  end

  # Whether a `def` anywhere in `source` assigns `name` in its body, so
  # the module-level `name` and a function's local are different objects.
  def self.rebound_in_function?(source : String, name : String) : Bool
    source.matches?(/^[ \t]+#{Regex.escape(name)}[ \t]*(?::[^=\n]+)?=(?!=)/m)
  end

  private def self.assignment_pattern(name : String) : Regex
    /^\s*#{Regex.escape(name)}\s*(?::[^=]+)?=(?!=)/
  end

  # Body line range of the `def` at line `start`.
  def self.body_at(lines : Array(String), start : Int32) : Range(Int32, Int32)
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
    (body_start + 1)...body_end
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
