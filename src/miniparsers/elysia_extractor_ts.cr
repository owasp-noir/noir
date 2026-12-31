require "../utils/url_path"
require "../ext/tree_sitter/tree_sitter"
require "../models/endpoint"
require "./js_callee_extractor"
require "./js_handler_request_fields"
require "./js_handler_resolver"

module Noir
  # Tree-sitter-backed Elysia extractor.
  #
  # Elysia uses a chained-method DSL similar to Hono / Itty:
  #
  # ```
  # const app = new Elysia()
  #     .get('/users', () => ...)
  #     .post('/users', ({ body }) => body)
  #     .get('/users/:id', ({ params }) => params.id)
  #     .group('/api/v1', (app) =>
  #         app
  #             .get('/health', () => 'ok')
  #             .post('/submit', ({ body }) => body)
  #     )
  #     .listen(3000)
  # ```
  #
  # Recognised:
  #
  #   * Verb methods on any chain receiver: `.get` `.post` `.put`
  #     `.delete` `.patch` `.head` `.options` `.all` (the wildcard
  #     verb fans out to GET/POST/PUT/DELETE/PATCH).
  #   * `.group(prefix, fn)` — `fn`'s body is walked with the
  #     prefix joined onto the surrounding scope.
  #   * `.guard(opts, fn)` and `.use(plugin)` — pass-through
  #     wrappers; descend the inner body without changing prefix.
  #   * Handler-body scanning for `query.X`, `headers.X`,
  #     `cookie.X`, and bare `body` access. `params.X` is
  #     intentionally skipped — the URL placeholder already gives
  #     the path Param via the optimizer. Only the handler context
  #     and bindings derived from it contribute request fields.
  #
  # Out of scope for this first cut:
  #
  #   * `.use(somePlugin)` doesn't follow into the plugin file —
  #     a ready-made instance keeps its own prefix. `Linker` follows factories.
  #   * Typed schema (`{ body: t.Object({...}) }`) constraint
  #     synthesis. The `body` Param is emitted but its `value`
  #     stays empty (the schema is a typebox literal).
  #   * `.derive` / `.state` / `.decorate` are pass-through
  #     wrappers conceptually but none of them register routes —
  #     skipping them also skips any inner verb calls. Real-world
  #     usage rarely puts routes inside these blocks.
  module TreeSitterElysiaExtractor
    extend self
    include JSTSAstHelpers

    REQUEST_GROUPS = {"query" => :query, "headers" => :header, "cookie" => :cookie, "body" => :body}

    HTTP_VERB_METHODS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "trace"   => "TRACE",
      "connect" => "CONNECT",
    }

    ALL_VERBS = ["GET", "POST", "PUT", "DELETE", "PATCH"]

    GROUP_METHODS       = Set{"group"}
    TRANSPARENT_METHODS = Set{"guard", "use"}
    FUNCTION_TYPES      = {"arrow_function", "function_expression", "generator_function", "function_declaration"}

    # Route and group paths are written as either a quoted string or a
    # backtick template literal — tree-sitter-javascript emits
    # `template_string` for the latter, and every path gate below accepts
    # both. `decode_string` has always known how to unwrap them; only the
    # call-site gates rejected backticks.

    alias TS = Noir::TreeSitter
    alias Node = LibTreeSitter::TSNode

    # What a name stands for: text, or a flat object. A part that only a mount
    # can tell is a token in the text: `m` the prefix something is mounted
    # under, `a` an argument, `c` the prefix of the instance a call returns, `i`
    # an imported constant. `\u{3}` precedes a default.
    alias Value = String | Hash(String, String)
    alias Frame = Hash(String, {String, Array(Value?)}) # what is mounted => its prefix and arguments
    TOKEN       = /\x01([maci])(\d+)(?:\.([^\x01-\x04.]*))?(?:\.([^\x01-\x04]*))?(?:\x03([^\x01\x02]*))?\x02/
    WHOLE_TOKEN = /\A(\x01[ai][^\x01\x03]*)\x02\z/
    MOUNT       = /\A\x01m(\d+)/
    UNKNOWN     = "\u{4}"
    OMITTED     = "\u{5}"
    GROUPED     = "\u{6}" # follows a group's prefix
    HOST        = "\u{7}" # precedes the prefix of a `new Elysia()`
    MOUNTED     = "\u{b}" # follows the path of a `.mount()`
    SEAM        = '\0'    # between the parts `join_trimmed` puts together
    # `.mount()` cuts its path and its instance's own prefix from the URL, by
    # length. Below any other prefix the mounted routes are not found.
    SERVED_MOUNT   = /\A(?:[\0\x07]*\x07[^\x06\x07:*]*\x0b)+[^\x0b]*\z/
    STATEMENT      = /\Aprogram\z|_(?:statement|declaration|block|clause|case|default)\z/
    LOADED_RE      = /\b(?:import\s*\(|export\s*\*\s*as\s+[\w$]+\s*from\b)\s*['"]([^'"\n]+)['"]/
    MAX_CALL_DEPTH =      16
    MAX_INSTANCES  =   5_000 # per factory
    MAX_MOUNTS     =  50_000 # per scan
    MAX_ROUTES     = 200_000 # per scan
    MAX_TEXT       =   2_048 # bytes of a path

    enum Kind
      Function # returns a plugin when it is called
      Made     # a variable that holds what a call returned
      Ready    # a variable that holds a `new Elysia()`
    end

    # Something that is mounted elsewhere than where it is written. `returns`
    # holds the prefix of each chain a function gives back, `frames` the mounts
    # that can be told, `unplaced?` that there is another one.
    class Factory
      getter defaults = [] of Value?, returns = [] of String?, frames = [] of Frame, kind : Kind
      getter id : String { object_id.to_s }
      getter? async : Bool
      property? unplaced = false

      def initialize(@kind = Kind::Function, @async = false)
      end
    end

    # `at` is where a variable's initializer registers, `chain` where the
    # links after it do, `home` the literal prefix around its declaration.
    record Binding, value : Value | Factory? = nil, at : String? = nil, chain : String? = nil, home : String? = nil

    # `path` is read from literals alone, nil when that loses the route. `at`
    # is the same prefix with every part that can be told, nil when one can't.
    # `mounted` tells that a plugin written here is one that is mounted.
    record Prefix, path : String?, at : String?, scope : Array(Hash(String, Binding)), factory : Factory? = nil, mounted : Bool = false do
      def join(literal : String?, value : Value?) : Prefix
        joined = (base = path) && literal ? Noir::URLPath.join_trimmed(base, literal) : nil
        copy_with(path: joined, at: (prefix = at) && value.is_a?(String) ? "#{prefix}#{SEAM}#{value}" : nil)
      end

      # A new scope, for code a mount of the enclosing factory doesn't reach.
      def nested(factory : Factory? = @factory) : Prefix
        copy_with(at: at.try(&.includes?('\u{1}')) ? nil : at, scope: scope + [{} of String => Binding], factory: factory, mounted: false)
      end

      def find(name : String) : Binding?
        scope.reverse_each { |names| names[name]?.try { |binding| return binding } }
      end
    end

    # A mount of `callee`, at nil when it can't be told where. `named`: not a
    # call, but the callee itself.
    record Call, at : String?, source : Source, callee : Factory | {String, String?}, args = [] of Value?, rest : Value? = nil, named = true

    # What one file holds, for `Linker` to put together with the others.
    class Source
      getter path : String, imports : JSHandlerResolver::Imports, names = {} of String => Binding, assigned = Set(String).new
      getter routes = [] of Route, prefixes = [] of Prefix, calls = [] of Call, index = {} of String? => Factory | Call | Source
      getter exports = {} of String => {String?, String}, stars = [] of String, loaded = [] of String

      def initialize(@path, @imports)
        @index[object_id.to_s] = self
      end
    end

    # Joins the files of a scan. What a factory registers is reported for every
    # mount of it, and where it is written when no mount can be told.
    class Linker
      getter(index : Hash(String?, Factory | Call | Source)) { @files.each_with_object({} of String? => Factory | Call | Source) { |file, all| all.merge!(file.index) } }
      getter(mounts : Hash(String?, Array(Call))) { @files.flat_map(&.calls).group_by(&.at.try(&.[MOUNT, 1]?)) }
      @found = {} of {Source, String, String?} => Factory?
      @stars = {} of Source => Array(Source)
      @mounted = 0
      @reported = 0

      # `loader` gives the module that a specifier names, seen from a path.
      def initialize(@files : Array(Source), &@loader : String, String -> Source?)
      end

      def routes : Array(Array(Route))
        used = @files.flat_map(&.calls).compact_map { |call| factory_of(call) }.to_set
        unplace_unread
        mounts[nil]?.try(&.each { |call| run(call, Frame.new) })
        index.each_value { |made| start(made) if made.is_a?(Factory) && !used.includes?(made) }
        @files.map { |file| file.routes.zip(file.prefixes).flat_map { |route, prefix| paths(prefix).map { |path| route.path = path; route } } }
      end

      # A plugin imported from a module that can't be found may be one of these,
      # and one loaded by `import('./x')` is used in a way that isn't followed.
      private def unplace_unread : Nil
        @files.each do |file|
          file.loaded.each { |specifier| @loader.call(file.path, specifier).try &.names.each_value { |binding| binding.value.as?(Factory).try { |factory| unplace(factory) } } }
        end
        unread = @files.flat_map(&.calls).compact_map do |call|
          name, member = call.callee.as?({String, String?}) || next
          member || call.source.imports[name]?.try(&.[1]) || name unless factory_of(call)
        end.to_set
        return if unread.empty?
        @files.each &.names.each { |name, binding| binding.value.as?(Factory).try { |factory| unplace(factory) if unread.includes?(name) } }
      end

      private def paths(prefix : Prefix) : Array(String)
        written = [prefix.path].compact
        factory = index[prefix.at.try(&.[MOUNT, 1]?)]?.as?(Factory) || return [render(prefix.at, Frame.new) || prefix.path].compact
        whole = render(prefix.at, {factory.id => {"", [] of Value?}}) == prefix.path
        frames = factory.frames
        # An instance that is used keeps its own prefix alone; a mounted one gets another.
        frames = frames.select(&.[factory.id][0].includes?(MOUNTED)) if whole && factory.kind.ready?
        return written if (@reported += frames.size) > MAX_ROUTES
        paths = frames.compact_map { |frame| render(prefix.at, frame) }
        paths.concat(written) if paths.empty? || (whole && (factory.unplaced? || frames.size < factory.frames.size))
        paths.uniq!
      end

      # Nothing mounts `made`: an app, or a plugin nobody uses. What it mounts
      # is told as for an app, without what a call passes to make it.
      private def start(made : Factory) : Nil
        return if made.unplaced?
        frame = {made.id => {"", Array(Value?).new(made.defaults.size, nil)}}
        made.frames << frame unless made.kind.made?
        mounts[made.id]?.try &.each do |call|
          call = call.copy_with(at: call.at.try(&.includes?(SEAM)) ? nil : call.at, args: [] of Value?, rest: nil) if made.kind.made?
          run(call, frame)
        end
      end

      private def run(call : Call, caller : Frame) : Nil
        factory = factory_of(call) || return
        frame = expand(call.at, caller).try { |prefix| frame_for(call, factory, prefix, caller) } if factory.frames.size < MAX_INSTANCES && (@mounted += 1) <= MAX_MOUNTS
        # Elysia calls a plugin given by name itself, and forgets the prefix around it.
        return unplace(factory) if frame.nil? || (factory.kind.function? && call.named) || (factory.async? && frame[factory.id][0].includes?(GROUPED))
        factory.frames << frame
        mounts[factory.id]?.try(&.each { |inner| run(inner, frame) })
      end

      private def unplace(factory : Factory) : Nil
        return if factory.unplaced?
        factory.unplaced = true
        mounts[factory.id]?.try(&.each { |inner| factory_of(inner).try { |made| unplace(made) } })
      end

      private def frame_for(call : Call, factory : Factory, prefix : String, caller : Frame) : Frame?
        return if caller.has_key?(factory.id) || caller.size >= MAX_CALL_DEPTH
        frame = caller.merge({factory.id => {prefix, [] of Value?}})
        factory.defaults.each_with_index do |default, i|
          value = i < call.args.size ? value_of(call.args[i], caller) : call.rest
          frame[factory.id][1] << (value == OMITTED ? value_of(default, frame) : value)
        end
        frame
      end

      private def value_of(value : Value?, frame : Frame) : Value?
        return value.transform_values { |text| value_of(text, frame).as?(String) || UNKNOWN } if value.is_a?(Hash)
        return TOKEN.match(value).try { |token| resolve(token, frame) } if value && value.matches?(WHOLE_TOKEN)
        value.try(&.gsub(TOKEN) { |_, token| resolve(token, frame).as?(String) || return }).try { |text| text if text.bytesize <= MAX_TEXT }
      end

      private def expand(text : String?, frame : Frame) : String?
        value_of(text, frame).as?(String).try { |path| path if path.count("\u{1}\u{4}\u{5}") == 0 && (!path.includes?(MOUNTED) || path.matches?(SERVED_MOUNT)) }
      end

      private def render(text : String?, frame : Frame) : String?
        expand(text, frame).try(&.delete("#{GROUPED}#{HOST}#{MOUNTED}").split(SEAM).reduce { |base, path| Noir::URLPath.join_trimmed(base, path) })
      end

      private def resolve(token : Regex::MatchData, frame : Frame) : Value?
        name, field = token[3]? || "", token[4]?
        case target = index[token[2]]?
        when Source then return imported(target, name, field).as?(Value)
        when Call
          factory = factory_of(target)
          return factory && frame_for(target, factory, "", frame).try { |made| expand(factory.returns[0], made) if factory.returns.size == 1 }
        end
        mount, args = frame[token[2]]? || return
        return mount if token[1] == "m"
        value = args[name.to_i]?
        value = value.is_a?(Hash) ? value.fetch(field, OMITTED) : nil if field
        value == OMITTED ? token[5]? || OMITTED : value
      end

      private def factory_of(call : Call) : Factory?
        target = call.callee
        return target if target.is_a?(Factory)
        @found.put_if_absent({call.source, *target}) { imported(call.source, *target).as?(Factory) }
      end

      # `name`, or `name.member`: of a namespace, or of an object.
      private def imported(file : Source, name : String, member : String?) : Value | Factory?
        specifier, exported = file.imports[name]? || return
        value = @loader.call(file.path, specifier).try { |from| exported(from, exported || member || "default") }
        exported && member ? value.as?(Hash).try(&.[member]?) : value
      end

      private def exported(file : Source, name : String, seen = Set(Source).new) : Value | Factory?
        return unless seen.add?(file)
        specifier, local = file.exports[name]? || {nil, name}
        return file.names[local].value if specifier.nil? && file.names.has_key?(local)
        specifier, local = file.imports[local]? || {nil, local} unless specifier
        return @loader.call(file.path, specifier).try { |from| exported(from, local || "default", seen) } if specifier
        stars = @stars.put_if_absent(file) { file.stars.compact_map { |star| @loader.call(file.path, star) } }
        found = stars.compact_map { |from| exported(from, name, seen) }
        found.first if found.size == 1 && name != "default"
      end
    end

    struct Route
      getter verb : String
      property path : String
      getter line : Int32
      getter? has_body : Bool
      getter query_params : Array(String)
      getter header_params : Array(String)
      getter cookie_params : Array(String)
      getter callees : Array(JSCalleeExtractor::Entry)

      def initialize(@verb, @path, @line, @has_body,
                     @query_params, @header_params, @cookie_params,
                     @callees = [] of JSCalleeExtractor::Entry)
      end
    end

    def extract_routes(source : String, include_callees : Bool = false, path : String = "") : Array(Route)
      Linker.new([scan(source, include_callees, path)]) { nil }.routes.first
    end

    def scan(source : String, include_callees : Bool = false, path : String = "") : Source
      routes = Source.new(path, JSHandlerResolver.imports_of(source, path))
      source.scan(LOADED_RE) { |found| routes.loaded << found[1] }
      Noir::TreeSitter.parse_js_family(source, path) do |root|
        TS.walk(root) do |node|
          next unless TS.node_type(node).in?("assignment_expression", "augmented_assignment_expression", "update_expression")
          TS.walk(part(node, "left", "argument") || next) { |name| routes.assigned << text(name, source) if TS.node_type(name).in?("identifier", "shorthand_property_identifier_pattern") }
        end
        walk(root, source, Prefix.new("", "", [routes.names]), routes, 0, include_callees)
      end
      routes
    end

    # ---- traversal --------------------------------------------------

    # `chained` is set while descending a chain's own links, so the chain
    # head's `new Elysia({ prefix })` is read once, at the outermost call.
    private def walk(node : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool, chained : Bool = false)
      return if depth > Noir::TreeSitter::MAX_AST_DEPTH

      if Noir::TreeSitter.node_type(node) == "call_expression"
        method = chain_method_name(node, source)
        if !chained && route_chain_method?(method)
          outside = prefix
          prefix = prefix.join(constructor_prefix(node, source) || "", nil).copy_with(at: chain_at(node, source, prefix, routes))
        end
        case
        when HTTP_VERB_METHODS.has_key?(method)
          emit_route(node, source, HTTP_VERB_METHODS[method], prefix, routes, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when method == "all"
          ALL_VERBS.each { |verb| emit_route(node, source, verb, prefix, routes, include_callees) }
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when GROUP_METHODS.includes?(method)
          handle_group(node, source, prefix, routes, depth, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when TRANSPARENT_METHODS.includes?(method)
          handle_transparent(node, source, prefix, routes, depth, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        when method == "mount"
          handle_mount(node, source, prefix.copy_with(path: (outside || prefix).path), routes, depth, include_callees)
          walk_chain_predecessor(node, source, prefix, routes, depth, include_callees)
          return
        end
        if method == "listen" && !chained
          held = routes.index[prefix.at.try(&.[MOUNT, 1]?)]?.as?(Factory) if prefix.mounted
          routes.calls << Call.new("", routes, held) if held
          prefix = prefix.copy_with(at: held ? prefix.at : "", mounted: true)
        end
        receiver = part(node, "function").try { |callee| part(callee, "object") }
        if method == "listen" && receiver
          # In `app.onStart(…).listen()` too, `app` is what is served.
          app = receiver
          while callee = part(app, "function")
            app = part(callee, "object") || break
          end
          target(app, source, prefix, routes).try { |served| routes.calls << Call.new("", routes, served) } unless callee
        end
        call = factory_call(node, source, prefix, routes)
        routes.calls << call.copy_with(at: prefix.mounted ? (chained ? prefix.at.try(&.rpartition(SEAM)[0]) : prefix.at) : nil) if call
      else
        case type = TS.node_type(node)
        when "program", "statement_block", "switch_case", "switch_default", "for_statement", "for_in_statement", "catch_clause"
          prefix = declare(node, source, type == "program" ? prefix : prefix.nested, routes)
        when "return_statement"
          items(node).each { |value| return walk_returned(value, source, prefix, routes, depth, include_callees) }
        when "variable_declarator", "export_statement", "function_declaration"
          binding = prefix.scope.last[part(node, "name").try { |name| text(name, source) } || "default"]?
          value = type == "function_declaration" ? node : part(node, "value")
          return walk_function(value, source, prefix, routes, depth, include_callees, binding.try(&.value.as?(Factory))) if value && TS.node_type(value).in?(FUNCTION_TYPES)
          # `const run = app.fetch` is another name of `app`, for a mount to use.
          exported = TS.parent(node).try { |list| TS.parent(list) }.try { |outer| TS.node_type(outer) } == "export_statement"
          return if !exported && value && binding && binding.value.is_a?(Factory) && handler?(value, source)
          # What a module exports is served there only if no other file uses it.
          return if type == "export_statement" && value && TS.node_type(value) == "identifier" && prefix.find(text(value, source)).try(&.value.as?(Factory)).try { |app| !app.kind.function? }
          return walk(value, source, prefix.copy_with(at: binding.try(&.at), mounted: true), routes, depth + 1, include_callees) if value
        when "arrow_function", "function_expression", "generator_function", "generator_function_declaration", "method_definition"
          return walk_function(node, source, prefix, routes, depth, include_callees)
        when "import_statement", "export_clause", "type_query"
          return
        when "identifier", "shorthand_property_identifier", "member_expression"
          callee = target(node, source, prefix, routes)
          routes.calls << Call.new(nil, routes, callee) if callee
          object = part(node, "object").try { |found| target(found, source, prefix, routes) }
          if object && handler?(node, source)
            # `(request) => app.fetch(request)` may be below any prefix.
            called = TS.parent(node).try { |outer| TS.node_type(outer) } == "call_expression"
            routes.calls << Call.new(called ? GROUPED : "", routes, object)
          end
          return if object && !(object.is_a?(Factory) && object.kind.function?)
        end
      end

      # An unrecognised link (`.onError(...)`) keeps the chain going through
      # its receiver, so the links below it don't re-apply the head's prefix;
      # its arguments start fresh.
      link = {"call_expression", "member_expression"}.includes?(Noir::TreeSitter.node_type(node))
      apart = prefix.copy_with(at: TS.node_type(node).matches?(STATEMENT) ? prefix.at : nil, mounted: false)
      Noir::TreeSitter.each_named_child(node) do |child|
        # The name of a function that is called isn't another mount of it.
        walk(child, source, link ? prefix : apart, routes, depth + 1, include_callees, chained: link && chained) unless call
        link, call = false, nil
      end
    end

    # Continue down the chain into the prior link's call_expression
    # — `a.get(...).post(...)` outer has the inner `a.get(...)` as
    # the member_expression's first child.
    private def walk_chain_predecessor(call : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool)
      callee = Noir::TreeSitter.first_named_child(call)
      return unless callee
      return unless Noir::TreeSitter.node_type(callee) == "member_expression"
      inner = Noir::TreeSitter.first_named_child(callee).try { |n| Noir::TreeSitter.unwrap_expression(n) }
      return unless inner
      walk(inner, source, prefix, routes, depth + 1, include_callees, chained: true) if Noir::TreeSitter.node_type(inner) == "call_expression"
    end

    private def route_chain_method?(method : String) : Bool
      HTTP_VERB_METHODS.has_key?(method) || method == "all" ||
        GROUP_METHODS.includes?(method) || TRANSPARENT_METHODS.includes?(method) || method == "mount"
    end

    # The `prefix` option of the `new Elysia({ prefix: '/v1' })` a chain
    # starts from. Iterative, and run once per chain, so long chains stay
    # linear.
    private def constructor_prefix(call : LibTreeSitter::TSNode, source : String) : String?
      node = call
      while Noir::TreeSitter.node_type(node) == "call_expression"
        callee = Noir::TreeSitter.first_named_child(node)
        return unless callee && Noir::TreeSitter.node_type(callee) == "member_expression"
        node = Noir::TreeSitter.first_named_child(callee).try { |n| Noir::TreeSitter.unwrap_expression(n) } || return
      end
      return unless Noir::TreeSitter.node_type(node) == "new_expression"
      ctor = Noir::TreeSitter.field(node, "constructor")
      return unless ctor && Noir::TreeSitter.node_text(ctor, source) == "Elysia"
      options = Noir::TreeSitter.field(node, "arguments").try { |args| Noir::TreeSitter.first_named_arg(args) }.try { |arg| Noir::TreeSitter.unwrap_expression(arg) }
      return unless options && Noir::TreeSitter.node_type(options) == "object"
      Noir::TreeSitter.each_named_child(options) do |pair|
        next unless Noir::TreeSitter.node_type(pair) == "pair"
        key = Noir::TreeSitter.field(pair, "key")
        value = Noir::TreeSitter.field(pair, "value").try { |v| Noir::TreeSitter.unwrap_expression(v) }
        next unless key && value && decode_string(key, source) == "prefix"
        return decode_string(value, source) if {"string", "template_string"}.includes?(Noir::TreeSitter.node_type(value))
      end
      nil
    end

    private def handle_group(call : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool)
      args = arguments_node(call)
      return unless args

      group_path : String? = nil
      group_body : LibTreeSitter::TSNode? = nil
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arg = Noir::TreeSitter.unwrap_expression(arg)
        case Noir::TreeSitter.node_type(arg)
        when "string", "template_string"
          group_path ||= decode_string(arg, source)
        when "arrow_function"
          group_body ||= arg
        else
          refer(arg, source, prefix, routes)
        end
      end
      return unless group_body

      prefix = prefix.join(group_path, read(items(args).first, source, prefix, routes).as?(String).try { |path| path + GROUPED })
      walk_function(group_body, source, prefix, routes, depth, include_callees, callback: true)
    end

    private def handle_transparent(call : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool)
      args = arguments_node(call)
      return unless args
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arg = Noir::TreeSitter.unwrap_expression(arg)
        case Noir::TreeSitter.node_type(arg)
        when "arrow_function"
          # `guard` builds what is in it as an instance of its own.
          inner = chain_method_name(call, source) == "guard" ? prefix.copy_with(at: prefix.at.try { |at| at + HOST }) : prefix
          walk_function(arg, source, inner, routes, depth, include_callees, callback: true)
        else
          # `.use(new Elysia({ prefix: '/admin' }).get(...))` — an inline
          # plugin instance, whose own chain carries its prefix.
          mount(arg, source, prefix, routes, depth, include_callees)
        end
      end
    end

    # `.mount('/x', app.fetch)`: the routes of another instance, below '/x'.
    private def handle_mount(call : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool) : Nil
      args = arguments_node(call).try { |list| items(list) } || return
      path = mount_path(args, source, prefix, routes)
      if path && path.starts_with?(/[\/\x01]/) && (app = mounted_app(args[1], source))
        own = prefix.at.try(&.includes?(HOST)) && !mounted_before?(call, path, source, prefix, routes) ? prefix : prefix.copy_with(at: nil)
        return mount(app, source, own.join(nil, path + MOUNTED).copy_with(path: prefix.path), routes, depth, include_callees)
      end
      args.each do |arg|
        refer(arg, source, prefix, routes)
        walk(arg, source, prefix.copy_with(at: nil, mounted: false), routes, depth + 1, include_callees)
      end
    end

    private def mount_path(args : Array(Node), source : String, prefix : Prefix, routes : Source) : String?
      read(args[0], source, prefix, routes).as?(String).try(&.rchop('*').rchop('/')) if args.size.in?(2, 3)
    end

    # The first of two mounts on one path answers.
    private def mounted_before?(call : Node, path : String, source : String, prefix : Prefix, routes : Source) : Bool
      while call = part(call, "function").try { |callee| part(callee, "object") }
        next unless chain_method_name(call, source) == "mount"
        return true if arguments_node(call).try { |list| mount_path(items(list), source, prefix, routes) } == path
      end
      false
    end

    # The app of `app`, `app.fetch`, `app.handle` or `(request) => app.fetch(request)`.
    private def mounted_app(node : Node, source : String) : Node?
      if TS.node_type(node) == "arrow_function"
        list = TS.field(node, "parameters")
        param = list ? items(list).first?.try { |first| part(first, "pattern") || first } : TS.field(node, "parameter")
        node = part(node, "body") || return
        given = arguments_node(node).try { |args| items(args) } if TS.node_type(node) == "call_expression"
        return unless param && given && given.size == 1 && text(given[0], source) == text(param, source)
        node = part(node, "function") || return
        return unless handler?(node, source)
      end
      node = part(node, "object") || return if handler?(node, source)
      node if TS.node_type(node).in?("identifier", "member_expression", "call_expression")
    end

    private def handler?(node : Node, source : String) : Bool
      TS.node_type(node) == "member_expression" && part(node, "property").try { |name| text(name, source) }.in?("fetch", "handle")
    end

    # Walks what is registered at `prefix`: a chain, a name, or a choice of them.
    private def mount(node : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool) : Nil
      # `app.fetch(request)` gives a response, not an app.
      return walk(node, source, prefix.copy_with(at: nil, mounted: false), routes, depth + 1, include_callees) if part(node, "function").try { |callee| handler?(callee, source) }
      prefix = prefix.copy_with(mounted: true)
      case TS.node_type(node)
      when "array", "await_expression"
        items(node).each { |item| mount(item, source, prefix, routes, depth + 1, include_callees) }
      when "ternary_expression", "binary_expression"
        left = "left" unless part(node, "operator").try { |operator| text(operator, source) } == "&&"
        {"consequence", "alternative", "right", left}.each { |side| part(node, side || next).try { |item| mount(item, source, prefix, routes, depth + 1, include_callees) } }
      when "call_expression", "identifier", "member_expression"
        head, call = chain_head(node, source, prefix, routes) || {node, nil}
        callee = target(head, source, prefix, routes) unless call
        routes.calls << Call.new(prefix.at, routes, callee) if callee
        walk(node, source, prefix, routes, depth + 1, include_callees) if TS.node_type(node) == "call_expression"
      else
        refer(node, source, prefix, routes)
      end
    end

    # Notes the plugins that are named somewhere in `node`, for a use of them
    # that isn't followed.
    private def refer(node : Node, source : String, prefix : Prefix, routes : Source) : Nil
      TS.walk(node) { |name| target(name, source, prefix, routes).try { |callee| routes.calls << Call.new(nil, routes, callee) } }
    end

    private def emit_route(call : Node, source : String, verb : String, prefix : Prefix, routes : Source, include_callees : Bool)
      args = arguments_node(call)
      return unless args

      arguments = [] of LibTreeSitter::TSNode
      Noir::TreeSitter.each_named_arg(args) do |arg|
        arguments << Noir::TreeSitter.unwrap_expression(arg)
      end
      path_arg = arguments.first? || return
      path = decode_string(path_arg, source) if {"string", "template_string"}.includes?(Noir::TreeSitter.node_type(path_arg))
      handler = arguments[1]?
      if handler && !{"arrow_function", "function_expression", "generator_function"}.includes?(Noir::TreeSitter.node_type(handler))
        handler = nil
      end

      full_path = prefix.join(path, read(path_arg, source, prefix, routes))
      line = Noir::TreeSitter.call_name_row(call)

      fields = JSHandlerRequestFields.new(source, REQUEST_GROUPS, handler)
      callees = [] of JSCalleeExtractor::Entry
      callees = JSCalleeExtractor.callees_for_handler_node(handler, source, "") if handler && include_callees
      arguments[1]?.try do |given|
        TS.walk(given) do |name|
          app = part(name, "object").try { |object| target(object, source, prefix, routes) } if handler?(name, source)
          routes.calls << Call.new(GROUPED, routes, app) if app
        end
      end

      routes.prefixes << full_path
      routes.routes << Route.new(verb, full_path.path || "", line, fields.has_body?,
        fields.query_params, fields.header_params, fields.cookie_params, callees)
    end

    # A `callback` is given the instance being built as its first parameter.
    private def walk_function(node : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool, factory : Factory? = nil, callback : Bool = false) : Nil
      instance = Binding.new(chain: prefix.at, home: prefix.path) if callback
      prefix = prefix.nested(factory)
      routes.index[factory.id] = factory if factory
      list = TS.field(node, "parameters")
      (list ? items(list) : [TS.field(node, "parameter")].compact).each_with_index do |param, i|
        pattern, default = part(param, "pattern", "left") || param, part(param, "value", "right")
        factory.defaults << (default ? read(default, source, prefix, routes) : OMITTED) if factory
        bind(pattern, source, prefix, routes, factory && "\u{1}a#{factory.id}.#{i}\u{2}")
        prefix.scope.last[text(pattern, source)] = instance if instance && i == 0
      end
      walk(list, source, prefix, routes, depth + 1, include_callees) if list
      body = arrow_body(node).try { |found| TS.unwrap_expression(found) } || return
      return walk_returned(body, source, prefix, routes, depth, include_callees) if TS.node_type(body) != "statement_block"
      walk(body, source, prefix, routes, depth + 1, include_callees)
    end

    # A caller mounts what a factory returns: an instance or a function plugin.
    private def walk_returned(node : Node, source : String, prefix : Prefix, routes : Source, depth : Int32, include_callees : Bool) : Nil
      factory = prefix.factory || return walk(node, source, prefix.copy_with(at: nil), routes, depth + 1, include_callees)
      prefix = prefix.copy_with(at: "\u{1}m#{factory.id}\u{2}", factory: nil, mounted: true)
      return walk_function(node, source, prefix, routes, depth, include_callees, callback: true) if TS.node_type(node).in?(FUNCTION_TYPES)
      factory.returns << chain_at(node, source, prefix, routes)
      return mount(node, source, prefix, routes, depth, include_callees) if TS.node_type(node).in?("call_expression", "identifier", "member_expression")
      walk(node, source, prefix.copy_with(at: nil), routes, depth + 1, include_callees)
    end

    # What a chain starts from, and the call when that is one of a factory.
    private def chain_head(node : Node, source : String, prefix : Prefix, routes : Source) : {Node, Call?}?
      until (call = factory_call(node, source, prefix, routes)) || TS.node_type(node) != "call_expression"
        node = part(node, "function").try { |callee| part(callee, "object") } || return
      end
      {node, call}
    end

    # Where the links of a chain register, by what it starts from: `new Elysia()`,
    # a factory call, or a variable, unless that is used below another prefix.
    private def chain_at(node : Node, source : String, prefix : Prefix, routes : Source) : String?
      head, call = chain_head(node, source, prefix, routes) || return
      if call
        return unless prefix.mounted
        routes.index[call.args.object_id.to_s] = call
        prefix.join(nil, "\u{1}c#{call.args.object_id}\u{2}").at
      elsif TS.node_type(head) == "new_expression"
        return unless part(head, "constructor").try { |name| text(name, source) } == "Elysia"
        prefix = prefix.copy_with(at: prefix.at.try { |at| at + HOST })
        options = arguments_node(head).try { |args| items(args).first? } || return prefix.at
        options = read(options, source, prefix, routes)
        value = options.is_a?(Hash) ? options.fetch("prefix", "") : member(options, "prefix", "")
        prefix.join(nil, value == OMITTED ? "" : value.try(&.sub(WHOLE_TOKEN, "\\1\u{3}\u{2}"))).at
      else
        prefix.find(text(head, source)).try { |variable| variable.chain if variable.home == prefix.path || (prefix.mounted && prefix.at) }
      end
    end

    # The plugin that `make` or `plugins.make` names, in scope or imported.
    private def target(node : Node, source : String, prefix : Prefix, routes : Source) : (Factory | {String, String?})?
      object = part(node, "object") if TS.node_type(node) == "member_expression"
      return unless TS.node_type(object || node).in?("identifier", "shorthand_property_identifier")
      name = text(object || node, source)
      return object ? nil : prefix.find(name).try(&.value).as?(Factory) if prefix.find(name)
      {name, object && part(node, "property").try { |property| text(property, source) }} if routes.imports.has_key?(name)
    end

    # `make('/x')` or `plugins.make('/x')`.
    private def factory_call(node : Node, source : String, prefix : Prefix, routes : Source) : Call?
      callee = part(node, "function") || return
      return if route_chain_method?(chain_method_name(node, source)) || handler?(callee, source)
      callee = target(callee, source, prefix, routes) || return
      return if callee.is_a?(Factory) && !callee.kind.function?
      args = arguments_node(node).try { |list| items(list) } || [] of Node
      values = args.take_while { |arg| TS.node_type(arg) != "spread_element" }.map { |arg| read(arg, source, prefix, routes) }
      Call.new(prefix.at, routes, callee, values, values.size == args.size ? OMITTED : nil, named: false)
    end

    # Fills the innermost scope with the names a block's statements declare.
    private def declare(block : Node, source : String, prefix : Prefix, routes : Source) : Prefix
      returned, variables = Set(String).new, [] of Node
      part(block, "left", "parameter").try { |names| bind(names, source, prefix, routes, nil) }
      items(block).each do |statement|
        export(statement, source, prefix, routes) if TS.node_type(statement) == "export_statement"
        statement = TS.field(statement, "declaration") || statement
        case type = TS.node_type(statement)
        when "lexical_declaration", "variable_declaration"
          variables.concat(items(statement))
        when "return_statement"
          text(statement, source).match(/\Areturn[\s(]+([\w$]+)/).try { |name| returned << name[1] }
        when "export_statement"
          variables << statement
        when "function_declaration", "class_declaration", "enum_declaration"
          part(statement, "name").try { |name| bind(name, source, prefix, routes, type == "function_declaration" ? function(statement, source) : nil) }
        end
      end
      variables.each do |variable|
        pattern, value = part(variable, "name"), part(variable, "value") || next
        # `imports` holds what `require` gives.
        next if part(value, "function").try { |callee| text(callee, source) } == "require"
        if pattern && handler?(value, source) && (held = part(value, "object").try { |app| prefix.find(text(app, source)) }) && !prefix.scope.last.has_key?(text(pattern, source))
          next prefix.scope.last[text(pattern, source)] = held
        end
        name = pattern ? text(pattern, source) : "default"
        again = prefix.scope.last.has_key?(name)
        bind(pattern, source, prefix, routes, TS.node_type(value).in?(FUNCTION_TYPES) ? function(value, source) : read(value, source, prefix, routes)) if pattern
        next if again || (pattern && !prefix.scope.last.has_key?(name)) || routes.assigned.includes?(name) || !TS.node_type(value).in?("call_expression", "new_expression")
        head, call = chain_head(value, source, prefix, routes) || next
        # `const more = app.get(...)` is `app` itself.
        same = prefix.find(text(head, source)) if call.nil?
        next prefix.scope.last[name] = same if same && same.chain
        factory = prefix.factory || next if returned.includes?(name)
        made = factory || Factory.new(call ? Kind::Made : Kind::Ready)
        own = prefix.copy_with(at: "\u{1}m#{made.id}\u{2}", mounted: true)
        chain = chain_at(value, source, own, routes) || next
        routes.index[made.id] = made
        prefix.scope.last[name] = Binding.new(factory ? nil : made, own.at, chain, prefix.path)
      end
      prefix
    end

    private def function(node : Node, source : String) : Factory
      Factory.new(async: text(node, source).starts_with?("async"))
    end

    private def export(statement : Node, source : String, prefix : Prefix, routes : Source) : Nil
      specifier = part(statement, "source").try { |from| decode_string(from, source) }
      clause = items(statement).first? || return
      if text(statement, source).matches?(/\Aexport\s+default\b/) && (value = part(statement, "value") || part(clause, "name"))
        prefix.scope.last["default"] = Binding.new(function(value, source)) if TS.node_type(value).in?(FUNCTION_TYPES)
        routes.exports["default"] = {nil, text(value, source)} if TS.node_type(value) == "identifier"
      elsif TS.node_type(clause) == "export_clause"
        items(clause).each do |entry|
          name = part(entry, "name") || next
          routes.exports[text(part(entry, "alias") || name, source)] = {specifier, text(name, source)}
        end
      elsif specifier && TS.node_type(clause) == "string"
        routes.stars << specifier
      end
    end

    # Binds the names of `pattern` to what `value` holds. One declared twice, or
    # assigned to anywhere in the file, stands for nothing.
    private def bind(pattern : Node, source : String, prefix : Prefix, routes : Source, value : Value | Factory?, default : String? = nil) : Nil
      name = text(pattern, source)
      case type = TS.node_type(pattern)
      when "identifier", "type_identifier", "shorthand_property_identifier_pattern"
        value = member(value, name, default) if type == "shorthand_property_identifier_pattern"
        prefix.scope.last[name] = Binding.new(prefix.scope.last.has_key?(name) || routes.assigned.includes?(name) ? nil : value)
      when "pair_pattern"
        part(pattern, "value").try { |target| bind(target, source, prefix, routes, member(value, entry_name(pattern, source))) }
      when "object_assignment_pattern"
        left, right = part(pattern, "left") || return, part(pattern, "right") || return
        bind(left, source, prefix, routes, value, read(right, source, prefix, routes).as?(String) || UNKNOWN)
      else
        items(pattern).each { |entry| bind(entry, source, prefix, routes, type == "object_pattern" ? value : nil) }
      end
    end

    private def member(value : Value | Factory?, key : String?, default : String? = nil) : String?
      return if key.nil? || default.try(&.includes?('\u{1}'))
      return value[key]? || default if value.is_a?(Hash)
      "#{value.rchop}.#{key}#{"\u{3}#{default}" if default}\u{2}" if value.is_a?(String) && value.matches?(WHOLE_TOKEN)
    end

    private def entry_name(entry : Node, source : String) : String?
      key = part(entry, "key", "name") || entry
      decode_string(key, source) unless TS.node_type(key).in?("spread_element", "computed_property_name")
    end

    # Reads a path or an options object, nil when it is computed at run time.
    private def read(node : Node, source : String, prefix : Prefix, routes : Source) : Value?
      case TS.node_type(node)
      when "string"                then decode_string(node, source)
      when "string_fragment"       then text(node, source)
      when "escape_sequence"       then TS.unescape(text(node, source))
      when "undefined"             then OMITTED
      when "template_substitution" then items(node).first?.try { |hole| read(hole, source, prefix, routes) }
      when "template_string", "binary_expression"
        return if (operator = TS.field(node, "operator")) && text(operator, source) != "+"
        joined = items(node).join { |piece| read(piece, source, prefix, routes).as?(String) || return }
        joined if joined.bytesize <= MAX_TEXT
      when "identifier", "shorthand_property_identifier"
        name = text(node, source)
        return prefix.find(name).try(&.value).as?(Value) if prefix.find(name)
        "\u{1}i#{routes.object_id}.#{name}\u{2}" if routes.imports.has_key?(name)
      when "member_expression"
        object, key = part(node, "object"), part(node, "property")
        member(read(object, source, prefix, routes), text(key, source)) if object && key
      when "object"
        items(node).to_h { |entry| {entry_name(entry, source) || return, read(part(entry, "value") || entry, source, prefix, routes).as?(String) || UNKNOWN} }
      end
    end

    # ---- shape helpers ----------------------------------------------

    # `field("body")`, not "the child after the parameters": TypeScript puts
    # a `return_type` (and `type_parameters`) between the two.
    private def arrow_body(arrow : LibTreeSitter::TSNode) : LibTreeSitter::TSNode?
      Noir::TreeSitter.field(arrow, "body")
    end

    # The first of `names` that is a field of `node`, looked through casts.
    private def part(node : Node, *names : String) : Node?
      names.each { |name| TS.field(node, name).try { |found| return TS.unwrap_expression(found) } }
    end

    private def items(node : Node) : Array(Node)
      Array(Node).new.tap { |found| TS.each_named_arg(node) { |child| found << TS.unwrap_expression(child) } }
    end

    private def text(node : Node, source : String) : String
      Noir::TreeSitter.node_text(node, source)
    end
  end
end
