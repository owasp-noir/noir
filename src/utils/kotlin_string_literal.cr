require "../ext/tree_sitter/tree_sitter"
require "./kotlin_escape"

module Noir::KotlinStringLiteral
  extend self

  # Read one complete Kotlin quoted token using byte offsets. Raw strings
  # keep their backslashes; ordinary strings skip escaped quotes and decode
  # escapes with the same helper the AST extractors use.
  def read(source : String, start : Int32 = 0, *, template : Bool = false) : {String, Int32}?
    bytes = source.to_slice
    return unless 0 <= start < bytes.size && bytes[start] === '"'
    raw = start + 2 < bytes.size && bytes[start + 1] === '"' && bytes[start + 2] === '"'
    width = raw ? 3 : 1
    i = start + width
    while i < bytes.size
      if raw
        if bytes[i] === '"' && i + 2 < bytes.size && bytes[i + 1] === '"' && bytes[i + 2] === '"'
          return {source.byte_slice(start + width, i - start - width), i + width}
        end
      elsif bytes[i] === '\\'
        i += 2
        next
      elsif bytes[i] === '"'
        text = source.byte_slice(start + width, i - start - width)
        # Keep the Kotlin spelling of a literal dollar through every local
        # and cross-file expansion pass. Consume escaped backslashes in
        # pairs so "\\$NAME" still interpolates NAME.
        if template && (text.includes?("\\$") || text.includes?("\\u0024"))
          text = text.gsub(/\\(?:u0024|.)/m) do |escape|
            escape.in?("\\$", "\\u0024") ? LITERAL_DOLLAR : escape
          end
        end
        return {Noir::KotlinEscape.decode(text), i + width}
      end
      i += 1
    end
    nil
  end

  LITERAL_DOLLAR = "${'$'}"

  # Constant tables hold Kotlin templates. Render only at the consumer,
  # after the last opportunity to expand a reference.
  def render(text : String) : String
    text.includes?('$') ? text.gsub(LITERAL_DOLLAR, "$") : text
  end

  def render(text : Nil) : Nil
    nil
  end

  # A literal prefix of a call or concatenation does not describe its value.
  def value(expression : String, *, template : Bool = false) : String?
    text = expression.strip
    if literal = read(text, template: template)
      return literal[0] if literal[1] == text.bytesize
    end
    nil
  end
end
