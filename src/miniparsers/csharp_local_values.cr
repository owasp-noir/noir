require "../minilexers/csharp_lexer"

module Noir
  # Reads what a C# name holds from the code (comments removed) around it:
  # its last assignment, the body of an inline string collection, a
  # `static readonly` collection field, a `MapGroup` declaration, and whether
  # any later text may have changed or aliased a collection.
  module CSharpLocalValues
    COLLECTION_HEAD_RE = /\A(?:new\s*(?:[\w.]+\s*(?:<\s*string\s*>)?\s*)?(?:\[\s*(?:\d+\s*)?\]\s*)?(?:\(\s*\)\s*)?)?(?=[\[{])/
    COLLECTION_TYPE    = /(?:string\s*\[\s*\]|[\w.]+\s*<\s*string\s*>)/
    GROUP_PARENT_RE    = /\b([A-Za-z_]\w*)\s*\.\s*MapGroup\s*\(/

    # The text between the brackets of an inline `new[] {…}`,
    # `new List<string> {…}`, `[…]` or `{…}` literal; nil for anything else.
    def self.collection_body(expr : String) : String?
      expr = expr.strip
      head = expr.match(COLLECTION_HEAD_RE) || return
      expr[head.end + 1...-1] if CSharpLexer.new(expr).matching_delimiter(head.end) == expr.size - 1
    end

    # The last `var name = …;` / `T name = …;` declaration in `text`.
    def self.last_declaration(text : String, name : String) : Regex::MatchData?
      text.scan(/(?:\bvar|[\w>\]?])\s+#{Regex.escape(name)}\s*=\s*([^;]+);/).last?
    end

    # The only `static readonly` string collection field `name` in `source`.
    def self.static_field(source : String, name : String) : Regex::MatchData?
      field = /\bstatic\s+readonly\s+#{COLLECTION_TYPE}\s+#{Regex.escape(name)}\s*=\s*([^;]+);/
      source.match(field) if source.scan(field).size == 1
    end

    # The last `name = ….MapGroup(…)…;` assignment in `text`; `[1]` is its
    # right side.
    def self.group_declaration(text : String, name : String) : Regex::MatchData?
      text.scan(/\b#{Regex.escape(name)}\s*=\s*([^;=]*\bMapGroup\s*\([^;]*);/).last?
    end

    # The group variable a `MapGroup` declaration's right side starts from.
    def self.group_parent(right : String) : String?
      right.match(GROUP_PARENT_RE).try(&.[1])
    end

    # Whether `text` names collection `name` (`qualifier.name` when given) anywhere
    # but as the collection of a `foreach` or `ForEach`, so it may be changed
    # or aliased; with `scoped`, also whether it closes the declaring block.
    def self.changed?(text : String, name : String, qualifier : String? = nil, scoped : Bool = true) : Bool
      depth = 0
      return true if scoped && CSharpLexer.new(text).masked_source.each_char.any? { |c| (depth += {'{' => 1, '}' => -1}[c]? || 0) < 0 }
      ref = "\\b#{qualifier.try { |type| "#{Regex.escape(type)}\\s*\\.\\s*" }}#{Regex.escape(name)}\\b"
      loops = text.scan(/\bin\s+#{ref}\s*\)|#{ref}\s*\.\s*ForEach\s*\(/).size
      text.scan(/#{ref}/).size > loops
    end
  end
end
