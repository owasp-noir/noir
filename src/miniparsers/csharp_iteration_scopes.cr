require "../minilexers/csharp_lexer"

module Noir
  # The iteration scopes of a C# source: `foreach (T name in collection)`
  # with a braced or single-statement body, and
  # `collection.ForEach(name => ...)`. Offsets index the lexer's characters;
  # `start` is where the loop (or the `ForEach` receiver) begins, so the
  # collection is read from the text before it. `filtered` is set when the
  # body may skip or stop an iteration (`if`, `continue`, `break`, `return`,
  # `try`, …) outside the parentheses of its calls, so not every element of
  # the collection need reach a statement in it.
  module CSharpIterationScopes
    record Scope, name : String, collection : String, start : Int32, body : Range(Int32, Int32), filtered : Bool = false

    CONTROL_FLOW_RE = /\b(?:if|else|switch|case|continue|break|return|goto|throw|yield|while|do|try|catch)\b/

    FOREACH_RE        = /\bforeach\s*\(/
    FOREACH_HEADER_RE = /\A\s*(?:var|[\w.<>\[\]?]+)\s+([A-Za-z_]\w*)\s+in\s+(\S[\s\S]*?)\s*\z/
    FOR_EACH_RE       = /\.\s*ForEach\s*\(\s*(?:\(\s*(?:[\w.<>\[\]?]+\s+)?([A-Za-z_]\w*)\s*\)|([A-Za-z_]\w*))\s*=>/
    NESTED_HEAD_RE    = /\G(?:foreach|for|while|if|using|lock|fixed)\s*\(/
    CLOSERS           = {')' => '(', ']' => '[', '}' => '{'}

    def self.parse(lexer : CSharpLexer) : Array(Scope)
      scopes = [] of Scope
      masked = lexer.masked_source
      return scopes unless masked.includes?("foreach") || masked.includes?("ForEach")
      code = lexer.code_source
      chars = masked.chars
      masked.scan(FOREACH_RE) do |m|
        close = lexer.matching_delimiter(m.end - 1) || next
        header = code[m.end...close].match(FOREACH_HEADER_RE) || next
        last = body_end(lexer, masked, chars, close + 1) || next
        scopes << Scope.new(header[1], header[2], m.begin, (close + 1)..last, filtered?(masked[(close + 1)..last]))
      end
      masked.scan(FOR_EACH_RE) do |m|
        open = masked.index('(', m.begin) || next
        close = lexer.matching_delimiter(open) || next
        start = receiver_start(chars, m.begin)
        collection = code[start...m.begin].strip
        scopes << Scope.new(m[1]? || m[2], collection, start, open..close, filtered?(masked[open + 1...close])) unless collection.empty?
      end
      scopes
    end

    # Whether the masked loop `body` holds control flow outside any call's
    # parentheses (a handler lambda's own `return` is inside them).
    private def self.filtered?(body : String) : Bool
      while body != (flat = body.gsub(/\([^()]*\)/, " "))
        body = flat
      end
      body.matches?(CONTROL_FLOW_RE)
    end

    # Index of the last character of the loop body starting at or after `pos`.
    private def self.body_end(lexer : CSharpLexer, masked : String, chars : Array(Char), pos : Int32) : Int32?
      while pos < chars.size && chars[pos].whitespace?
        pos += 1
      end
      return if pos >= chars.size
      return lexer.matching_delimiter(pos) if chars[pos] == '{'
      if head = masked.match(NESTED_HEAD_RE, pos)
        close = lexer.matching_delimiter(head.end - 1) || return
        return body_end(lexer, masked, chars, close + 1)
      end
      lexer.statement_end(pos) - 1
    end

    # Where the receiver expression ending before the `.` at `dot` starts:
    # identifiers, member access, generic arguments and bracketed groups.
    private def self.receiver_start(chars : Array(Char), dot : Int32) : Int32
      start = dot
      i = dot - 1
      while i >= 0
        char = chars[i]
        if char.whitespace?
          j = i
          while j >= 0 && chars[j].whitespace?
            j -= 1
          end
          # Only `new T {…}` spans a gap; `return xs` or `} xs` stops at it.
          break unless start == dot || chars[start].in?('{', '(', '[') || new_keyword_end?(chars, j)
          i = j
          next
        elsif opener = CLOSERS[char]?
          depth = 0
          while i >= 0
            depth += 1 if chars[i] == char
            depth -= 1 if chars[i] == opener
            break if depth == 0
            i -= 1
          end
          break if i < 0
        elsif !(char.alphanumeric? || char.in?('_', '.', '<', '>', '?'))
          break
        end
        start = i
        i -= 1
      end
      start
    end

    private def self.new_keyword_end?(chars : Array(Char), j : Int32) : Bool
      j >= 2 && chars[j - 2..j] == ['n', 'e', 'w'] && (j < 3 || !(chars[j - 3].alphanumeric? || chars[j - 3] == '_'))
    end
  end
end
