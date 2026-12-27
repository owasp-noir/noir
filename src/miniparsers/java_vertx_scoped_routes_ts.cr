require "./java_loop_binding_ts"
require "../utils/url_path"

module Noir
  # The Vert.x `Router` registrations and sub-router mounts of a Java file
  # whose path or method is bound by the enclosing scope: a loop variable
  # over a literal table or a local. Others are the analyzer's own, unless they
  # hang under such a mount. An uncertain value or prefix leaves a route out.
  class JavaVertxScopedRoutes
    alias TS = Noir::TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Loops = JavaLoopBinding::Elements
    # A variable: the start byte of its declaration (-1: inherited), its name.
    alias Key = {Int32, String}

    VERBS   = %w[get post put delete patch head options connect trace query]
    ROUTER  = /\Aio\.vertx\.(?:\w+\.)?ext\.web\.Router\z/
    CREATED = /\s*Router\s*\.\s*router\s*\(/
    METHOD  = /\A(?:(?:io\.vertx\.core\.http\.)?HttpMethod\.)?([A-Z]+)\z/

    record Route, method : String, path : String, line : Int32, handler : String?
    # `source` with scoped names that a String constant shares blanked.
    # `superseded`: the {router, line, path} of plain registrations, and
    # {child, line, ""} of mounts, that `routes` holds in full. `hidden`: the
    # {router, line} (0: any) of plain ones under an unknown, not empty, prefix.
    # `displaced`: the {child, line} of mounts on a router with such a prefix.
    # `strangers`: the {mount line, route line} of two routers that share a name.
    # `templates`: {parent, path, child, line} of mounts outside loops whose
    # path has a part this file does not tell, shown as `{name}`.
    record Result, source : String, routes = [] of Route, superseded = Set({String, Int32, String}).new, hidden = Set({String, Int32}).new,
      displaced = Set({String, Int32}).new, strangers = Set({Int32, Int32}).new,
      templates = [] of {String, String, String, Int32}

    private record Call, router : Key?, line : Int32, values : Array({Loops, String, String})?, scoped : Bool, handler : String?,
      name : String, child : Key?, looped : Bool, joined : Bool, template : String?
    private record Prefix, loops : Loops, path : String, scoped : Bool

    # The block tells whether a handler makes `route(path)` an endpoint.
    # `mounted_elsewhere`: another file mounts routers, maybe one of these.
    def self.extract(source : String, constants : Hash(String, String), mounted_elsewhere = false, &any_route : String -> Bool) : Result
      TS.parse_java(source) { |root| return new(root, source, constants, mounted_elsewhere, any_route, source.to_slice.dup).extract }
    end

    @mounts = [] of Call
    @single = {} of {Key, Bool} => Bool
    @served = {} of Key => Bool
    # Mounts whose child may be any router.
    @opaque = 0
    # A parameter's method, or "", and the source of the variable's scope.
    @owners = {} of Key => {String, String}

    def initialize(@root : Node, @source : String, @constants : Hash(String, String), @mounted_elsewhere : Bool, @any_route : String -> Bool, @bytes : Bytes)
    end

    def extract : Result
      calls = [] of Call
      TS.walk(@root) { |node| read_call(node).try { |call| calls << call } if TS.node_type(node) == "method_invocation" }
      result = Result.new(String.new(@bytes))
      @mounts, routes = calls.partition(&.name.ends_with?("ubRouter"))
      @opaque = @mounts.count { |mount| !mount.child.try { |child| single?(child) } }
      hung = Hash(Key, Array(Prefix)?).new { |memo, router| memo[router] = prefixes(router) }
      mounted = Set(Key).new
      routes.each do |call|
        next unless router = call.router
        prefixes = hung[router]
        if (values = call.values) && prefixes && (call.scoped || prefixes.any?(&.scoped))
          mounted << router
          values.each { |_, _, path| result.superseded << {router[1], call.line, path} } unless call.scoped || served?(router)
          result.routes.concat(hang(call, prefixes).map { |_, method, path| Route.new(method, path, call.line, call.handler) })
        elsif !served?(router) && displaced?(router)
          result.hidden << {router[1], call.line}
        end
      end
      @mounts.each do |mount|
        child = mount.child
        if child
          routes.each do |call|
            next unless (router = call.router) && router != child && router[1] == child[1]
            result.strangers << {mount.line, call.line} if single?(router, declared: true) && single?(child, declared: true)
          end
          result.displaced << {child[1], mount.line} if mount.router.try { |parent| !served?(parent) && displaced?(parent) }
        end
        next result.superseded << {child[1], mount.line, ""} if child && mounted.includes?(child)
        if (template = mount.template) && child && !mount.looped
          next result.templates << {mount.router.try(&.[1]).to_s, template, child[1], mount.line}
        end
        result.hidden << {child[1], 0} if child && mount.joined && !served?(child)
        next unless mount.scoped && mount.name == "subRouter" && (router = mount.router) && @mounts.none? { |inner| inner.router == child }
        # No route of the child is known here, so its pattern is shown.
        hung[router].try { |prefixes| hang(mount, prefixes).each { |_, method, path| result.routes << Route.new(method, path, mount.line, nil) } }
      end
      result.tap(&.routes.uniq!)
    end

    # Whether the router, or one it hangs under, is mounted in a loop.
    private def displaced?(router : Key, depth = 0) : Bool
      return false if depth > 8
      @mounts.any? do |mount|
        next unless mount.child == router
        mount.looped || mount.router.try { |parent| parent != router && !served?(parent) && displaced?(parent, depth + 1) } || false
      end
    end

    # Where the router's routes hang, nil when that is not certain. A mount
    # whose child may be any router says nothing of the one it is called on.
    private def prefixes(router : Key, depth = 0) : Array(Prefix)?
      mounts, others = @mounts.partition { |mount| mount.child == router }
      return if depth > 8 || (@mounts.present? && !single?(router, declared: true)) || (@opaque > 0 && others.any? { |mount| mount.router != router && !mount.child.try { |child| single?(child) } })
      return @mounted_elsewhere && !served?(router) ? nil : [Prefix.new(Loops.new, "", false)] if mounts.empty?
      found = [] of Prefix
      mounts.each do |mount|
        return unless mount.values && (parent = mount.router) && (outer = prefixes(parent, depth + 1))
        scoped = mount.scoped || outer.any?(&.scoped)
        hang(mount, outer).each { |loops, _, path| found << Prefix.new(loops, path.rchop("*").rchop("/"), scoped) }
        return if found.size > JavaLoopBinding::MAX_READINGS
      end
      found
    end

    # The call's values under each prefix. A router declared inside a loop is
    # new in every iteration: its calls and its mount are at the same element.
    private def hang(call : Call, prefixes : Array(Prefix))
      declared = call.router.try(&.[0]) || -1
      (call.values || [] of {Loops, String, String}).flat_map do |loops, method, path|
        prefixes.compact_map do |prefix|
          next if loops.any? { |range, at| range[0] <= declared < range[1] && prefix.loops[range]?.try { |other| start(other) != start(at) } }
          {prefix.loops.merge(loops), method, URLPath.join_trimmed(prefix.path, path)}
        end
      end
    end

    # Whether the variable is the one name of its router in this file: created
    # once (where it is `declared`: an assignment may run once per iteration), or
    # a parameter of a method this file neither calls nor refers to.
    private def single?(router : Key, declared = false) : Bool
      @single.fetch({router, declared}) { @single[{router, declared}] = compute_single(router, declared) }
    end

    private def compute_single(router : Key, declared : Bool) : Bool
      method, source = @owners[router]? || {"", ""}
      return @source.scan(/(?<![\w$])#{Regex.escape(method)}\s*(?:\(|::\s*new\b)|::\s*#{Regex.escape(method)}(?![\w$])/).size == 1 unless method.empty?
      name = /(?<![\w$])#{Regex.escape(router[1])}\s*=/
      source.scan(/#{name}(?!=)/).size == 1 && (declared ? @source.byte_slice(router[0]).starts_with?(/#{name}#{CREATED}/) : source.matches?(/#{name}#{CREATED}/))
    end

    # Whether the router is Quarkus's observed one or serves requests itself.
    private def served?(router : Key) : Bool
      @served.fetch(router) { @served[router] = compute_served(router) }
    end

    private def compute_served(router : Key) : Bool
      name = /(?<![\w$])#{Regex.escape(router[1])}/
      (@owners[router]?.try(&.[1]) || @source).matches?(/@[\w.]*Observes\b[^,)]*#{name}(?![\w$])|requestHandler\s*\(\s*(?:this\s*\.\s*)?#{name}\s*(?:\)|::)|#{name}\s*\.\s*(?:handle|accept)\s*\(/)
    end

    # `child`, or `this.child` when no local hides that field.
    private def key(node : Node) : Key?
      own = TS.field(node, "field") if text(node, "object") == "this"
      return unless TS.node_type(node = own || node) == "identifier"
      return ({-1, text(node)} unless own) unless binder = JavaLoopBinding.declaration(node, @source)
      scope = TS.parent(TS.parent(binder) || binder) if TS.node_type(binder) == "variable_declarator"
      return if own && !JavaLoopBinding::TYPE_BODIES.includes?(scope.try { |body| TS.node_type(body) })
      @owners[{start(binder), text(node)}] = scope ? {"", text(scope)} : {TS.field(binder, "parameters") ? text(binder, "name") : "", text(binder)}
      {start(binder), text(node)}
    end

    # The receiver, when it is declared as (or created by) a Vert.x `Router`.
    private def router(receiver : Node) : Key?
      return unless key = key(receiver)
      if binder = JavaLoopBinding.declaration(TS.field(receiver, "field") || receiver, @source)
        declared = TS.node_type(binder) == "variable_declarator" ? TS.parent(binder) : nil
        TS.field(binder, "parameters").try { |params| TS.each_named_arg(params) { |param| declared = param if text(param, "name") == key[1] } }
        type = declared ? text(declared, "type") : ""
        type = "Router" if type == "var" && text(binder, "value").matches?(/\A#{CREATED}/)
      else
        type = "Router" if @source.matches?(/(?<![\w$])#{Regex.escape(key[1])}\s*=#{CREATED}/)
      end
      return key if type.try(&.matches?(ROUTER))
      imported = @source.match(/^\s*import\s+([\w.]+\.Router)\s*;/m).try(&.[1])
      key if type == "Router" && (imported ? imported.matches?(ROUTER) : @source.matches?(/^\s*import\s+io\.vertx\.(?:\w+\.)?ext\.web\.\*\s*;/m))
    end

    private def read_call(node : Node) : Call?
      return unless object = TS.field(node, "object")
      name, line, args, child, handler = text(node, "name"), TS.node_start_row(object) + 1, arguments(node), nil, nil
      site = start(TS.field(node, "name") || node)
      methods = [] of Node | String
      case name
      when "mountSubRouter" then child = args.pop?
      when "subRouter"
        child = args.pop?
        # `route("/a/*").subRouter(child)`; any other receiver has no pattern.
        args = arguments(object) if text(object, "name") == "route"
        object = TS.field(object, "object") || object
      when "route"
        links = [] of {String, Array(Node)}
        while (node = TS.parent(node)) && TS.node_type(node) == "method_invocation"
          links << {text(node, "name"), arguments(node)}
        end
        handler = links.find { |link, _| link == "handler" }.try(&.[1].first?).try { |arg| text(arg) }
        methods << args.shift if args.size == 2
        links.each { |link, values| (link == "method" ? methods : args).concat(values) if link.in?("method", "path") }
        if methods.empty? && handler && links[0][0] == "handler"
          methods << "GET" if handler.includes?("StaticHandler.create(")
          methods << "ANY" if @any_route.call(handler)
        end
      when .in?(VERBS)
        methods << name.upcase
        outer = TS.parent(node)
        handler = arguments(outer).first?.try { |arg| text(arg) } if outer && text(outer, "name") == "handler"
      end
      methods << "ANY" if child
      scoped = (methods.select(Node) + args).select { |part| JavaLoopBinding.scope_bound?(part, @source) }
      scoped.each { |part| TS.walk(part) { |inner| blank(inner) } }
      return if methods.empty? || (args.size != 1 && !child)
      path = args[0] if args.size == 1
      # A mount path from quote to quote, but not one literal.
      joined = !path.nil? && TS.node_type(path) == "binary_expression" && text(path).matches?(/\A"\/[^)]*"\z/)
      looped = !path.nil? && JavaLoopBinding.scope_bound?(path, @source, in_loop: true)
      values = values(methods, path, site)
      template = path_template(path) if values.nil? && child && path && TS.node_type(path) == "binary_expression" && text(path).starts_with?("\"/")
      Call.new(router(object), line, values, scoped.present?, handler, name, child.try { |mounted| key(mounted) }, looped, joined, template)
    end

    # `"/api/" + Paths.VERSION` as `/api/{VERSION}`.
    private def path_template(node : Node) : String?
      case TS.node_type(node)
      when "string_literal"
        text(node).strip('"')
      when "binary_expression"
        return unless text(node, "operator") == "+"
        left = path_template(TS.field(node, "left") || return) || return
        right = path_template(TS.field(node, "right") || return) || return
        left + right
      else
        text(node)[/\w+(?=\W*\z)/]?.try { |name| "{#{name}}" }
      end
    end

    # A name the scope binds must not read as a same-named String field.
    private def blank(node : Node)
      return unless TS.node_type(node) == "identifier" && @constants.has_key?(text(node)) && JavaLoopBinding.scope_bound?(node, @source)
      @bytes[start(node), text(node).bytesize].fill('$'.ord.to_u8)
    end

    private def values(methods : Array(Node | String), path : Node?, site : Int32) : Array({Loops, String, String})?
      return unless path
      methods.each_with_object([] of {Loops, String, String}) do |part, values|
        read = JavaLoopBinding.readings(@root, @source, part, site, ->(name : Node) { text(name)[METHOD, 1]? }) if part.is_a?(Node)
        read ||= [JavaLoopBinding::Reading.new(Loops.new, part)] if part.is_a?(String)
        (read || return).each do |method|
          next unless method.value == "ANY" || VERBS.includes?(method.value.downcase)
          paths = JavaLoopBinding.readings(@root, @source, path, site, ->constant(Node), method.loops) || return
          paths.each { |found| values << {found.loops, method.value, found.value} if found.value.starts_with?('/') }
        end
      end
    end

    # `Paths.API` of this file. A bare name reaching here is inherited or
    # statically imported, so this file cannot tell its value.
    private def constant(name : Node) : String?
      found = @constants.select { |key, _| key == text(name) || key.ends_with?(".#{text(name)}") }.values.uniq!
      found[0] if found.size == 1 && TS.node_type(name) == "field_access"
    end

    private def arguments(node : Node) : Array(Node)
      ([] of Node).tap { |args| TS.field(node, "arguments").try { |list| TS.each_named_arg(list) { |arg| args << arg } } }
    end

    private def text(node : Node, field : String? = nil) : String
      node = TS.field(node, field) || return "" if field
      TS.node_text(node, @source)
    end

    private def start(node : Node) : Int32
      LibTreeSitter.ts_node_start_byte(node).to_i
    end
  end
end
