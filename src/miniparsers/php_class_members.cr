require "./php_block_parser"

module Noir
  # Public members of a PHP class body, as `PhpBlockParser` reads them off
  # the masked text (strings and comments blanked), so a `public $x` or `{`
  # inside a string or comment cannot fake a member or end the body early.
  # Members of an anonymous class inside a method are that class's, not the
  # outer one's.
  #
  # `prelude` is the source between the previous member and this one with
  # `//`, `#` and `/* */` comments blanked: attributes (`#[Locked]`,
  # `#[ApiRoute(...)]`) and the docblock, which is where annotation-style
  # markers (`@PublicPage`) live. A commented-out attribute is not one.
  module PhpClassMembers
    record Member,
      name : String,
      method : Bool,
      static : Bool,
      readonly : Bool,
      args : Array(String),
      prelude : String,
      line : Int32

    # The members of the class whose body opens at the `{` at `open`.
    def self.each(parser : PhpBlockParser, open : Int32, & : Member ->) : Nil
      klass = parser.path(open).reverse_each.find { |node| node.kind.class? && node.body.begin == open + 1 }
      each(parser, klass) { |member| yield member } if klass
    end

    def self.each(parser : PhpBlockParser, klass : PhpBlockParser::Node, & : Member ->) : Nil
      lexer = parser.lexer
      klass.children.each do |node|
        # Methods and properties (including legacy var declarations)
        # default to public. A restricted setter still allows public reads.
        next unless node.kind.method? || node.kind.property?
        next if node.modifiers.any?(&.in?("private", "protected"))
        start = node.start
        prelude = lexer.prelude(prelude_start(lexer.masked, start, klass.body.begin - 1), start)
        line = lexer.line_at(start)
        static = node.modifiers.includes?("static")
        if node.kind.method?
          args = [] of String
          if head = node.head
            parser.each_declared_variable(head) { |name| args << name }
          end
          yield Member.new(node.name || "", true, static, false, args, prelude, line)
        elsif node.kind.property?
          readonly = klass.modifiers.includes?("readonly") || node.modifiers.includes?("readonly")
          parser.each_declared_variable(node.body) do |name|
            yield Member.new(name, false, static, readonly, [] of String, prelude, line)
          end
        end
      end
    end

    # Back to the end of the previous member (`;` / `}`) or the class's `{`.
    private def self.prelude_start(chars : Array(Char), start : Int32, open : Int32) : Int32
      i = start - 1
      while i > open
        c = chars[i]
        return i + 1 if c == ';' || c == '}' || c == '{'
        i -= 1
      end
      open + 1
    end
  end
end
