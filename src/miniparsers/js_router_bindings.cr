require "../utils/js_literal_scanner"
require "../utils/top_level_split"

module Noir
  # Router bindings that a koa-router app passes around by value rather than
  # by mount: a router handed to a helper function,
  #
  #   const bill = new Router({ prefix: '/bill' })
  #   registerBilling(bill)                    // app.js
  #   export function registerBilling(r) { r.get('/invoices/:id', h) }
  #
  # serves the helper's routes on `r` under `/bill`. A binding is a name in
  # a function (or the file) of one file; this module reads, from one file's
  # source, the functions that take a router parameter, the calls that bind
  # one, and the named re-exports a binding is imported through. No file
  # I/O: cross-file linking belongs to the caller.
  module JSRouterBindings
    extend self

    IDENT = %q([A-Za-z_$][\w$]*)

    # A function with its parameter names and the byte span of its body
    # braces. `name` is the one `JSRouteExtractor` keys function prefixes by.
    record FunctionDef, name : String, params : Array(String), body_start : Int32, body_end : Int32 do
      def covers?(pos : Int32) : Bool
        body_start < pos && pos < body_end
      end
    end

    # A call `callee(args…)` at byte `pos`, with its plain-identifier args by
    # position (nil for any other expression).
    record Call, callee : String, args : Array(String?), pos : Int32

    # `const|let|var name = new …Router(…)` at byte `pos`, with its own
    # prefix and the function that scopes it (nil at file level).
    record RouterDecl, name : String, prefix : String, pos : Int32, scope : FunctionDef?

    FUNCTION_RES = [
      /(?<![\w$.])function\s*\*?\s*(#{IDENT})\s*\(/,
      /(?<![\w$.])(?:const|let|var)\s+(#{IDENT})\s*=\s*(?:async\s+)?function\b[^(]*\(/,
      /(?<![\w$.])(?:const|let|var)\s+(#{IDENT})\s*=\s*(?:async\s*)?(?=\(|#{IDENT}\s*=>)/,
    ]
    PARAM_RE         = /\A(#{IDENT})(?:\s*[:=?].*)?\z/m
    ROUTER_DECL_RE   = /(?<![\w$.])(?:const|let|var)\s+(#{IDENT})\s*=\s*new\s+[\w$.]*Router\s*\(/
    CTOR_PREFIX_RE   = /\A\s*\{[^}]*?\bprefix\s*:\s*(['"])([^'"]*)\1/
    PREFIX_CALL_RE   = /(?<![\w$.])(#{IDENT})\s*\.\s*prefix\s*\(\s*(['"])([^'"]*)\2\s*\)/
    CALL_RE          = /(?<![\w$.])(#{IDENT})\s*\(/
    REEXPORT_LIST_RE = /\bexport\s*\{([^}]*)\}\s*from\s*['"]([^'"]+)['"]/
    NOT_CALLEES      = Set{"if", "for", "while", "switch", "catch", "function", "return", "typeof", "new", "await", "require", "import", "super"}

    # Every named function and its parameters. Arrow functions count only
    # with a block body.
    def functions(content : String) : Array(FunctionDef)
      defs = [] of FunctionDef
      FUNCTION_RES.each_with_index do |re, kind|
        arrow = kind == 2
        content.scan(re) do |m|
          at = m.byte_end(0)
          if arrow && content.byte_at?(at) != '('.ord
            # `x = r => {…}`: one bare parameter.
            bare = window(content, at, 256).match(/\A(#{IDENT})\s*=>\s*\{/) || next
            body = at + bare.byte_end(0) - 1
            close = JSLiteralScanner.find_matching_brace_at_byte(content, body) || next
            defs << FunctionDef.new(m[1], [bare[1]], body, close)
            next
          end
          open = arrow ? at : at - 1
          close_paren = JSLiteralScanner.find_matching_paren_at_byte(content, open) || next
          after = window(content, close_paren + 1, 256)
          head = after.match(arrow ? /\A\s*(?::[^{=;]*)?=>\s*\{/ : /\A\s*(?::[^{;]*)?\{/) || next
          body = close_paren + head.byte_end(0)
          close = JSLiteralScanner.find_matching_brace_at_byte(content, body) || next
          params = TopLevelSplit.split(content.byte_slice(open + 1, close_paren - open - 1), ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
            .map { |param| param.strip.match(PARAM_RE).try(&.[1]) || "" }
          params.pop if params.last? == ""
          defs << FunctionDef.new(m[1], params, body, close)
        end
      end
      defs.uniq!(&.body_start)
    end

    # Up to `max` bytes from byte `start`, trimmed to whole chars at both ends.
    private def window(content : String, start : Int32, max : Int32) : String
      start = start.clamp(0, content.bytesize)
      while start < content.bytesize && (content.to_unsafe[start] & 0xC0) == 0x80
        start += 1
      end
      stop = Math.min(start + Math.max(max, 0), content.bytesize)
      while stop > start && stop < content.bytesize && (content.to_unsafe[stop] & 0xC0) == 0x80
        stop -= 1
      end
      content.byte_slice(start, stop - start)
    end

    # The innermost function whose body holds byte `pos`.
    def enclosing(defs : Array(FunctionDef), pos : Int32) : FunctionDef?
      defs.select(&.covers?(pos)).min_by? { |d| d.body_end - d.body_start }
    end

    ROUTER_MEMBERS = %w[get post put patch delete del all head options use route register prefix redirect param]

    # Whether `param` is used as a router in the function: a router member
    # call on it (`r.get(…)`, `r.use(…)`) or handed to one of `helpers`.
    def router_param?(content : String, func : FunctionDef, param : String, helpers : Set(String)) : Bool
      return false if param.empty?
      body = content.byte_slice(func.body_start, func.body_end - func.body_start)
      escaped = Regex.escape(param)
      return true if body.matches?(/(?<![\w$.])#{escaped}\s*\.\s*(?:#{ROUTER_MEMBERS.join('|')})\s*\(/)
      return false if helpers.empty?
      calls(body, helpers).any?(&.args.includes?(param))
    end

    # Calls of the names in `callees`, with their identifier arguments.
    def calls(content : String, callees : Set(String)) : Array(Call)
      result = [] of Call
      return result if callees.empty?
      content.scan(CALL_RE) do |m|
        name = m[1]
        next if NOT_CALLEES.includes?(name) || !callees.includes?(name)
        # A definition (`function f(`, `f(r) {`) is no call.
        start = Math.max(0, m.byte_begin(1) - 16)
        next if window(content, start, m.byte_begin(1) - start).matches?(/function\s*\*?\s*\z/)
        open = m.byte_end(0) - 1
        close = JSLiteralScanner.find_matching_paren_at_byte(content, open) || next
        next if window(content, close + 1, 64).matches?(/\A\s*(?::[^{;]*)?\{/)
        args = TopLevelSplit.split(content.byte_slice(open + 1, close - open - 1), ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
          .map { |arg| arg.strip.matches?(/\A#{IDENT}\z/) ? arg.strip : nil }
        result << Call.new(name, args, m.byte_begin(1))
      end
      result
    end

    # Every `new …Router(…)` binding, with the prefix it starts with
    # (constructor `prefix` or a later `name.prefix('/x')` in its scope).
    def router_decls(content : String, defs : Array(FunctionDef)) : Array(RouterDecl)
      decls = [] of RouterDecl
      content.scan(ROUTER_DECL_RE) do |m|
        args = window(content, m.byte_end(0), 512)
        prefix = args.match(CTOR_PREFIX_RE).try(&.[2]) || ""
        decls << RouterDecl.new(m[1], prefix, m.byte_begin(1), enclosing(defs, m.byte_begin(1)))
      end
      content.scan(PREFIX_CALL_RE) do |m|
        scope = enclosing(defs, m.byte_begin(1))
        decls.each_with_index do |decl, i|
          next unless decl.name == m[1] && decl.scope == scope && decl.prefix.empty?
          decls[i] = decl.copy_with(prefix: m[3])
        end
      end
      decls
    end

    # The declaration of `name` in scope at byte `pos`: the innermost
    # function holding both, else the file-level one.
    def decl_at(decls : Array(RouterDecl), name : String, pos : Int32) : RouterDecl?
      candidates = decls.select { |decl| decl.name == name && (decl.scope.try(&.covers?(pos)) != false) }
      candidates.min_by? { |decl| decl.scope.try { |s| s.body_end - s.body_start } || Int32::MAX }
    end

    # The `{specifier, original name}` a named `export { a as b } from './x'`
    # forwards `name` to, if any.
    def reexport(content : String, name : String) : Tuple(String, String)?
      return unless content.includes?("export")
      content.scan(REEXPORT_LIST_RE) do |m|
        m[1].split(',').each do |item|
          parts = item.strip.split(/\s+as\s+/)
          return {m[2], parts[0]} if (parts[1]? || parts[0]) == name && parts[0] != "default"
        end
      end
      nil
    end

    # The local function name of `export default function name(…)`.
    def default_function(content : String) : String?
      content.match(/\bexport\s+default\s+(?:async\s+)?function\s*\*?\s*(#{IDENT})\s*\(/).try(&.[1])
    end
  end
end
