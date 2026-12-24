require "../ext/tree_sitter/tree_sitter"

module Noir::KotlinStringLiteral
  extend self

  # Read one complete Kotlin quoted token using byte offsets. Raw strings
  # keep their backslashes; ordinary strings skip escaped quotes and decode
  # escapes with the same helper the AST extractors use.
  def read(source : String, start : Int32 = 0) : {String, Int32}?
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
        return {Noir::TreeSitter.unescape(text), i + width}
      end
      i += 1
    end
    nil
  end

  # A literal prefix of a call or concatenation does not describe its value.
  def value(expression : String) : String?
    text = expression.strip
    if literal = read(text)
      return literal[0] if literal[1] == text.bytesize
    end
    nil
  end
end
