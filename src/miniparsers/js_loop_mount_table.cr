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
    #
    # With `koa`, the body may mount `R.routes()` and a router is any
    # binding assigned once from `new …Router(…)` or an import.
    def expand(source : String, routers : Set(String), *, koa : Bool = false) : Hash(Int32, Array(Mount))
      result = {} of Int32 => Array(Mount)
      return result unless source.includes?(".use")
      return result if !koa && (routers.empty? || !source.matches?(/['"]express['"]/))
      source.scan(FOR_OF_RE) do |m|
        open = source.index('(', m.begin(0)) || next
        close = JSLiteralScanner.find_matching_paren(source, open) || next
        iterable = source[m.end(0)...close].strip
        if entries = iterable.match(ENTRIES_RE)
          table, object = entries[1], true
        else
          table, object = iterable, false
        end
        mounts = table_mounts(source, table, object, m.begin(0), routers, koa) || next
        receiver = loop_use_receiver(source, close + 1, m[1], m[2], table, arrow: false, koa: koa) || next
        result[receiver] = mounts
      end
      source.scan(FOR_EACH_RE) do |m|
        object = !m[1]?.nil?
        table = m[1]? || m[2]
        mounts = table_mounts(source, table, object, m.begin(0), routers, koa) || next
        receiver = loop_use_receiver(source, m.end(0), m[3], m[4], table, arrow: true, koa: koa) || next
        result[receiver] = mounts
      end
      result
    end

    # The entries of `table` (an inline literal or a certain `const`), or
    # nil when any entry is not a plain prefix paired with a certain router.
    private def table_mounts(source : String, table : String, object : Bool, loop_at : Int32,
                             routers : Set(String), koa : Bool = false) : Array(Mount)?
      literal = table.matches?(IDENT_RE) ? const_literal(source, table, loop_at) : table
      return unless literal
      return unless literal.starts_with?(object ? '{' : '[') && literal.ends_with?(object ? '}' : ']')
      parts = TopLevelSplit.split(literal[1...-1], ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
      parts.pop if parts.last? == ""
      return if parts.empty?
      mounts = [] of Mount
      parts.each do |part|
        entry = part.match(object ? OBJECT_ENTRY : ARRAY_ENTRY) || return
        return unless koa ? certain_koa_router?(source, entry[3]) : certain_router?(source, entry[3], routers)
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

    # A koa-router binding assigned once, from `new …Router(…)`, `require(…)`
    # or an import.
    private def certain_koa_router?(source : String, name : String) : Bool
      escaped = Regex.escape(name)
      return false if source.scan(/(?<![\w$.])#{escaped}\s*=(?![=>])/).size > 1
      source.matches?(/(?<![\w$.])(?:const|let|var)\s+#{escaped}\s*=\s*(?:new\s+[\w$.]*Router\s*\(|require\s*\()|\bimport\s+#{escaped}\s+from\b|\bimport\s*\{[^}]*(?<![\w$])#{escaped}\s*[,}][^;]*from\b/)
    end

    # Char position of the receiver when the loop body starting at `from` is
    # exactly one `<receiver>.use(P, R)` call (an arrow body must also close
    # the `forEach(` call right after it).
    private def loop_use_receiver(source : String, from : Int32, key : String, value : String,
                                  table : String, *, arrow : Bool, koa : Bool = false) : Int32?
      return if key == value
      routes = koa ? %q((?:\s*\.\s*routes\s*\(\s*\))?) : ""
      call = /\A\s*(#{IDENT})\s*\.\s*use\s*\(\s*#{Regex.escape(key)}\s*,\s*#{Regex.escape(value)}#{routes}\s*\)/
      m, at = single_call_body(source, from, call, arrow) || return
      m[1].in?(key, value, table) ? nil : at
    end

    # The loop body starting at `from` when it is exactly one statement
    # matching `call`, with the char position of its first group. An
    # `open_call` match ends at a call's `(`, and the statement runs to its
    # matching `)`.
    private def single_call_body(source : String, from : Int32, call : Regex, arrow : Bool,
                                 open_call : Bool = false) : Tuple(Regex::MatchData, Int32)?
      start = from
      while start < source.size && source[start].whitespace?
        start += 1
      end
      if source[start]? == '{'
        close = JSLiteralScanner.find_matching_brace(source, start) || return
        body = source[(start + 1)...close]
        m = body.match(call) || return
        stop = open_call ? (JSLiteralScanner.find_matching_paren(body, m.end(0) - 1) || return) + 1 : m.end(0)
        return unless body[stop..].matches?(/\A\s*;?\s*\z/)
        return if arrow && !source[(close + 1)..].matches?(/\A\s*\)/)
        {m, start + 1 + m.begin(1)}
      else
        rest = source[start..]
        m = rest.match(call) || return
        stop = open_call ? (JSLiteralScanner.find_matching_paren(rest, m.end(0) - 1) || return) + 1 : m.end(0)
        return unless rest[stop..].matches?(arrow ? /\A\s*\)/ : /\A[ \t]*(?:;|\r?\n|\z)/)
        {m, start + m.begin(1)}
      end
    end

    record Route, method : String, path : String

    ROUTE_VERBS = %w[get post put patch delete del head options all]
    # `for (const e of T) R[e.method](e.path, …)` and `for (const { method,
    # path } of T) R[method](path, …)`.
    FOR_OF_ROUTE_RE = /(?<![\w$.])for\s*\(\s*(?:const|let|var)\s+(?:(#{IDENT})|\{\s*(#{IDENT})\s*,\s*(#{IDENT})\s*\})\s+of\s+/
    # `T.forEach((e) => R[e.method](e.path, …))`.
    FOR_EACH_ROUTE_RE = /(?<![\w$.])(#{IDENT})\s*\.\s*forEach\s*\(\s*(?:\(\s*(#{IDENT})\s*\)|(#{IDENT}))\s*=>\s*/

    # koa-router routes registered by a loop over a literal table of
    # `{ method, path }` objects that nothing else names or mutates, whose
    # body is the single `R[e.method](e.path, …)` call: char position of
    # `R` => the routes, in table order. Any other loop is left alone.
    def expand_routes(source : String) : Hash(Int32, Array(Route))
      result = {} of Int32 => Array(Route)
      return result unless source.includes?("](")
      source.scan(FOR_OF_ROUTE_RE) do |m|
        open = source.index('(', m.begin(0)) || next
        close = JSLiteralScanner.find_matching_paren(source, open) || next
        table = source[m.end(0)...close].strip
        loop_routes(source, table, m.begin(0), close + 1, m[1]?, m[2]?, m[3]?, false, result)
      end
      source.scan(FOR_EACH_ROUTE_RE) do |m|
        loop_routes(source, m[1], m.begin(0), m.end(0), m[2]? || m[3], nil, nil, true, result)
      end
      result
    end

    private def loop_routes(source : String, table : String, loop_at : Int32, body_at : Int32,
                            item : String?, first : String?, second : String?, arrow : Bool,
                            result : Hash(Int32, Array(Route))) : Nil
      literal = table.matches?(IDENT_RE) ? const_literal(source, table, loop_at) : table
      return unless literal && literal.starts_with?('[') && literal.ends_with?(']')
      method_ref, path_ref = if item
                               {"#{Regex.escape(item)}\\s*\\.\\s*(#{IDENT})", "#{Regex.escape(item)}\\s*\\.\\s*(#{IDENT})"}
                             else
                               {"(#{Regex.escape(first.to_s)}|#{Regex.escape(second.to_s)})", "(#{Regex.escape(first.to_s)}|#{Regex.escape(second.to_s)})"}
                             end
      call = /\A\s*(#{IDENT})\s*\[\s*#{method_ref}\s*\]\s*\((?=\s*#{path_ref}\s*[,)])/
      m, at = single_call_body(source, body_at, call, arrow, open_call: true) || return
      return if m[1] == item || m[1] == table
      # Destructuring binds the key names themselves.
      method_key, path_key = m[2], m[3]
      return if method_key == path_key
      parts = TopLevelSplit.split(literal[1...-1], ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip)
      parts.pop if parts.last? == ""
      return if parts.empty?
      routes = [] of Route
      parts.each do |part|
        return unless part.starts_with?('{') && part.ends_with?('}')
        fields = {} of String => String
        TopLevelSplit.split(part[1...-1], ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).each do |field|
          next if field.strip.empty?
          pair = field.strip.match(/\A(#{IDENT})\s*:\s*(['"])([^'"]*)\2\z/) || next
          fields[pair[1]] = pair[3]
        end
        method = fields[method_key]?.try(&.downcase) || return
        path = fields[path_key]? || return
        return unless ROUTE_VERBS.includes?(method) && path.starts_with?('/')
        routes << Route.new(method, path)
      end
      result[at] = routes
    end
  end
end
