require "../models/endpoint"
require "../utils/c_comments"
require "../utils/top_level_split"
require "./go_callee_extractor"
require "./go_handler_closures"
require "./go_route_extractor_ts"
require "./go_struct_fields"

# Named-handler attribution for the Go adapters' line loops.
#
# Those loops credit every accessor line (`c.Query("x")`) to the most recent
# route above it. That is right for inline closures, but a named handler's
# body (`r.GET("/a", listA)` ... `func listA(c) {...}`) sits below the LAST
# route of the file, so all of its accessors landed on that last route and
# the route that actually names the handler got nothing.
#
# Usage: build one per file from the extracted routes, `claim?` each line
# first (skip the legacy attribution when it returns true), `bind` every
# endpoint with its route, then `each_attribution` once the loop is done
# (the handler may be declared above or below its route).
#
# Every plain handler argument of a route is resolved — middleware too
# (`r.GET("/x", Auth, listX)` binds both bodies), and a middleware factory
# called with no arguments (`RateLimit()`) resolves to the factory body.
# A path-parameter read in that middleware body is credited only to a route
# whose URL has the slot (`:userId`, `{userId}`, …). The handler's own reads
# stay, so `GoEngine.drop_unslotted_path_params` can still keep a param whose
# slot may sit in a prefix that did not resolve.
# Only unambiguous references are claimed; everything else keeps the legacy
# attribution:
#   * a bare `listA` resolves to the one `func listA` in this file;
#   * a selector `h.List` resolves to the one method `List` in this file
#     whose receiver type is the type `h` is declared with here, or, when
#     `h`'s type is not visible in this file, whose receiver is named `h`.
#     A receiver that is an imported package (`handlers.List`) never
#     resolves to a local method;
#   * given a `Scope`, a name not declared in this file is looked up in the
#     other files of its package (same rules), and `pkg.Fn` in the scanned
#     package `pkg` imports. Those bodies are attributed from their own
#     source, since the line loop never walks them;
#   * a function that registers routes itself is never claimed.
#
# A wrapped handler (`guard(func(c) { return listA(c) })`) binds every
# function its text names (`guard`, `listA`), and a bound body's own calls
# bind one hop further (`listA` calling `parseFilter(c)`). Any other body in
# the file that registers no route is claimed and credited to nobody: a
# helper below the last route is not part of that route.
class Noir::GoNamedHandler
  RECEIVER_RE  = /\Afunc\s*\(\s*(?:([A-Za-z_]\w*)\s+)?\*?\s*([A-Za-z_]\w*)/
  REFERENCE_RE = /\A\s*((?:[A-Za-z_]\w*\s*\.\s*)*)([A-Za-z_]\w*)\s*(?:\(\s*\))?\s*\z/
  # An unqualified name in a wrapped handler's text, and an unqualified call
  # in a bound body.
  NAME_RE = /(?<![\w.])[A-Za-z_]\w*/
  CALL_RE = /(?<![\w.])([A-Za-z_]\w*)\s*\(/
  # A function value in a wrapped handler's text: a name or selector that is
  # neither called nor a composite literal (`a.UpdateSubscriber` in
  # `pm(hasID(a.UpdateSubscriber), auth.PermX)`).
  VALUE_REF_RE = /(?<![\w.])((?:[A-Za-z_]\w*\s*\.\s*)*[A-Za-z_]\w*)(?![\w.]|\s*[({.])/
  CLOSURE_ARG  = /\bfunc\s*\(/
  # `recv.Method(` in a body: a call on a receiver.
  RECEIVER_CALL_RE = /(?<![\w.])([A-Za-z_]\w*)\s*\.\s*([A-Za-z_]\w*)\s*\(/
  STRING_LITERAL   = /"(?:[^"\\]|\\.)*"|`[^`]*`/
  # The text after a definition's parameter list when it is a handler: no
  # result (`func(c *gin.Context)`, `func(w, r)`) or an `error` (`func(c
  # echo.Context) error`). A wrapper or factory returns the next handler
  # (`echo.HandlerFunc`, `func(...)`), so it never matches.
  HANDLER_RESULT = /\A\s*(?:error\s*)?\{/

  # Declarations that pin a name's type, scanned once per file (see
  # `declared_types`). Assignments are anchored at a statement start, so the
  # second name of `a, b := &X{}, newY()` is never typed `X`.
  # Group 2 is the type's package qualifier, if any.
  ASSIGNED_TYPE_RE = /(?:\A|[\n;{(])[ \t]*(?:var[ \t]+)?([A-Za-z_]\w*)[ \t]*:?=[ \t]*(?:&[ \t]*)?(?:([A-Za-z_]\w*)\.)?([A-Za-z_]\w*)[ \t]*\{/
  NEW_TYPE_RE      = /(?:\A|[\n;{(])[ \t]*(?:var[ \t]+)?([A-Za-z_]\w*)[ \t]*:?=[ \t]*new\([ \t]*(?:([A-Za-z_]\w*)\.)?([A-Za-z_]\w*)[ \t]*\)/
  # `name *T` as a parameter, receiver, struct field or `var`.
  DECLARED_TYPE_RE = /(?:\A|[\n(,]|\bvar)[ \t]*([A-Za-z_]\w*)[ \t]+\*?(?:([A-Za-z_]\w*)\.)?([A-Za-z_]\w*)/
  # `name := [pkg.]NewT(...)` (or `name, err := ...`): typed by the
  # constructor's declared result, see `constructor_type`.
  CONSTRUCTED_RE = /(?:\A|[\n;{(])[ \t]*(?:var[ \t]+)?([A-Za-z_]\w*)(?:[ \t]*,[ \t]*[A-Za-z_]\w*)*[ \t]*:?=[ \t]*(?:([A-Za-z_]\w*)\.)?([A-Za-z_]\w*)[ \t]*\(/
  # A function's first result when it is a type of its own package: `*T`,
  # `T`, `(*T, error)`.
  RESULT_TYPE_RE = /\Afunc\s+[A-Za-z_]\w*\s*\((?:[^()]|\([^()]*\))*\)\s*\(?\s*\*?\s*([A-Za-z_]\w*)\s*[,){]/

  # Library middleware whose request read lives in a dependency the scan
  # never sees, with that read as the source line the adapters parse:
  # gin's BasicAuth checks the `Authorization` header.
  LIBRARY_READS = {
    {/\Agin\.BasicAuth(?:ForRealm)?\s*\(/, %(c.Request.Header.Get("Authorization"))},
  }

  # A route registration with a path literal (net/http's may lead with a
  # method, `"POST /items"`): the stand-in for the same-file route-row check
  # on a body declared in another file.
  ROUTE_CALL_RE = /(?<!http)\.(?:GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS|Get|Post|Put|Delete|Patch|Head|Options|Any|All|Handle|HandleFunc|Group|Route|Mount)\s*\(\s*"(?:[A-Z]+\s+)?\//

  # Where a handler not declared in the route's own file is looked up.
  # `bodies` covers every scanned package (built per directory on first
  # lookup and memoized, so a package is parsed once per analyzer);
  # `import_dirs` maps a local import path to its directory; `structs`
  # types a struct field a handler is selected through.
  record Scope,
    bodies : Noir::GoCalleeExtractor::LazyPackageBodies,
    import_dirs : Hash(String, String),
    structs : Noir::GoStructFields::Index

  # Test files are left out: an external `foo_test` package in the same
  # directory may reuse a handler's name.
  def self.scope(file_contents : Hash(String, String), import_dirs : Hash(String, String) = Hash(String, String).new) : Scope
    sources = file_contents
    if file_contents.keys.any?(&.ends_with?("_test.go"))
      sources = file_contents.reject { |path, _| path.ends_with?("_test.go") }
    end
    Scope.new(Noir::GoCalleeExtractor::LazyPackageBodies.new(sources), import_dirs, Noir::GoStructFields::Index.new(sources, import_dirs))
  end

  # A body is keyed by its file and first row, so bodies from several files
  # never collide.
  alias Key = Tuple(String, Int32)

  # A top-level declaration occupies a contiguous range. Keep one entry
  # per body, even when the file contains thousands of unrelated lines.
  private record LocalBody, first : Int32, last : Int32, order : Int32, referenced : Bool
  @local_bodies = [] of LocalBody
  getter? local_reads = false
  @refs = Hash(String, Array(Key)).new
  # External bodies already have source text. Split only the body being
  # visited, after the route has actually been bound to an endpoint.
  @lines = Hash(Key, Array(String) | String).new
  @targets = Hash(Key, Array(Endpoint)).new
  # Plain-reference handler text -> the body it names (no one-hop calls).
  @handlers = Hash(String, Key).new
  # Plain-reference handler text -> the definition it names.
  @handler_bodies = Hash(String, Noir::GoCalleeExtractor::FunctionBody).new
  # Reference text, not body identity: the same definition can be reached
  # through a typed receiver and through a receiver-name guess.
  @heuristic_references = Set(String).new
  @heuristic_handlers = Set(String).new
  @heuristic_routes = Set(Tuple(Int32, String)).new
  @selected_types = Hash(String, Tuple(String, String)).new
  @handler_types = Hash(String, Tuple(String, Tuple(String, String))).new
  @route_types = Hash(Int32, Hash(String, Set(Tuple(String, String)))).new
  @global_types = Hash(String, Set(Tuple(String, String))).new
  @declared : Hash(String, Set(String))? = nil
  # `name` -> {package, type} for `name := pkg.T{...}` and the like.
  @qualified_types = Hash(String, Set({String, String})).new
  # `name` -> {package, type} for `name := pkg.NewT(...)`, see
  # `constructor_type`.
  @constructed = Hash(String, Set({String, String})).new
  @receivers = Hash(String, Array(Tuple(Noir::GoCalleeExtractor::FunctionBody, String?, String))).new
  # `.Use` / group middleware each route runs behind, see
  # `TreeSitterGoRouteExtractor#route_middleware`.
  @middleware = Hash(Tuple(Int32, String), Array(String)).new
  # Wrapped handler text -> the definition it answers with.
  @resolved = Hash(String, Noir::GoCalleeExtractor::FunctionBody).new
  # Wrapped handler text -> the reference it answers with (`a.UpdateNote`).
  @handler_names = Hash(String, String).new
  # Handler text -> the row of the closure its factory returns.
  @closure_rows = Hash(String, Int32).new
  # {route row, handler name} -> the call a local of the registering
  # function is bound to (`probe := newProbe(store)` then `Handle(p, probe)`).
  @bound = Hash({Int32, String}, String).new
  # Rows of routes whose handler is a call to a function that registers
  # routes itself (`mux.Handle("/v1/", api.NewHandler())`): a mount.
  @mounts = Set(Int32).new
  # Bodies of middleware arguments (and the helpers they call), not the
  # handler that answers the route. See `mark_middleware_keys`.
  @middleware_keys = Set(Key).new

  # `listA` -> {"", "listA"}, `h.List` -> {"h", "List"}, `RateLimit()` ->
  # {"", "RateLimit"}. Anything else (closures, calls with arguments,
  # wrapped handlers) is not a plain reference, so nil.
  def self.reference(handler : String) : Tuple(String, String)?
    if m = handler.match(REFERENCE_RE)
      {m[1].gsub(/\s+/, "").rchop('.'), m[2]}
    end
  end

  private record BindingLine, row : Int32, text : String
  @binding_index : Tuple(Array(Int32), Hash(String, Array(BindingLine)))? = nil

  # `handler_first`: the handler is the first argument after the path and
  # middleware follows it (Echo's `GET(path, h, m...)`), not the last.
  def initialize(@content : String, @path : String, routes : Array(Noir::TreeSitterGoRouteExtractor::Route), scope : Scope? = nil, @handler_first : Bool = false, middleware_index : Noir::TreeSitterGoRouteExtractor::MiddlewareIndex? = nil,
                 @closures : Noir::GoHandlerClosures::Index? = nil)
    content = @content
    path = @path
    return if routes.empty?
    @middleware = Noir::TreeSitterGoRouteExtractor.route_middleware(content, routes, middleware_index, @closures)
    references = Hash(String, Tuple(String, String)).new
    wrapped = Set(String).new
    routes.each do |r|
      if (name = primary_arg(r)) && name.matches?(/\A[A-Za-z_]\w*\z/) && (expr = local_binding_expr(name, r.line))
        @bound[{r.offset, name}] = expr
      end
      handler_args(r).each do |h|
        if read = LIBRARY_READS.find { |re, _| h.strip.matches?(re) }
          key = {h.strip, -1}
          @lines[key] = [read[1]]
          @refs[h.strip] = [key]
        elsif ref = self.class.reference(h)
          references[h.strip] = ref
        else
          wrapped << h.strip
        end
      end
    end

    functions, methods = Noir::GoCalleeExtractor.collect_top_level_bodies(content, path)
    route_rows = routes.map(&.line).sort!
    aliases = Hash(String, String).new
    aliases_read = false
    dir = File.dirname(path)
    # Names a handler argument selects through (`h` in `h.List`): only
    # their constructor calls are typed.
    qualifiers = Set(String).new
    routes.each { |r| r.handler_args.each { |h| h.scan(/(?<![\w.])([A-Za-z_]\w*)\s*\./) { |m| qualifiers << m[1] } } }
    constructed = Hash(String, Tuple(String, String)?).new
    # `{name, package, type}` for each `name := [pkg.]NewT(...)` in `text`.
    constructed_types = ->(text : String) do
      found = [] of Tuple(String, String, String)
      text.scan(CONSTRUCTED_RE) do |m|
        next unless qualifiers.includes?(m[1])
        package = m[2]? || ""
        unless package.empty? || aliases_read
          aliases.merge!(Noir::GoCalleeExtractor.extract_import_aliases(content))
          aliases_read = true
        end
        type = constructed.put_if_absent("#{package}.#{m[3]}") { constructor_type(package, m[3], functions, methods, dir, aliases, scope) }
        found << {m[1], package, type[1]} if type
      end
      found
    end
    unless qualifiers.empty?
      constructed_types.call(content).each do |name, package, type|
        (@constructed[name] ||= Set(Tuple(String, String)).new) << {package, type}
      end
    end
    # A package variable is in scope too; struct fields and locals in other
    # functions are not. Read just the top-level var declarations once.
    Noir::TreeSitter.parse_go(content) do |root|
      Noir::TreeSitter.each_named_child(root) do |node|
        next unless Noir::TreeSitter.node_type(node) == "var_declaration"
        declaration = Noir::TreeSitter.node_text(node, content).lstrip.lchop("var").lstrip
        {ASSIGNED_TYPE_RE, NEW_TYPE_RE, DECLARED_TYPE_RE}.each do |re|
          declaration.scan(re) do |m|
            (@global_types[m[1]] ||= Set(Tuple(String, String)).new) << {m[2]? || "", m[3]}
          end
        end
        constructed_types.call(declaration).each do |name, package, type|
          (@global_types[name] ||= Set(Tuple(String, String)).new) << {package, type}
        end
      end
    end
    # The selection index below is file-wide: a method's own receiver, or
    # a local in another function, can supply its type by name alone. Only
    # a declaration in scope establishes that link.
    # Function-level lookup ignores shadowing inside nested blocks.
    functions.each_value.chain(methods.each_value.flat_map(&.itself)).each do |fb|
      first = route_rows.bsearch_index { |row| row >= fb.start_row }
      next unless first
      last = fb.start_row + fb.source.count('\n')
      next if route_rows[first] > last
      types = Hash(String, Set(Tuple(String, String))).new
      declarations = fb.source.gsub(/\bvar[ \t]+/, "")
      {ASSIGNED_TYPE_RE, NEW_TYPE_RE, DECLARED_TYPE_RE}.each do |re|
        declarations.scan(re) do |m|
          (types[m[1]] ||= Set(Tuple(String, String)).new) << {m[2]? || "", m[3]}
        end
      end
      constructed_types.call(declarations).each do |name, package, type|
        (types[name] ||= Set(Tuple(String, String)).new) << {package, type}
      end
      while first < route_rows.size && route_rows[first] <= last
        @route_types[route_rows[first]] = types
        first += 1
      end
    end
    spans = Hash(Int32, Range(Int32, Int32)).new
    span_of = ->(fb : Noir::GoCalleeExtractor::FunctionBody) do
      spans[fb.start_row] ||= fb.start_row..(fb.start_row + fb.source.count('\n'))
    end
    registers_routes = ->(fb : Noir::GoCalleeExtractor::FunctionBody) do
      if fb.file_path == path
        span = span_of.call(fb)
        first = route_rows.bsearch { |row| row >= span.begin }
        !!(first && first <= span.end)
      else
        text = @lines[{fb.file_path, fb.start_row}] ||= Noir::CComments.strip(fb.source, raw_quotes: "`", leak_unterminated_tail: true)
        text = text.as(String)
        # The whole-body check avoids allocating lines for ordinary handlers.
        # Keep the per-line check because a match may span a newline.
        text.matches?(ROUTE_CALL_RE) && text.each_line.any?(&.matches?(ROUTE_CALL_RE))
      end
    end
    # A plain function name in this file or, given a scope, its package.
    function_named = ->(name : String, in_dir : String) do
      in_dir == dir ? (functions[name]? || scope.try(&.bodies.functions_for(dir)[name]?)) : scope.try(&.bodies.functions_for(in_dir)[name]?)
    end
    # The bodies `names` resolve to, minus route registrars and `skip`.
    keys_for = ->(names : Array(String), in_dir : String, skip : Key?) do
      names.compact_map do |name|
        fb = function_named.call(name, in_dir)
        next unless fb
        key = {fb.file_path, fb.start_row}
        key unless key == skip || registers_routes.call(fb)
      end
    end

    wrapped.each do |handler|
      keys = keys_for.call(handler.scan(NAME_RE).map(&.[0]).uniq!, dir, nil)
      @refs[handler] = keys.uniq unless keys.empty?
    end

    # The definition a plain reference names, or nil.
    resolve = ->(qualifier : String, name : String) do
      if qualifier.empty?
        functions[name]? || scope.try(&.bodies.functions_for(dir)[name]?)
      elsif !qualifier.includes?('.')
        unless aliases_read
          aliases.merge!(Noir::GoCalleeExtractor.extract_import_aliases(content))
          aliases_read = true
        end
        if import_path = aliases[qualifier]?
          if scope && (import_dir = scope.import_dirs[import_path]?)
            scope.bodies.functions_for(import_dir)[name]?
          end
        else
          methods[name]?.try { |candidates| method_for(qualifier, name, candidates, content, "file") } ||
          scope.try(&.bodies.methods_for(dir)[name]?).try { |candidates| method_for(qualifier, name, candidates, content, "package") } ||
          scope.try { |sc| imported_method(qualifier, name, content, aliases, sc) }
        end
      else
        field_method(qualifier.rpartition('.').last, name, dir, scope)
      end
    end

    # A mount: the handler, or what its wrappers end at
    # (`http.StripPrefix("/v1", api.NewHandler())`), is a call to a function
    # that builds a router and returns it.
    routes.each do |r|
      text = primary_arg(r).try { |arg| @bound[{r.offset, arg}]? || arg } || next
      text = text.gsub(STRING_LITERAL, %(""))
      4.times do
        call = factory_call(text) || break
        qualifier, _, name = call.rpartition('.')
        if (body = resolve.call(qualifier, name)) && builds_router?(body)
          @mounts << r.offset
          break
        end
        open = text.index('(') || break
        text = Noir::TopLevelSplit.split(text[open + 1...-1], ',', Noir::TopLevelSplit::Rules.new).last?.try(&.strip) || break
      end
    end

    # A wrapped handler (`pm(hasID(a.UpdateSubscriber), perm)`,
    # `mw.Gzip()(h.Export)`) answers with the one function value it hands
    # in: a reference that is not called and whose definition is a handler,
    # not another wrapper (see `HANDLER_RESULT`).
    wrapped.each do |handler|
      next if handler.matches?(CLOSURE_ARG)
      found = handler.gsub(STRING_LITERAL, %("")).scan(VALUE_REF_RE).compact_map do |m|
        ref = m[1].gsub(/\s+/, "")
        qualifier, _, name = ref.rpartition('.')
        body = resolve.call(qualifier, name)
        {body, ref} if body && !registers_routes.call(body) && handler_definition?(body)
      end.uniq!(&.[0])
      heuristic = true
      text = handler.gsub(STRING_LITERAL, %(""))
      # A middleware applied to the handler (`mw(store)(newHandler(store))`)
      # answers with what it is applied to.
      # A wrapper around a factory call (`auth(handleRun(svc))`) answers
      # with what the inner factory builds, tried before the wrapper itself.
      3.times do
        break unless found.empty?
        inner = applied_arg(text) || wrapped_call_arg(text)
        {inner, text}.each do |candidate|
          next unless candidate && found.empty?
          next unless call = factory_call(candidate)
          # A handler factory called with arguments (`serveFile("a.html",
          # "text/html")`) answers with the closure it returns, or with the
          # method value it returns (`return http.HandlerFunc(h.serve)`).
          qualifier, _, name = call.rpartition('.')
          body = resolve.call(qualifier, name)
          next if body.nil? || registers_routes.call(body)
          if type = @selected_types["#{qualifier}.#{name}"]?
            @handler_types[handler] = {qualifier, type}
          end
          if returned_closure_row(body)
            found << {body, call}
            heuristic = candidate != handler.gsub(STRING_LITERAL, %("")) || @heuristic_references.includes?("#{qualifier}.#{name}")
          elsif (method = returned_method(body, scope)) && !registers_routes.call(method[0])
            found << method
            heuristic = candidate != handler.gsub(STRING_LITERAL, %("")) || @heuristic_references.includes?("#{qualifier}.#{name}")
          end
        end
        text = inner || break
      end
      next unless found.size == 1
      @resolved[handler], @handler_names[handler] = found.first
      # The wrapper's shape selects this value; its implementation was not
      # followed to establish that it actually serves the request.
      @heuristic_handlers << handler if heuristic
      references[handler] = {"", ""}
    end

    references.each do |handler, (qualifier, name)|
      body = @resolved[handler]? || resolve.call(qualifier, name)
      # A function that registers routes itself is never claimed.
      next if body.nil? || registers_routes.call(body)
      # A factory called with no arguments that returns a handler method
      # value (`fever.NewHandler()` returning `http.HandlerFunc(h.serve)`)
      # answers with that method.
      if handler.ends_with?(')') && !@resolved.has_key?(handler) && (method = returned_method(body, scope))
        body, @handler_names[handler] = method
      end

      key = {body.file_path, body.start_row}
      if type = @selected_types["#{qualifier}.#{name}"]?
        @handler_types[handler] = {qualifier, type}
      end
      @handlers[handler] = key
      @handler_bodies[handler] = body
      returned_closure_row(body).try { |row| @closure_rows[handler] = row }
      if @heuristic_references.includes?("#{qualifier}.#{name}") ||
         (handler.ends_with?(')') && !handler_definition?(body) && !@closure_rows.has_key?(handler))
        @heuristic_handlers << handler
      end
      @direct_refs[handler] = ((@refs[handler]? || [] of Key) + [key]).uniq
      # One hop further: the functions the handler body calls.
      calls = Set(String).new
      body.source.scan(CALL_RE) { |match| calls << match[1] }
      keys = (@refs[handler]? || [] of Key).concat([key]).concat(keys_for.call(calls.to_a, File.dirname(body.file_path), key))
      # ... and the methods it calls on its own receiver (`a.doReset(c)` in
      # `func (a *App) ResetPage(c)`), matched by receiver type.
      if (recv = body.source.match(RECEIVER_RE)) && (recv_name = recv[1]?)
        table = scope.try(&.bodies.methods_for(File.dirname(body.file_path))) || (body.file_path == path ? methods : nil)
        body.source.scan(RECEIVER_CALL_RE) do |m|
          next unless m[1] == recv_name && (candidates = table.try(&.[m[2]]?))
          found = candidates.select { |fb| fb.source.match(RECEIVER_RE).try(&.[2]) == recv[2] }
          next unless found.size == 1
          next if registers_routes.call(found.first)
          keys << {found.first.file_path, found.first.start_row}
        end
      end
      @refs[handler] = keys.uniq
    end

    # Every route-free body must still suppress the legacy line reader.
    # Only referenced bodies can receive a target in bind.
    referenced = Set(Int32).new
    @refs.each_value do |keys|
      keys.each { |file, row| referenced << row if file == path }
    end
    functions.each_value.chain(methods.each_value.flat_map(&.itself)).each do |fb|
      next if registers_routes.call(fb)
      span = span_of.call(fb)
      keep = referenced.includes?(span.begin)
      @local_reads ||= keep
      @local_bodies << LocalBody.new(span.begin, span.end, @local_bodies.size, keep)
    end
    @local_bodies.sort_by! { |body| {body.last, body.first} }
    mark_middleware_keys(routes)
  end

  # The handler argument that answers: the last, or the first with
  # `handler_first`.
  private def primary_arg(route : Noir::TreeSitterGoRouteExtractor::Route) : String?
    (@handler_first ? route.handler_args.first? : route.handler_args.last?).try(&.strip)
  end

  # The handler a function application hands in: `B(y)` in `A(x)(B(y))`.
  # Nil unless the text ends in a call of a call with one argument.
  private def applied_arg(text : String) : String?
    text = text.strip
    return unless text.ends_with?(')')
    depth = 0
    (text.size - 1).downto(0) do |pos|
      case text[pos]
      when ')' then depth += 1
      when '('
        depth -= 1
        next unless depth.zero?
        return unless pos > 0 && text[0, pos].rstrip.ends_with?(')')
        inner = text[pos + 1...-1].strip
        return if inner.empty? || Noir::TopLevelSplit.split(inner, ',', Noir::TopLevelSplit::Rules.new).size != 1
        return inner
      end
    end
  end

  # The one argument of a call that is itself a call: `handleRun(svc)` in
  # `auth(handleRun(svc))`. Nil for anything else.
  private def wrapped_call_arg(text : String) : String?
    factory_call(text) || return
    open = text.index('(') || return
    args = Noir::TopLevelSplit.split(text[open + 1...-1], ',', Noir::TopLevelSplit::Rules.new)
    return unless args.size == 1
    arg = args.first.strip
    arg if factory_call(arg)
  end

  RETURNED_VALUE = /\A\s*return\s+(?:(?:http\s*\.\s*)?HandlerFunc\s*\(\s*)?([A-Za-z_]\w*)\s*\.\s*([A-Za-z_]\w*)\s*\)?\s*\z/

  # The handler method a factory returns as a value (`h := &T{...}` then
  # `return http.HandlerFunc(h.serve)`): the one method `serve` on the type
  # the body declares `h` with, in the factory's package. Nil when the body
  # returns anything else, or several values.
  private def returned_method(body : Noir::GoCalleeExtractor::FunctionBody, scope : Scope?) : Tuple(Noir::GoCalleeExtractor::FunctionBody, String)?
    scope || return
    refs = body.source.lines.compact_map(&.match(RETURNED_VALUE))
    return unless refs.size == 1
    receiver, name = refs.first[1], refs.first[2]
    types = Set(String).new
    {ASSIGNED_TYPE_RE, NEW_TYPE_RE}.each do |re|
      body.source.scan(re) { |m| types << m[3] if m[1] == receiver && m[2]?.nil? }
    end
    return if types.size != 1
    candidates = scope.bodies.methods_for(File.dirname(body.file_path))[name]? || return
    found = candidates.select { |fb| fb.source.match(RECEIVER_RE).try(&.[2]) == types.first }
    return unless found.size == 1 && handler_definition?(found.first)
    {found.first, "#{receiver}.#{name}"}
  end

  # The call expression a local named `name` is bound to above `row`, in
  # the top-level function that holds `row` (`probe := newProbe(store)`).
  # Nil for a closure (see `local_closure_row`) or a statement that does not
  # end on its line.
  private def local_binding_expr(name : String, row : Int32) : String?
    binding_rows(name, row) do |binding|
      code = binding.text.strip
      # `var h http.Handler = http.HandlerFunc(admin)`.
      code = code.lchop("var").lstrip.sub(/\A(#{Regex.escape(name)})\s+[\w.*\[\]]+\s*=/, "\\1 =") if code.starts_with?("var ")
      next unless code.starts_with?(name)
      rest = code[name.size..].lstrip
      next if !rest.starts_with?(":=") && (!rest.starts_with?('=') || rest.starts_with?("=="))
      expr = rest.lchop(":=").lchop('=').strip
      return if expr.matches?(CLOSURE_HANDLER) || !expr.matches?(/\A[\w.]+\s*\(/)
      return unless expr.count('(') == expr.count(')') && expr.ends_with?(')')
      # `h = withAuth(h)` wraps the earlier binding of `h`: that one names
      # the handler.
      next if expr.matches?(/[(,]\s*#{Regex.escape(name)}\s*\)\z/)
      return expr
    end
  end

  # The callee of a handler argument that is one call and nothing else
  # (`serveFile("a", b)`, `h.Page("x")`), or nil.
  private def factory_call(handler : String) : String?
    m = handler.match(/\A((?:[A-Za-z_]\w*\s*\.\s*)*[A-Za-z_]\w*)\s*\(/) || return
    depth = 0
    (m.end - 1...handler.size).each do |pos|
      char = handler[pos]
      depth += 1 if char == '('
      next unless char == ')'
      depth -= 1
      return pos == handler.size - 1 ? m[1].gsub(/\s+/, "") : nil if depth.zero?
    end
  end

  RETURNED_CLOSURE = /\A\s*return\s+(?:(?:http\s*\.\s*)?HandlerFunc\s*\(\s*)?func\s*\(/

  ROUTER_RETURN = /^\s*return\s+(.+?)\s*$/m

  # Whether `body` registers routes on a router it returns, bare or
  # wrapped (`mux := http.NewServeMux(); mux.HandleFunc("GET /x", h);
  # return cors(mux)`), not merely calls something with a path
  # (`http.Get("/upstream")`).
  private def builds_router?(body : Noir::GoCalleeExtractor::FunctionBody) : Bool
    source = Noir::CComments.strip(body.source, raw_quotes: "`", leak_unterminated_tail: true)
    source.scan(ROUTER_RETURN).any? do |m|
      returned = m[1]
      4.times do
        break unless returned.ends_with?(')') && (open = returned.index('(')) && returned[0, open].matches?(/\A[\w.\s]+\z/)
        returned = Noir::TopLevelSplit.split(returned[open + 1...-1], ',', Noir::TopLevelSplit::Rules.new).last?.try(&.strip) || break
      end
      returned.matches?(/\A[A-Za-z_]\w*\z/) &&
        source.matches?(/(?<![\w.])#{Regex.escape(returned)}\s*\.\s*(?:Handle|HandleFunc|GET|POST|PUT|DELETE|PATCH|Get|Post|Put|Delete|Patch|Any|Group|Route|Mount)\s*\(\s*"/)
    end
  end

  # The row of the one closure a handler factory returns (`func serveFile(
  # ...) gin.HandlerFunc { ...; return func(ctx *gin.Context) {...} }`):
  # that closure serves the request. Nil for a handler itself, or a body
  # that returns no closure or several.
  private def returned_closure_row(body : Noir::GoCalleeExtractor::FunctionBody) : Int32?
    return if handler_definition?(body)
    row = nil
    body.source.each_line.with_index do |line, idx|
      next unless line.matches?(RETURNED_CLOSURE)
      return if row
      row = body.start_row + idx
    end
    row
  end

  # Whether `body` is declared as a handler: it takes parameters and
  # returns nothing or an `error` (see `HANDLER_RESULT`).
  private def handler_definition?(body : Noir::GoCalleeExtractor::FunctionBody) : Bool
    source = body.source
    groups = source.lstrip.lchop("func").lstrip.starts_with?('(') ? 2 : 1
    depth = 0
    seen = 0
    open = 0
    source.each_char_with_index do |char, pos|
      if char == '('
        open = pos if depth.zero?
        depth += 1
      elsif char == ')'
        depth -= 1
        next unless depth.zero?
        seen += 1
        next unless seen == groups
        return !source[open + 1...pos].blank? && source[pos + 1, 32].matches?(HANDLER_RESULT)
      end
    end
    false
  end

  # The one method in `candidates` the selector `qualifier.Name` can mean.
  # `table` names the candidate list (this file's or the package's) for
  # the receiver memo.
  private def method_for(qualifier : String,
                         name : String,
                         candidates : Array(Noir::GoCalleeExtractor::FunctionBody),
                         content : String,
                         table : String) : Noir::GoCalleeExtractor::FunctionBody?
    receivers = @receivers["#{table}:#{name}"] ||= candidates.compact_map do |fb|
      if m = fb.source.match(RECEIVER_RE)
        {fb, m[1]?, m[2]}
      end
    end
    types = declared_types(qualifier, content)
    found = nil
    found_type = ""
    receivers.each do |fb, recv_name, recv_type|
      next unless types.empty? ? recv_name == qualifier : types.includes?(recv_type)
      return if found
      found = fb
      found_type = recv_type
    end
    if found
      @heuristic_references << "#{qualifier}.#{name}" if types.empty?
      @selected_types["#{qualifier}.#{name}"] = {"", found_type}
    end
    found
  end

  # The method `name` of the struct a local value is declared with when that
  # type lives in an imported package (`h := api.UserAPI{...}` then
  # `h.Create` -> `func (a *UserAPI) Create` in the package `api` names).
  # Nil unless exactly one definition matches.
  private def imported_method(qualifier : String, name : String, content : String,
                              aliases : Hash(String, String), scope : Scope) : Noir::GoCalleeExtractor::FunctionBody?
    declared_types(qualifier, content)
    found = nil
    @qualified_types[qualifier]?.try &.each do |(package, type)|
      import_dir = aliases[package]?.try { |import_path| scope.import_dirs[import_path]? } || next
      scope.bodies.methods_for(import_dir)[name]?.try &.each do |fb|
        next unless fb.source.match(RECEIVER_RE).try(&.[2]) == type
        return if found && found != fb
        found = fb
        @selected_types["#{qualifier}.#{name}"] = {package, type}
      end
    end
    found
  end

  # The type a constructor `package.function` (or a function of this
  # package) declares as its first result, when that type has methods in
  # the constructor's package: an interface result has none, so a name it
  # returns stays untyped. Nil when the function is not in the scan.
  private def constructor_type(package : String, function : String,
                               functions : Hash(String, Noir::GoCalleeExtractor::FunctionBody),
                               methods : Hash(String, Array(Noir::GoCalleeExtractor::FunctionBody)),
                               dir : String, aliases : Hash(String, String), scope : Scope?) : Tuple(String, String)?
    if package.empty?
      body = functions[function]? || scope.try(&.bodies.functions_for(dir)[function]?)
      table = scope.try(&.bodies.methods_for(dir)) || methods
    else
      scope || return
      type_dir = aliases[package]?.try { |import_path| scope.import_dirs[import_path]? } || return
      body = scope.bodies.functions_for(type_dir)[function]?
      table = scope.bodies.methods_for(type_dir)
    end
    type = body.try(&.source.match(RESULT_TYPE_RE)).try(&.[1]) || return
    has_methods = table.each_value.any? { |list| list.any? { |fb| fb.source.match(RECEIVER_RE).try(&.[2]) == type } }
    {package, type} if has_methods
  end

  # The method `name` on the type of the struct field `field` the package
  # at `dir` declares (`s.handlers.User.List` -> `User *handler.UserHandler`).
  # Nil unless exactly one definition matches.
  private def field_method(field : String, name : String, dir : String, scope : Scope?) : Noir::GoCalleeExtractor::FunctionBody?
    scope || return
    found = nil
    scope.structs.field_types(dir, field).each do |(type_dir, type)|
      scope.bodies.methods_for(type_dir)[name]?.try &.each do |fb|
        next unless fb.source.match(RECEIVER_RE).try(&.[2]) == type
        return if found && found != fb
        found = fb
      end
    end
    found
  end

  # Type names `name` is declared with in this file: `name := &T{}`,
  # `var name = T{}`, `name := new(T)`, `name *T` (parameter, field or
  # `var`), and a method receiver `(name *T)`. Empty when none is visible.
  # The whole file is indexed on first use, so each lookup is O(1).
  private def declared_types(name : String, content : String) : Set(String)
    declared = @declared ||= begin
      index = Hash(String, Set(String)).new
      {ASSIGNED_TYPE_RE, NEW_TYPE_RE, DECLARED_TYPE_RE}.each do |re|
        content.scan(re) do |m|
          (index[m[1]] ||= Set(String).new) << m[3]
          (@qualified_types[m[1]] ||= Set({String, String}).new) << {m[2], m[3]} if m[2]?
        end
      end
      @constructed.each do |local, types|
        types.each do |(package, type)|
          (index[local] ||= Set(String).new) << type
          (@qualified_types[local] ||= Set({String, String}).new) << {package, type} unless package.empty?
        end
      end
      index
    end
    declared[name]? || Set(String).new
  end

  # Top-level bodies can share a line at a semicolon. Preserve the old
  # last-writer priority on that boundary, including methods after functions.
  def claim?(index : Int32, line : String) : Bool
    i = @local_bodies.bsearch_index { |span| span.last >= index } || return false
    body = @local_bodies[i]
    return false if body.first > index
    while body.last == index && (other = @local_bodies[i + 1]?) && other.first <= index
      body = other if other.order > body.order
      i += 1
    end
    if body.referenced
      (@lines[{@path, body.first}] ||= [] of String).as(Array(String)) << line
    end
    true
  end

  # The route's handler resolved to its definition: the *last* handler
  # argument, which is the one that answers (everything before it is
  # middleware), or the first one with `handler_first`. A wrapped handler
  # names the function value it hands in. An inline closure there is the handler, named `closure` at
  # the line it starts on; a middleware before a closure is never promoted,
  # since `route.GET("/home", CookieTool(), func(c) {...})` is not handled
  # by CookieTool. A bare name bound to a closure in the registering
  # function (`isLive := func(c *gin.Context) {...}`) names that closure.
  # The definition the route's handler resolves to (see `handler_for`), for
  # reading its request params; nil for an inline closure.
  def handler_body(route : Noir::TreeSitterGoRouteExtractor::Route) : Noir::GoCalleeExtractor::FunctionBody?
    name = primary_arg(route) || return
    @handler_bodies[@bound[{route.offset, name}]? || name]?
  end

  def handler_for(route : Noir::TreeSitterGoRouteExtractor::Route) : Handler?
    name = primary_arg(route) || return
    route_key = {route.offset, name}
    if closure = @closures.try(&.[route_key]?)
      @heuristic_routes << route_key
      return Handler.new(name, @path, closure.row + 1)
    end
    if bound = @bound[route_key]?
      name = bound
    end
    if name.matches?(CLOSURE_HANDLER)
      row = route.handler_row || return
      return Handler.new("closure", @path, row + 1)
    end
    if key = @handlers[name]?
      @heuristic_routes << route_key if @heuristic_handlers.includes?(name) || @bound.has_key?(route_key)
      if link = @handler_types[name]?
        qualifier, type = link
        types = @route_types[route.line]?.try(&.[qualifier]?) || @global_types[qualifier]?
        unless types && types.includes?(type)
          @heuristic_routes << route_key
        end
      end
      return Handler.new(@handler_names[name]? || name, key[0], (@closure_rows[name]? || key[1]) + 1)
    end
    if !@closures && name.matches?(/\A[A-Za-z_]\w*\z/) && (row = local_closure_row(name, route.line))
      @heuristic_routes << route_key
      Handler.new(name, @path, row + 1)
    end
  end

  # Read after handler_for: only a handler that was actually emitted is
  # marked. Keep the prefix claim, and keep nil when nothing was marked.
  # Missing handler references stay unmarked.
  def resolution_for(route : Noir::TreeSitterGoRouteExtractor::Route) : Hash(String, String)?
    marks = route.resolution
    if @heuristic_routes.includes?({route.offset, primary_arg(route) || ""})
      (marks ||= Hash(String, String).new)["handler"] = Endpoint::RESOLUTION_HEURISTIC
    end
    marks
  end

  CLOSURE_HANDLER = /\A\s*func\s*\(/

  # The row of the nearest `name := func(` / `name = func(` above `row`,
  # searched back to the head of the top-level function that holds `row`.
  # The nearest preceding binding is selected by line, including bindings in nested blocks.
  private def local_closure_row(name : String, row : Int32) : Int32?
    binding_rows(name, row) do |binding|
      code = binding.text.lstrip
      next unless code.starts_with?(name)
      rest = code[name.size..].lstrip.lchop(':')
      return binding.row if rest.starts_with?('=') && rest[1..].matches?(CLOSURE_HANDLER)
    end
  end

  # Yields, nearest first, the rows above `row` and below the head of the
  # top-level function holding it that may bind `name` (`name :=`, `name =`,
  # `var name`): the only rows the two walks above act on. The file is
  # indexed once, so a file of many routes is not rescanned per route.
  # Each lookup scans every rebinding of the name. Reassigning it for each route can make the total
  # walk quadratic.
  private def binding_rows(name : String, row : Int32, &)
    heads, by_name = @binding_index ||= begin
      starts = [] of Int32
      rows = Hash(String, Array(BindingLine)).new
      @content.each_line.with_index do |line, idx|
        starts << idx if line.starts_with?("func ") || line.starts_with?("func(")
        next unless line.includes?('=')
        code = line.lstrip
        ident = code[/\A[A-Za-z_]\w*/]? || next
        if ident == "var"
          inner = code.lchop("var").lstrip[/\A[A-Za-z_]\w*/]?
          (rows[inner] ||= [] of BindingLine) << BindingLine.new(idx, line) if inner
        end
        rest = code[ident.size..].lstrip
        (rows[ident] ||= [] of BindingLine) << BindingLine.new(idx, line) if rest.starts_with?(':') || rest.starts_with?('=')
      end
      {starts, rows}
    end
    candidates = by_name[name]? || return
    above = heads.bsearch_index { |h| h >= row } || heads.size
    head = above > 0 ? heads[above - 1] : -1
    upto = candidates.bsearch_index { |binding| binding.row >= row } || candidates.size
    (upto - 1).downto(0) do |i|
      break if candidates[i].row <= head
      yield candidates[i]
    end
  end

  # Whether the route hands its path to a router a called function builds
  # (`mux.Handle("/v1/", api.NewHandler(store))`): that router's own routes
  # are reported, so the mount is not a route.
  def mount?(route : Noir::TreeSitterGoRouteExtractor::Route) : Bool
    @mounts.includes?(route.offset)
  end

  @direct_refs = Hash(String, Array(Key)).new
  @direct_targets = Hash(Key, Array(Endpoint)).new

  def bind(route : Noir::TreeSitterGoRouteExtractor::Route, endpoint : Endpoint)
    return if @refs.empty?
    args = handler_args(route)
    args.flat_map { |h| @direct_refs[h.strip]? || @refs[h.strip]? || [] of Key }.uniq!.each do |key|
      (@direct_targets[key] ||= [] of Endpoint) << endpoint
    end
    args.flat_map { |handler| @refs[handler.strip]? || [] of Key }.uniq!.each do |key|
      (@targets[key] ||= [] of Endpoint) << endpoint
    end
  end

  def registration_args(route : Noir::TreeSitterGoRouteExtractor::Route) : Array(String)
    closures = @closures
    return route.handler_args if !closures || closures.empty?
    route.handler_args.map { |arg| closures[{route.offset, arg}]?.try(&.source) || arg }
  end

  def inline_middleware(route : Noir::TreeSitterGoRouteExtractor::Route)
    @middleware[{route.offset, route.path}]?.try &.select(&.matches?(/\Afunc\s*\(/))
  end

  # The route's handler args behind the middleware it runs after.
  private def handler_args(route : Noir::TreeSitterGoRouteExtractor::Route) : Array(String)
    args = registration_args(route).map { |arg| @bound[{route.offset, arg.strip}]? || arg }
    mw = @middleware[{route.offset, route.path}]?
    mw ? mw + args : args
  end

  # Keys of every argument that is not the handler answering the route:
  # `Auth()` in `users.Get("/", Auth(), listUsers)`, and `.Use` / group
  # middleware. The handler's own body, and the helpers it calls, are not
  # included — a path param read there may belong to a prefix noir could
  # not resolve.
  private def mark_middleware_keys(routes : Array(Noir::TreeSitterGoRouteExtractor::Route))
    routes.each do |route|
      primary = primary_arg(route).try(&.strip)
      primary = @closures.try(&.[{route.offset, primary}]?).try(&.source) || primary if primary
      handler_args(route).each do |arg|
        text = arg.strip
        next if text == primary
        @refs[text]?.try &.each { |key| @middleware_keys << key }
      end
    end
  end

  # Whether `url` has a slot the path parameter `name` reads: `:name`,
  # `{name}` / `{name:re}`, `*name`, `<name>`, or a wildcard read by
  # position (`c.Params("*")`, `"*1"`, `"+"`) or by Beego's names for it.
  # `GoEngine.path_slot?` delegates here.
  def self.path_slot?(url : String, name : String) : Bool
    return true if url.includes?(":#{name}") || url.includes?("{#{name}") || url.includes?("*#{name}") || url.includes?("<#{name}")
    return false unless url.includes?('*') || url.includes?('+')
    name.matches?(/\A[*+]\d*\z/) || {"splat", "path", "ext"}.includes?(name)
  end

  # Fiber `c.Params` / `c.ParamsInt`, gin/echo/hertz `c.Param`, go-zero
  # `PathParam`, net/http `PathValue`, httprouter `ByName`, fasthttp
  # `UserValue`, chi's two-argument `chi.URLParam(r, name)`, mux
  # `Vars(r)["name"]`. Iris's one-argument `URLParam("q")` is a query read
  # and does not match. The name is group 1.
  PATH_READ = /(?:\.(?:ParamsInt|Params|PathParam|PathValue|Param|ByName)\s*\(\s*|\.UserValue\s*\(\s*|\bchi\.URLParam\s*\(\s*[^,]+,\s*|\bVars\s*\([^)]*\)\s*\[\s*)["']([^"']+)["']/

  # Drops path-parameter reads the route's URL does not slot. Other reads on
  # the line (a header, a query) stay.
  private def scrub_unslotted_path_reads(line : String, url : String) : String
    line.gsub(PATH_READ) do |full|
      if (name = $1) && self.class.path_slot?(url, name)
        full
      else
        ""
      end
    end
  end

  # Body-aware readers can check path slots after decoding a key. Keep
  # middleware shared here, including reads that span multiple lines.
  def each_target_body(direct_only : Bool = false, & : String, Array(String), Array(Endpoint), Bool ->)
    @lines.each do |key, body|
      eps = (direct_only ? @direct_targets : @targets)[key]? || next
      lines = body.is_a?(String) ? body.lines : body
      yield key[0], lines, eps, @middleware_keys.includes?(key)
    end
  end

  # Yields each bound body's file and lines with the endpoints routed to it.
  # A middleware body is yielded once per endpoint, with path reads the URL
  # does not slot removed, so a shared `c.Params("userId")` is not a path
  # param of `/v1/users/`.
  def each_bound_body(direct_only : Bool = false, & : String, Array(String), Array(Endpoint) ->)
    each_target_body(direct_only) do |file, lines, eps, middleware|
      if middleware
        eps.each do |ep|
          yield file, lines.map { |line| scrub_unslotted_path_reads(line, ep.url) }, [ep]
        end
      else
        yield file, lines, eps
      end
    end
  end

  # Yields every claimed line with each endpoint routed to its handler.
  def each_attribution(& : String, Endpoint ->)
    each_target_body do |_, lines, eps, middleware|
      lines.each do |line|
        eps.each do |ep|
          yield middleware ? scrub_unslotted_path_reads(line, ep.url) : line, ep
        end
      end
    end
  end
end
