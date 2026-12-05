require "set"
require "../utils/top_level_split"
require "../utils/js_literal_scanner"

module Noir
  # Express routers mounted by a loop over a literal prefix table:
  #
  #   const modules = { '/users': users, '/orders': orders };
  #   for (const [prefix, router] of Object.entries(modules)) {
  #     app.use(prefix, router);
  #   }
  #
  # serve exactly what `app.use('/users', users); app.use('/orders', orders)`
  # serves. The loop is expanded only when that is certain: the table is an
  # inline literal or an unexported column-0 `const` named nowhere else in
  # the file, every entry pairs a plain string prefix with a router built
  # from Express in this file and bound once, and the loop body is the
  # single `.use(P, R)` call. Any other loop is left alone.
  module JSLoopMountTable
    extend self

    record Mount, prefix : String, router : String

    IDENT = %q([A-Za-z_$][\w$]*)
    # `for (const [P, R] of …)`; the iterable runs to the header's `)`.
    FOR_OF_RE = /(?<![\w$.])for\s*\(\s*(?:const|let|var)\s*\[\s*(#{IDENT})\s*,\s*(#{IDENT})\s*\]\s*of\s+/
    # `T.forEach(([P, R]) =>` and `Object.entries(T).forEach(([P, R]) =>`.
    FOR_EACH_RE   = /(?<![\w$.])(?:Object\s*\.\s*entries\s*\(\s*(#{IDENT})\s*\)|(#{IDENT}))\s*\.\s*forEach\s*\(\s*\(\s*\[\s*(#{IDENT})\s*,\s*(#{IDENT})\s*\]\s*\)\s*=>\s*/
    ENTRIES_RE    = /\AObject\s*\.\s*entries\s*\(\s*(.*?)\s*\)\z/m
    IDENT_RE      = /\A#{IDENT}\z/
    PREFIX_RE     = %q((['"])(/[\w\-./:]*)\1)
    OBJECT_ENTRY  = /\A#{PREFIX_RE}\s*:\s*(#{IDENT})\z/
    ARRAY_ENTRY   = /\A\[\s*#{PREFIX_RE}\s*,\s*(#{IDENT})\s*\]\z/
    ROUTER_IMPORT = /\bimport\s*\{[^}]*\bRouter\b(?!\s*as\b)[^}]*\}\s*from\s*['"]express['"]|\{[^}]*\bRouter\b(?!\s*:)[^}]*\}\s*=\s*require\s*\(\s*['"]express['"]\s*\)/

    # Char position of each expanded loop's `.use` receiver => its mounts,
    # in table order. `routers` are the bindings the parser built from
    # Express (`express.Router()`, `Router()`).
    def expand(source : String, routers : Set(String)) : Hash(Int32, Array(Mount))
      result = {} of Int32 => Array(Mount)
      return result if routers.empty? || !source.includes?(".use") || !source.matches?(/['"]express['"]/)
      source.scan(FOR_OF_RE) do |m|
        open = source.index('(', m.begin(0)) || next
        close = JSLiteralScanner.find_matching_paren(source, open) || next
        iterable = source[m.end(0)...close].strip
        if entries = iterable.match(ENTRIES_RE)
          table, object = entries[1], true
        else
          table, object = iterable, false
        end
        mounts = table_mounts(source, table, object, m.begin(0), routers) || next
        receiver = loop_use_receiver(source, close + 1, m[1], m[2], table, arrow: false) || next
        result[receiver] = mounts
      end
      source.scan(FOR_EACH_RE) do |m|
        object = !m[1]?.nil?
        table = m[1]? || m[2]
        mounts = table_mounts(source, table, object, m.begin(0), routers) || next
        receiver = loop_use_receiver(source, m.end(0), m[3], m[4], table, arrow: true) || next
        result[receiver] = mounts
      end
      result
    end

    # The entries of `table` (an inline literal or a certain `const`), or
    # nil when any entry is not a plain prefix paired with a certain router.
    private def table_mounts(source : String, table : String, object : Bool, loop_at : Int32,
                             routers : Set(String)) : Array(Mount)?
      literal = table.matches?(IDENT_RE) ? const_literal(source, table, loop_at) : table
      return unless literal
      return unless literal.starts_with?(object ? '{' : '[') && literal.ends_with?(object ? '}' : ']')
      parts = TopLevelSplit.split(literal[1...-1], ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
      parts.pop if parts.last? == ""
      return if parts.empty?
      mounts = [] of Mount
      parts.each do |part|
        entry = part.match(object ? OBJECT_ENTRY : ARRAY_ENTRY) || return
        return unless certain_router?(source, entry[3], routers)
        mounts << Mount.new(entry[2], entry[3])
      end
      # A repeated object key keeps only its last value.
      return if object && mounts.map(&.prefix).uniq!.size != mounts.size
      mounts
    end

    # The literal bound by `const name = …` at column 0 before the loop, when
    # `name` occurs nowhere but that declaration and the loop header: never
    # exported, mutated, reassigned or handed anywhere else.
    private def const_literal(source : String, name : String, loop_at : Int32) : String?
      return unless source.scan(/(?<![\w$])#{Regex.escape(name)}(?![\w$])/).size == 2
      decl = source.match(/^const\s+#{Regex.escape(name)}\s*=\s*([\[{])/m) || return
      return unless decl.begin(0) < loop_at
      open = decl.begin(1)
      close = (decl[1] == "{" ? JSLiteralScanner.find_matching_brace(source, open) : JSLiteralScanner.find_matching_bracket(source, open)) || return
      return unless source[(close + 1)..].matches?(/\A[ \t]*(?:;|\r?\n|\z)/)
      source[open..close]
    end

    # A binding declared once from `express.Router()`, `require('express').Router()`
    # or a `Router` imported from express, and never reassigned.
    private def certain_router?(source : String, name : String, routers : Set(String)) : Bool
      return false unless routers.includes?(name)
      escaped = Regex.escape(name)
      return false unless source.scan(/(?<![\w$.])#{escaped}\s*=(?![=>])/).size == 1
      decl = source.match(/(?<![\w$.])(?:const|let|var)\s+#{escaped}\s*=\s*(express\s*\.\s*Router|require\s*\(\s*['"]express['"]\s*\)\s*\.\s*Router|(?:new\s+)?Router)\s*\(/)
      return false unless decl
      decl[1].ends_with?("Router") && !decl[1].includes?('.') ? source.matches?(ROUTER_IMPORT) : true
    end

    # Char position of the receiver when the loop body starting at `from` is
    # exactly one `<receiver>.use(P, R)` call (an arrow body must also close
    # the `forEach(` call right after it).
    private def loop_use_receiver(source : String, from : Int32, key : String, value : String,
                                  table : String, *, arrow : Bool) : Int32?
      return if key == value
      start = from
      while start < source.size && source[start].whitespace?
        start += 1
      end
      call = /\A\s*(#{IDENT})\s*\.\s*use\s*\(\s*#{Regex.escape(key)}\s*,\s*#{Regex.escape(value)}\s*\)/
      if source[start]? == '{'
        close = JSLiteralScanner.find_matching_brace(source, start) || return
        body = source[(start + 1)...close]
        m = body.match(call) || return
        return unless body[m.end(0)..].matches?(/\A\s*;?\s*\z/)
        return if arrow && !source[(close + 1)..].matches?(/\A\s*\)/)
        at = start + 1 + m.begin(1)
      else
        rest = source[start..]
        m = rest.match(call) || return
        return unless rest[m.end(0)..].matches?(arrow ? /\A\s*\)/ : /\A[ \t]*(?:;|\r?\n)/)
        at = start + m.begin(1)
      end
      m[1].in?(key, value, table) ? nil : at
    end
  end
end
