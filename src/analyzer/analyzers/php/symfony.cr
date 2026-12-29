require "../../engines/php_engine"
require "./symfony_security"
require "./symfony_parameters"
require "./symfony_route_attributes"
require "../../../miniparsers/symfony_route_imports"
require "../../../miniparsers/php_class_members"
require "../../../tagger/framework_taggers/php/php_access"

module Analyzer::Php
  class Symfony < PhpEngine
    analyzer_for "php_symfony"

    include SymfonyRouteAttributes

    # A class declared in a controller file: its name, its `#[Route]` prefixes,
    # its class-level route attribute (if any, used when it is invocable),
    # the guard its class-level security attributes impose and what they
    # require, its body, and whether it is abstract (Symfony loads no routes
    # from an abstract class).
    private record ClassInfo,
      name : String,
      prefixes : Array(Tuple(String?, String)),
      guard : String?,
      requires : Array(Access::Clause),
      body_start : Int32,
      body_end : Int32,
      route_attr : RouteAttr?,
      invoke_start : Int32?,
      abstract_class : Bool = false

    # What a controller method contributes to the routes it serves.
    # `requires` holds every check that applies, `guard` names the first.
    private record Action, handler : Handler, params : Array(Param), guard : String?, requires : Array(Access::Clause), body : Tuple(String, Int32)?

    SIGNATURE_RE = /(?:public|protected|private)\s+(?:static\s+)?function\s+(\w+)\s*\(/

    # `#[IsGranted('X')]` / `@IsGranted("X")`, with the voted attribute (a
    # literal or a `Class::CONST`) when there is one, or `#[Security("expr")]`.
    # Security must open with its expression string: NelmioApiDoc's
    # `@Security(name="Bearer")` documents a scheme and checks nothing.
    # A later entry of an attribute group (`#[Route('/a'), IsGranted('X')]`) counts.
    SECURITY_ATTR_RE = /(?:#\[|@|,\s*)(?:(IsGranted)\s*\(\s*(?:attribute\s*:\s*)?(?:(['"])(.*?)\2|\\?[\w\\]+::(\w+))?|(Security)\s*\(\s*(?:expression\s*:\s*)?['"])/

    # Attributes every caller, anonymous included, is granted.
    PUBLIC_ATTRIBUTES = %w[PUBLIC_ACCESS IS_AUTHENTICATED_ANONYMOUSLY]

    REQUEST_READ_RE = /\$request->(query|request|headers|cookies|files)->(?:get|all|has|getInt|getBoolean|getAlpha|getAlnum|getDigits|getString|getEnum|filter)\s*\(\s*['"]([^'"]+)['"]|\$request->(query|request)->all\(\s*\)\s*\[\s*['"]([^'"]+)['"]|\$request->get\s*\(\s*['"]([^'"]+)['"]|\$request->getPayload\(\)->(?:get|all|has|getInt|getBoolean|getAlpha|getAlnum|getDigits|getString|getEnum|filter)\s*\(\s*['"]([^'"]+)['"]/
    REQUEST_BAGS    = {"query" => "query", "request" => "form", "headers" => "header", "cookies" => "cookie", "files" => "file"}

    # `$this->forward('Fqcn::method', ...)`: a sub-request on the same input.
    FORWARD_RE  = /\$this->forward\s*\(\s*['"]\\?([\w\\]+)::(\w+)['"]/
    FORM_ADD_RE = /->add\s*\(\s*['"]([^'"]+)['"](#{CALL_ARGS_TAIL})\)/

    # A form being made: `$this->createForm(X::class` / a factory's
    # `->create(X::class`, or `->createNamed('name', X::class`. The type may
    # be a variable (inside a helper that takes it as an argument).
    FORM_CALL_RE  = /(?:\$this->createForm|->create)\s*\(\s*(?:(\\?[\w\\]+)::class|\$(\w+))/
    FORM_NAMED_RE = /->createNamed\s*\(\s*(?:['"]([^'"]*)['"]|\$\w+)\s*,\s*(?:(\\?[\w\\]+)::class|\$(\w+))/

    # FOSRestBundle's `#[Rest\QueryParam(name: 'page')]` /
    # `@Rest\RequestParam(name="title")` / `FileParam`, which its
    # ParamFetcher reads from the query, the decoded body or the files.
    FOS_PARAM_RE   = /(?:#\[|@)(?:[\w\\]*\\)?(QueryParam|RequestParam|FileParam)\s*\(/
    FOS_PARAM_BAGS = {"QueryParam" => "query", "RequestParam" => "form", "FileParam" => "file"}

    # Stands for a form name that cannot be read statically (`createNamed($n,
    # …)`, a computed `getBlockPrefix`); `?` is not valid in a form name.
    UNKNOWN_FORM_NAME = "?"

    # Symfony's routing and container configuration also live in YAML.
    # Extend the engine's default `.php`-only source set.
    protected def php_source_files : Array(String)
      get_files_by_extension(".php") +
        get_files_by_extension(".yaml") +
        get_files_by_extension(".yml")
    end

    private alias RouteImports = Noir::SymfonyRouteImports

    @route_imports = RouteImports.new
    @security_configs = {} of String => SymfonySecurity::Config
    @parameter_bags = [] of SymfonyParameters::Bag
    @claims = {} of Tuple(String, Int32?, String, String) => Array(Noir::SymfonyRouteNames::Claim?)

    def analyze
      files = php_source_files
      @route_imports = RouteImports.new
      @route_imports.collect(files.select { |path| scan_accepts?(path) }) { |path| read_file_content(path) }
      @parameter_bags = SymfonyParameters.collect(files) { |path| read_file_content(path) }
      @security_configs = {} of String => SymfonySecurity::Config
      files.each do |path|
        if config = SymfonySecurity.config?(path) { read_file_content(path) }
          @security_configs[config.root] ||= config
        end
      end
      super
      drop_replaced_routes if @route_imports.php?
      result
    end

    # Symfony serves the last route of a name only. Which one that is shows
    # once the workers have read every controller.
    private def drop_replaced_routes
      result.reject! do |endpoint|
        @claims[claim_key(endpoint)]?.try(&.all? { |claim| claim ? @route_imports.replaced?(claim) : false })
      end
    end

    private def claim_key(endpoint : Endpoint) : Tuple(String, Int32?, String, String)
      code = endpoint.details.code_paths.first
      {code.path, code.line, endpoint.method, endpoint.url}
    end

    # Keeps the name `endpoint` depends on, nil for a route without one.
    private def claim_name(endpoint : Endpoint, claim : Noir::SymfonyRouteNames::Claim?) : Nil
      return unless @route_imports.php?
      @cache_mutex.synchronize { (@claims[claim_key(endpoint)] ||= [] of Noir::SymfonyRouteNames::Claim?) << claim }
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      include_callee = callees_needed?

      # Analyze PHP controller files
      if path.ends_with?(".php")
        endpoints.concat(analyze_php_routes(path, include_callee))
      end

      # Analyze routing files, YAML or PHP
      if @route_imports.routing_file?(path)
        endpoints.concat(emit_config_routes(path))
      end

      unless endpoints.empty?
        if config = security_config_for(path)
          endpoints.each { |endpoint| tag_access_control(endpoint, config) }
        end
      end
      endpoints
    end

    # The closest project config applies; look up its root once per route file.
    private def security_config_for(path : String) : SymfonySecurity::Config?
      dir = File.dirname(File.expand_path(path))
      loop do
        if config = @security_configs[dir]?
          return config
        end
        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end
      nil
    end

    # A route the firewall's access_control refuses to an anonymous caller.
    # Tagged after any attribute guard, which `add_tag` then keeps.
    private def tag_access_control(endpoint : Endpoint, config : SymfonySecurity::Config)
      roles = config.required_roles(endpoint.method, endpoint.url)
      return unless roles
      source = "access_control (#{roles.join(", ")})"
      requires = Access.clauses(PhpAccess.symfony_roles(roles, config.affirmative?, SymfonySecurity::VOTER_NOTE), source)
      endpoint.add_tag(Tag.new("auth", "Protected by Symfony #{source}#{SymfonySecurity.roles_note(roles)}", "php_auth", requires: requires))
    end

    # Symfony joins a class-level route path and a method's by
    # concatenation, so a trailing slash survives: `/blog` + `/` is
    # `/blog/`, a different route from `/blog` (`''`). `Route::setPath`
    # still roots that result (`pages` + `''` is `/pages`) and keeps a
    # trailing slash on the prefix (`guides/` + `''` is `/guides/`).
    # The shared `build_full_path` drops the slash.
    private def symfony_join(prefix : String, path : String) : String
      prefix = normalize_php_interpolation(prefix)
      path = normalize_php_interpolation(path)
      return path if prefix.empty?
      # `lstrip` leaves a trailing slash in place. `setPath` only trims left.
      return "/#{prefix.lstrip('/')}".gsub(/\/+/, "/") if path.empty?
      "/#{prefix.strip('/')}/#{path.lstrip('/')}".gsub(/\/+/, "/")
    end

    # RouteCollection::addPrefix: the import prefix, then the route path,
    # trailing slash kept. With `trailing_slash_on_root: false` the route at
    # the import's own root loses its trailing slash (PrefixTrait).
    private def symfony_prefixed(prefix : String, path : String, trailing_slash_on_root : Bool) : String
      full_path = symfony_join(prefix, path).presence || "/"
      return full_path if trailing_slash_on_root
      root = symfony_join(prefix, "/")
      root.size > 1 && full_path == root ? root.rchop('/') : full_path
    end

    private def mounted_path(mount : RouteImports::Mount, route : String) : String
      mount.chain.reverse_each do |step|
        route = symfony_prefixed(step.prefix, route, step.trailing_slash_on_root)
      end
      route.presence || "/"
    end

    private def analyze_php_routes(path : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint

      content = read_file_content(path)
      # Controllers/services without route attributes dominate a Symfony
      # tree. Skip the annotation/attribute scans when neither form is
      # present (`@Route` or `#[Route`), nor FOSRest's (`@Rest\Get`).
      unless content.includes?("FOS\\RestBundle\\Controller\\Annotations")
        return endpoints unless content.includes?("Route")
        return endpoints unless content.includes?("@Route") || content.includes?("#[")
      end
      # `Route` imported from another package (Spiral's `#[Route(route:
      # '/users')]`) is not Symfony's.
      if (imported = parse_use_imports(content)["Route"]?) && SYMFONY_ROUTE_NAMESPACES.none? { |ns| imported.lchop('\\').starts_with?(ns) }
        return endpoints
      end
      parser = Noir::PhpBlockParser.new(content)
      lexer = parser.lexer
      content = lexer.without_comments
      offsets = Noir::CharOffsets.new(content)

      # An `@Route` annotation inside a string literal is text, not a docblock.
      attrs = route_attributes(content, parser).reject { |attr| content[attr.start]? == '@' && lexer.literal?(attr.start) }
      classes = extract_classes(content, parser, attrs)
      mounts = @route_imports.controller_mounts_for(path)
      routed_classes = Set(Int32).new
      namespace = php_namespace(content)
      unnamed = Hash(Int32, Int32).new(0)

      attrs.each do |attr|
        next if route_applies_to_class?(content, attr)
        route_paths = extract_symfony_route_localized_paths(attr.args)
        next if route_paths.empty? && !@route_imports.php?
        next if docblock_orphaned?(content, attr)

        klass = classes.find { |c| attr.start >= c.body_start && attr.start < c.body_end }
        # Symfony's attribute and annotation loaders skip abstract classes. A
        # concrete subclass that inherits a routed method without overriding
        # it registers that route; this per-file pass does not follow it.
        next if klass.try(&.abstract_class)
        sig = offsets.match(SIGNATURE_RE, attr.stop)
        if sig && @route_imports.php?
          start = offsets.begin(sig)
          name = route_name(attr, namespace, klass, sig[1], unnamed[start])
          unnamed[start] += 1 unless attribute_args(attr.args)[0].has_key?("name")
        end
        if route_paths.empty?
          # The path is not known, but the name is taken.
          name.try { |own| mounts.each { |mount| @route_imports.attribute_claim(path, mount, own) } }
          next
        end
        routed_classes << klass.body_start if klass
        action = sig ? action_at(path, offsets, lexer, sig, klass) : nil
        emit_attribute_endpoints(endpoints, path, offsets, attr, route_paths, klass, action, mounts, include_callee, name, sig)
      end

      # Class-level `#[Route]` on an invocable controller (`__invoke`): only
      # registers a route when no method in the class carries its own route.
      classes.each do |klass|
        next if klass.abstract_class || routed_classes.includes?(klass.body_start)
        next unless (attr = klass.route_attr) && (invoke_start = klass.invoke_start)
        next if docblock_orphaned?(content, attr)
        route_paths = klass.prefixes
        next if route_paths.empty?
        next unless sig = offsets.match(SIGNATURE_RE, invoke_start)

        action = action_at(path, offsets, lexer, sig, klass)
        name = route_name(attr, namespace, klass.copy_with(route_attr: nil), "__invoke", 0) if @route_imports.php?
        emit_attribute_endpoints(endpoints, path, offsets, attr, route_paths, nil, action, mounts, include_callee, name, sig)
      end

      endpoints
    end

    # The name Symfony gives an attribute route: its class's `name`, then its
    # own or AttributeRouteControllerLoader's default, a NUL in place of what
    # is not literal.
    private def route_name(attr : RouteAttr, namespace : String?, klass : ClassInfo?, method : String, index : Int32) : String?
      return unless klass
      prefix = klass.route_attr.try { |own| attribute_args(own.args)[0]["name"]? }
      own = attribute_args(attr.args)[0]["name"]?
      name = own.try { |expr| php_literal(expr) || "\0" } || begin
        default = "#{namespace.try { |scope| "#{scope}\\" }}#{klass.name}_#{method}".gsub('\\', '_').downcase
        default += "_#{index}" if index > 0
        default = default.gsub(/(?:bundle|controller)_/, "_")
        default = default.sub(/action(_\d+)?\z/, "\\1") if method.ends_with?("Action") || method.ends_with?("_action")
        default.gsub("__", "_")
      end
      "#{prefix.try { |expr| php_literal(expr) || "\0" }}#{name}"
    end

    # The `_locale` default of the routes an attribute declares, its class's
    # coming after its own. A localized path has its locale instead.
    private def route_locale(attr : RouteAttr, klass : ClassInfo?, path : String, content : String, sig : Regex::MatchData?) : String?
      locale = attribute_locale(attr) || klass.try(&.route_attr).try { |own| attribute_locale(own) }
      return locale if locale || !path.matches?(/\{!?_locale\b/)
      # An argument's default value counts as the route's.
      signature = sig.try { |own| content.byte_slice(own.byte_end(0), (content.byte_index('{'.ord.to_u8, own.byte_end(0)) || content.bytesize) - own.byte_end(0)) }
      return RouteImports::UNKNOWN_LOCALE if signature.try(&.matches?(/\$_locale\s*=/))
      path[RouteImports::INLINE_LOCALE_RE, 1]?.presence
    end

    private def attribute_locale(attr : RouteAttr) : String?
      named, positional = attribute_args(attr.args)
      # `defaults` and `locale` by position.
      return RouteImports::UNKNOWN_LOCALE if positional.size > 4
      if (locale = named["locale"]?) && !locale.matches?(/\Anull\z/i)
        return php_literal(locale) || RouteImports::UNKNOWN_LOCALE
      end
      defaults = named["defaults"]? || return
      if own = extract_localized_map(defaults).reverse_each.find { |key, _| key == "_locale" }
        return own[1]
      end
      # Whether a locale can come from a constant, a call or an unpacked array.
      RouteImports::UNKNOWN_LOCALE if defaults.matches?(/_locale\b|\.\.\.|\A(?!\[|\{|array\s*\()|[\w)\]]\s*=>/i)
    end

    private def emit_attribute_endpoints(endpoints : Array(Endpoint),
                                         path : String,
                                         offsets : Noir::CharOffsets,
                                         attr : RouteAttr,
                                         route_paths : Array(Tuple(String?, String)),
                                         klass : ClassInfo?,
                                         action : Action?,
                                         mounts : Array(RouteImports::Mount),
                                         include_callee : Bool,
                                         name : String?,
                                         sig : Regex::MatchData?)
      # A class-level `#[Route(methods: ...)]` adds its verbs to each route's.
      methods = (klass.try(&.route_attr).try { |class_attr| route_methods(class_attr) } || [] of String)
      methods = (methods + route_methods(attr)).uniq
      method_body = action.try(&.body)
      body_params = action.try(&.params) || [] of Param
      route_line = offsets.line(attr.start)
      # Other than `prod`, an environment is one the shared routes are not for.
      environment = attribute_args(attr.args)[0].find { |key, value| key.in?("env", "envs") && !value.includes?("prod") }.try(&.[1]) if name

      combine_symfony_paths(klass.try(&.prefixes), route_paths).each do |path_locale, class_path|
        locale = path_locale || route_locale(attr, klass, class_path, offsets.content, sig) if mounts.any?(&.locale) || path_locale
        served = mounts
        if locale == RouteImports::UNKNOWN_LOCALE
          # PHP configuration mounts the route at one of its prefixes, nobody
          # knows which.
          open = mounts.any? { |mount| mount.php && mount.locale }
          served = @route_imports.controller_mounts_for(path, php: false) if open
          name.try { |own| mounts.each { |mount| @route_imports.attribute_claim(path, mount, own) } } if open
          locale = nil
        end
        served.each do |mount|
          next unless mount.serves?(locale)
          claim = @route_imports.attribute_claim(path, mount, name, locale, !path_locale.nil?, environment) if name && !open
          full_path = normalize_symfony_placeholders(resolve_route_parameters(mounted_path(mount, class_path), path))
          params = dedup_params(extract_brace_path_params(full_path) + body_params)

          mount.methods_for(methods).each do |method|
            details = Details.new(PathInfo.new(path, route_line))
            endpoint = Endpoint.new(full_path, method.upcase, params, details)
            endpoint = apply_action(endpoint, action)
            attach_method_callees(endpoint, method_body, path) if include_callee
            claim_name(endpoint, claim)
            endpoints << endpoint
          end
        end
      end
    end

    # The Router replaces container parameters (`%name%`) in the composed
    # path, then roots it; a path it cannot resolve for certain is kept.
    private def resolve_route_parameters(full_path : String, file : String) : String
      resolved = SymfonyParameters.resolve(@parameter_bags, full_path, file)
      resolved == full_path ? full_path : "/#{resolved}".gsub(/\/+/, "/")
    end

    private def combine_symfony_paths(class_prefixes : Array(Tuple(String?, String))?,
                                      route_paths : Array(Tuple(String?, String))) : Array(Tuple(String?, String))
      return route_paths if class_prefixes.nil? || class_prefixes.empty?
      combined = [] of Tuple(String?, String)
      class_prefixes.each do |c_locale, c_path|
        route_paths.each do |r_locale, r_path|
          next if c_locale && r_locale && c_locale != r_locale
          combined << {c_locale || r_locale, symfony_join(c_path, r_path)}
        end
      end
      combined
    end

    # Rewrite Symfony inline requirements (`{page<\d+>}`, `{page<\d+>?1}`,
    # `{!id}`) to `{page}` / `{page?}` / `{id}` so path params extract cleanly
    # and `noir trace` matches concrete values.
    private def normalize_symfony_placeholders(path : String) : String
      return path unless path.includes?('{')
      path.gsub(/\{!?([A-Za-z_]\w*)(?:<[^>]*>)?(\?[^}]*)?\}/) { $2? ? "{#{$1}?}" : "{#{$1}}" }
    end

    # Every named class in the file, with its route prefixes and class-level
    # guard: the `#[Route]` the parser attached to it, or the `@Route`
    # annotation right before it.
    private def extract_classes(content : String, parser : Noir::PhpBlockParser, attrs : Array(RouteAttr)) : Array(ClassInfo)
      classes = [] of ClassInfo
      parser.each_node do |node|
        next unless node.kind.class? && node.braced? && (name = node.name)
        next unless keyword = content.match(/\bclass\s+#{Regex.escape(name)}\b/, node.start)
        class_start = keyword.begin(0)
        starts = node.attributes.map(&.start)
        attr = attrs.find { |a| a.on_class && starts.includes?(a.start) }
        attr ||= attrs.reverse_each.find { |a| a.on_class.nil? && a.stop <= class_start }.try do |a|
          a if (decl = next_declaration(content, a.stop)) && decl.begin(0) == class_start
        end
        prefixes = attr ? extract_symfony_route_localized_paths(attr.args) : [] of Tuple(String?, String)
        prelude = content[member_prelude_start(content, parser.lexer, class_start)...class_start]
        guard = security_attribute_guard(prelude)
        invoke_start = node.children.find { |child| child.kind.method? && child.name == "__invoke" }.try(&.start)
        classes << ClassInfo.new(name, prefixes, guard, PhpAccess.symfony_attributes(prelude), node.body.begin, node.body.end, attr, invoke_start,
          node.modifiers.includes?("abstract"))
      end
      classes
    end

    # Start of the attributes/docblock in front of the declaration at `pos`:
    # just past the previous `;`, `{` or `}` that is code.
    private def member_prelude_start(content : String, lexer : Noir::PhpLexer, pos : Int32) : Int32
      masked = lexer.masked
      (pos - 1).downto(0) do |i|
        return i + 1 if (masked[i] == ';' || masked[i] == '{' || masked[i] == '}') && lexer.in_code?(i)
      end
      0
    end

    # The first security attribute in `prelude` that can refuse an anonymous
    # caller. `IsGranted('PUBLIC_ACCESS')` (or the pre-5.1
    # `IS_AUTHENTICATED_ANONYMOUSLY`) grants everyone, so it guards nothing.
    private def security_attribute_guard(prelude : String) : String?
      return unless prelude.includes?("IsGranted") || prelude.includes?("Security")
      prelude.scan(SECURITY_ATTR_RE) do |m|
        return "Symfony #[Security]" if m[5]?
        attribute = m[3]? || m[4]?
        next if attribute && PUBLIC_ATTRIBUTES.includes?(attribute)
        return attribute ? "Symfony #[IsGranted('#{attribute}')]#{SymfonySecurity.voter_note(attribute)}" : "Symfony #[IsGranted]"
      end
      nil
    end

    # Handler, request params and guard of the method whose signature is `sig`.
    private def action_at(path : String, offsets : Noir::CharOffsets, lexer : Noir::PhpLexer, sig : Regex::MatchData, klass : ClassInfo?) : Action
      content = offsets.content
      sig_start = offsets.begin(sig)
      body = body_after(content, sig).try { |code, brace| {code, offsets.line(offsets.char(brace))} }
      name = klass ? "#{klass.name}::#{sig[1]}" : sig[1]
      handler = Handler.new(name, path, offsets.line(offsets.begin(sig, 1)))
      prelude = offsets.slice(member_prelude_start(content, lexer, sig_start), sig_start)
      guard = security_attribute_guard(prelude) || klass.try(&.guard)
      requires = (klass.try(&.requires) || [] of Access::Clause) + PhpAccess.symfony_attributes(prelude)
      params = fos_rest_params(prelude) + argument_params(offsets, lexer, sig)
      if body
        sources = [{content, body[0]}] + callee_bodies(content, body[0])
        sources.each { |source, code| params.concat(extract_method_params(code) + form_params(source, code)) }
        guard ||= sources.compact_map { |_, code| refusal_in(code) }.first?
        sources.each_with_index { |(_, code), index| requires.concat(PhpAccess.symfony_refusals(code, own: index == 0)) }
      end
      requires = Access.clauses(PhpAccess.symfony_unread(guard), guard) if guard && requires.empty?
      Action.new(handler, dedup_params(params), guard, requires.uniq, body)
    end

    # The request key of each FOSRest param attribute on an action: its `key`
    # alias when it has one, else its `name` (named or first positional).
    private def fos_rest_params(prelude : String) : Array(Param)
      params = [] of Param
      return params unless prelude.includes?("Param")
      prelude.scan(FOS_PARAM_RE) do |m|
        open = m.end(0) - 1
        block = prelude[open..]
        next unless close = Noir::PhpLexer.new(block, php_mode: true).matching_delimiter(0)
        named, positional = attribute_args(block[1...close].gsub(/\n\s*\*/, "\n"))
        key = (named["key"]? || named["name"]? || positional.first?).try { |expr| php_literal(expr) }.presence
        params << Param.new(key, "", FOS_PARAM_BAGS[m[1]]) if key
      end
      params
    end

    # The request input the action's arguments are mapped from:
    # `#[MapQueryParameter]` / `#[MapUploadedFile]` (the argument, or the
    # attribute's `name`), and the fields of the DTO `#[MapQueryString]` /
    # `#[MapRequestPayload]` deserializes.
    private def argument_params(offsets : Noir::CharOffsets, lexer : Noir::PhpLexer, sig : Regex::MatchData) : Array(Param)
      params = [] of Param
      open = offsets.end(sig) - 1
      return params unless close = lexer.matching_delimiter(open)
      signature = offsets.slice(open + 1, close)
      return params unless signature.includes?("Map")
      Noir::PhpBlockParser.expressions(signature).each do |rest|
        attrs = [] of String
        while rest.starts_with?("#[") && (stop = Noir::PhpLexer.new(rest, php_mode: true).matching_delimiter(1))
          attrs.concat(Noir::PhpBlockParser.expressions(rest[2...stop]))
          rest = rest[(stop + 1)..].lstrip
        end
        next unless decl = rest.match(MAP_ARGUMENT_RE)
        attrs.each do |attr|
          next unless m = attr.match(MAP_ATTRIBUTE_RE)
          named, positional = attribute_args(m[2]? || "")
          case m[1]
          when "MapQueryParameter"
            params << Param.new((named["name"]? || positional.first?).try { |e| php_literal(e) } || decl[2], "", "query")
          when "MapUploadedFile"
            params << Param.new(named["name"]?.try { |e| php_literal(e) } || decl[2], "", "file")
          else
            location = m[1] == "MapQueryString" ? "query" : "json"
            decl[1]?.try { |type| dto_fields(type, offsets.content).each { |field| params << Param.new(field, "", location) } }
          end
        end
      end
      params
    end

    MAP_ATTRIBUTE_RE = /\A\\?(?:[\w\\]*\\)?(MapQueryParameter|MapQueryString|MapRequestPayload|MapUploadedFile)\b\s*(?:\((.*)\))?\z/m
    MAP_ARGUMENT_RE  = /\A(?:(?:public|protected|private|readonly)\s+)*(?:\?\s*)?(\\?[\w\\]+)?\s*&?\s*(?:\.\.\.\s*)?\$(\w+)/

    # What the serializer fills on a DTO: its public properties and its
    # constructor's arguments.
    private def dto_fields(type : String, content : String) : Array(String)
      fqcn = qualify_class(type, parse_use_imports(content), php_namespace(content))
      fields = [] of String
      return fields unless file = class_file(fqcn)
      short = fqcn.rpartition('\\').last
      parser = Noir::PhpBlockParser.new(read_file_content(file))
      parser.each_node do |node|
        next unless node.kind.class? && node.name == short
        Noir::PhpClassMembers.each(parser, node) do |member|
          next if member.static
          if !member.method
            fields << member.name
          elsif member.name == "__construct"
            fields.concat(member.args)
          end
        end
      end
      fields.uniq
    end

    # `Endpoint` is a struct: callers keep the returned copy.
    private def apply_action(endpoint : Endpoint, action : Action?) : Endpoint
      return endpoint unless action
      endpoint.handler = action.handler
      action.guard.try { |guard| endpoint.add_tag(Tag.new("auth", "Protected by #{guard}", "php_auth", requires: action.requires)) }
      endpoint
    end

    # {source, body} of what an action calls, one level deep: its own class's
    # (or the parent's) `$this->foo(` helpers, `parent::foo(`, and the
    # controller a `$this->forward('Fqcn::foo')` sub-request runs on the same
    # input.
    private def callee_bodies(content : String, body : String) : Array(Tuple(String, String))
      bodies = [] of Tuple(String, String)
      parent = nil
      body.scan(/\$this->(\w+)\s*\(/).map(&.[1]).uniq!.each do |name|
        if helper = method_body(content, name)
          bodies << {content, helper}
        elsif (parent ||= parent_source(content)) && (inherited = method_body(parent, name))
          bodies << {parent, inherited}
        end
      end
      body.scan(/\bparent::(\w+)\s*\(/).map(&.[1]).uniq!.each do |name|
        parent ||= parent_source(content)
        method_body(parent, name).try { |inherited| bodies << {parent, inherited} }
      end
      body.scan(FORWARD_RE) do |m|
        next unless file = class_file(m[1])
        target = php_code(read_file_content(file))
        method_body(target, m[2]).try { |forwarded| bodies << {target, forwarded} }
      end
      bodies
    end

    # A check in `body` that refuses a caller lacking a (non-public)
    # attribute: `denyAccessUnlessGranted('X')`, or `isGranted('X')` next to
    # an `AccessDenied` throw.
    private def refusal_in(body : String) : String?
      return unless body.includes?("Granted")
      if (m = body.match(/denyAccessUnlessGranted\s*\(\s*['"]([^'"$\{]+)['"]/)) && !PUBLIC_ATTRIBUTES.includes?(m[1])
        return "Symfony denyAccessUnlessGranted('#{m[1]}')#{SymfonySecurity.voter_note(m[1])}"
      end
      if body.includes?("AccessDenied") && (m = body.match(/isGranted\s*\(\s*['"]([^'"$\{]+)['"]/)) && !PUBLIC_ATTRIBUTES.includes?(m[1])
        "Symfony isGranted('#{m[1]}') check#{SymfonySecurity.voter_note(m[1])}"
      end
    end

    private def method_body(content : String, name : String) : String?
      sig = content.match(/(?:public|protected|private)\s+(?:static\s+)?function\s+#{Regex.escape(name)}\s*\(/)
      sig.try { |m| body_after(content, m).try(&.[0]) }
    end

    # {body, byte offset of its `{`} of the method whose signature is `sig`,
    # cut as `extract_php_method_body_after` would, without copying the rest
    # of the file or counting lines from the top.
    private def body_after(content : String, sig : Regex::MatchData) : Tuple(String, Int32)?
      brace = content.byte_index('{'.ord.to_u8, sig.byte_end(0)) || return
      close = find_matching_php_close_brace_at_byte(content, brace)
      {content.byte_slice(brace + 1, close - brace - 1), brace} if close && close > brace + 1
    end

    private def php_namespace(content : String) : String?
      content.match(/\bnamespace\s+([\w\\]+)\s*[;{]/).try(&.[1])
    end

    # The file declaring `fqcn`: a `<Short>.php` whose namespace matches.
    private def class_file(fqcn : String) : String?
      @cache_mutex.synchronize do
        return @class_files[fqcn] if @class_files.has_key?(fqcn)
      end
      namespace, _, short = fqcn.lchop('\\').rpartition('\\')
      found = get_files_by_basename("#{short}.php").find do |file|
        (php_namespace(read_file_content(file)) || "") == namespace
      end
      @cache_mutex.synchronize { @class_files[fqcn] = found }
    end

    # The parent class's comment-stripped source, or "" when it is not in the tree.
    private def parent_source(content : String) : String
      parent = content.match(/(?<!::)\bclass\s+\w+\s+extends\s+(\\?[\w\\]+)/).try(&.[1])
      file = parent.try { |ref| class_file(qualify_class(ref, parse_use_imports(content), php_namespace(content))) }
      file ? php_code(read_file_content(file)) : ""
    end

    # Fields of each form `body` creates and binds to the request. Only a
    # bound form reads input: `handleRequest($request)` reads the body (the
    # query for a `'method' => 'GET'` form); `submit($x)` reads whatever `$x`
    # was taken from. A form submitted from a literal array reads nothing.
    #
    # `handleRequest` reads the fields under the form's name (`edit[title]`),
    # plus its CSRF token when the type turns CSRF protection on; `submit`
    # is handed the field data itself, so its fields are bare.
    private def form_params(content : String, body : String) : Array(Param)
      params = [] of Param
      return params unless body.includes?("::class") || body.includes?("$this->")
      body.scan(/\$(\w+)\s*=\s*([^;]+);/) do |m|
        var = "$#{m[1]}->"
        handled = body.includes?("#{var}handleRequest(")
        location = if handled
                     "form"
                   elsif submit = body.index("#{var}submit(")
                     arg_start = submit + var.size + "submit(".size
                     submitted_input(body[arg_start...(body.index(';', arg_start) || body.size)], body)
                   end
        next unless location
        next unless form = created_form(m[2], content)
        type_file, name, call = form
        type = php_code(read_file_content(type_file))
        get_method = /['"]method['"]\s*=>\s*['"]GET['"]/i
        location = "query" if location == "form" && (call.matches?(get_method) || type.matches?(get_method))
        fields = form_type_fields(type, location)
        if handled
          name ||= form_name(type, type_file)
          # The fields sit under a name we cannot read: listing them bare
          # would name inputs the form does not read.
          next if name == UNKNOWN_FORM_NAME
          csrf_field(type).try { |field| fields << Param.new(field, "", location) }
          fields.map! { |field| Param.new("#{name}[#{field.name}]", "", field.param_type) } unless name.empty?
        end
        params.concat(fields)
      end
      params
    end

    # {type file, form name (nil: the type's own), creating call} of the form
    # `expr` makes: a direct create call with a literal type, or a call to a
    # helper of the class (or a parent or trait) that makes one, from a
    # literal type of its own or from the `X::class` it is handed in the
    # parameter the helper creates the form from.
    private def created_form(expr : String, content : String) : Tuple(String, String?, String)?
      if (call = form_call(expr)) && (type = call[1])
        file = class_file(qualify_class(type, parse_use_imports(content), php_namespace(content)))
        return file ? {file, call[0], expr} : nil
      end
      return unless (helper = expr.match(/\A\s*\$this->(\w+)\s*\(/)) && helper[1] != "createForm"
      return unless (resolved = resolve_method(content, helper[1])) && (call = form_call(resolved[1]))
      source, code = resolved
      type, scope = if literal = call[1]
                      {literal, source}
                    elsif (var = call[2]) && (index = helper_param_index(source, helper[1], var))
                      open = helper.end(0) - 1
                      close = Noir::PhpLexer.new(expr, php_mode: true).matching_delimiter(open)
                      arg = close ? Noir::PhpBlockParser.expressions(expr[open + 1...close])[index]? : nil
                      {arg.try(&.match(/\A(\\?[\w\\]+)::class\z/)).try(&.[1]), content}
                    else
                      {nil, content}
                    end
      return unless type && (file = class_file(qualify_class(type, parse_use_imports(scope), php_namespace(scope))))
      {file, call[0], code}
    end

    # Position of parameter `$var` in method `name`'s signature in `source`.
    private def helper_param_index(source : String, name : String, var : String) : Int32?
      sig = source.match(/function\s+#{Regex.escape(name)}\s*\(([^)]*)\)/)
      sig.try(&.[1].split(',').index { |param| param.match(/\$(\w+)/).try(&.[1]) == var })
    end

    # {form name (nil: the type's own; UNKNOWN_FORM_NAME when not a
    # literal), literal type, type variable} of the first form-creating call
    # in `code`.
    private def form_call(code : String) : Tuple(String?, String?, String?)?
      named = code.match(FORM_NAMED_RE)
      plain = code.match(FORM_CALL_RE)
      if named && (plain.nil? || named.begin(0) < plain.begin(0))
        {named[1]? || UNKNOWN_FORM_NAME, named[2]?, named[3]?}
      elsif plain
        {nil, plain[1]?, plain[2]?}
      end
    end

    # A form type's name: what its `getBlockPrefix` returns (a literal, or a
    # string constant of the class), or Symfony's default, the class's short
    # name without a `Type` suffix in snake case (`fqcnToBlockPrefix`).
    # UNKNOWN_FORM_NAME when the override computes it.
    private def form_name(type : String, type_file : String) : String
      if prefix = resolve_method(type, "getBlockPrefix")
        source, code = prefix
        returned = code.match(/\breturn\s+([^;]+);\s*\z/).try(&.[1].strip)
        if constant = returned.try(&.match(/\A(?:self|static)::(\w+)\z/))
          returned = source.match(/\bconst\s+(?:string\s+)?#{Regex.escape(constant[1])}\s*=\s*([^;]+);/).try(&.[1].strip)
        end
        return returned.try { |expr| php_literal(expr) } || UNKNOWN_FORM_NAME
      end
      short = type.match(/(?<!::)\bclass\s+(\w+)/).try(&.[1]) || File.basename(type_file, ".php")
      short = short.sub(/type\z/i, "") unless short.size <= 4
      short.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z\d])([A-Z])/, "\\1_\\2").downcase
    end

    # The CSRF token field a type's options turn on (`'csrf_protection' =>
    # true`, named by `csrf_field_name`, `_token` by default).
    # Only an explicit `true` counts. Application defaults and form type extensions are ignored.
    private def csrf_field(type : String) : String?
      return unless (options = resolve_method(type, "configureOptions")) &&
                    options[1].matches?(/['"]csrf_protection['"]\s*=>\s*true\b/)
      options[1].match(/['"]csrf_field_name['"]\s*=>\s*['"]([^'"]+)['"]/).try(&.[1]) || "_token"
    end

    # {source, body} of method `name` as the class in `content` resolves it:
    # its own, a trait's it uses, else its parent's (recursively).
    private def resolve_method(content : String, name : String, depth : Int32 = 0) : Tuple(String, String)?
      if body = method_body(content, name)
        return {content, body}
      end
      return if depth > 4 || content.empty?
      trait_sources(content).each do |trait|
        resolve_method(trait, name, depth + 1).try { |found| return found }
      end
      resolve_method(parent_source(content), name, depth + 1)
    end

    # Comment-stripped sources of the traits the class in `content` uses.
    private def trait_sources(content : String) : Array(String)
      return [] of String unless klass = content.match(/(?<!::)\b(?:class|trait)\s+\w+[^{]*\{/)
      header = content[0...klass.begin(0)]
      imports = parse_use_imports(header)
      namespace = php_namespace(header)
      content[klass.end(0)..].scan(/(?:\A|[;{}])\s*use\s+(\\?[\w\\]+(?:\s*,\s*\\?[\w\\]+)*)\s*[;{]/).flat_map do |m|
        m[1].split(',').compact_map do |ref|
          class_file(qualify_class(ref.strip, imports, namespace)).try { |file| php_code(read_file_content(file)) }
        end
      end
    end

    # Where the data handed to `$form->submit(...)` came from, or nil.
    private def submitted_input(arg : String, body : String, depth : Int32 = 0) : String?
      # A literal array is built by the action; its request reads are already
      # params of their own, and its keys are not request input.
      return if arg.lstrip.starts_with?('[') || arg.lstrip.starts_with?("array(")
      return "query" if arg.includes?("$request->query")
      return "json" if arg.includes?("json_decode") || arg.includes?("toArray(")
      return "form" if arg.includes?("$request->request")
      return if depth > 0
      var = arg.match(/\A\s*\$(\w+)\s*[,)]/).try(&.[1])
      assigned = var.try { |name| body.match(/\$#{Regex.escape(name)}\s*=\s*([^;]+);/) }
      assigned.try { |a| submitted_input(a[1], body, depth + 1) }
    end

    # Submittable fields a form type's `buildForm` (its own or inherited)
    # adds, including through the `$this->helper(` / `parent::buildForm(`
    # calls it makes. Buttons carry no data and Symfony discards what is
    # submitted for a disabled field.
    private def form_type_fields(type : String, location : String, depth : Int32 = 0) : Array(Param)
      params = [] of Param
      return params unless found = resolve_method(type, "buildForm")
      source, build = found
      codes = [build]
      build.scan(/\$this->(\w+)\s*\(/).map(&.[1]).uniq!.each do |helper|
        resolve_method(source, helper).try { |resolved| codes << resolved[1] }
      end
      if depth < 4 && build.matches?(/\bparent::buildForm\s*\(/)
        params.concat(form_type_fields(parent_source(source), location, depth + 1))
      end
      codes.join('\n').scan(FORM_ADD_RE) do |m|
        args = m[2]
        next if args.matches?(/\b(?:Submit|Button|Reset)Type::class/)
        next if args.matches?(/['"]disabled['"]\s*=>\s*true/)
        params << Param.new(m[1], "", args.matches?(/\bFileType::class/) ? "file" : location)
      end
      params
    end

    # A docblock `@Route` that documents nothing: what follows the docblock
    # is not a declaration (its method was commented out, which
    # `without_comments` blanked) — Symfony registers no route for it.
    DOCBLOCK_FOLLOWER_RE = /\G\s*(?:#\[|(?:(?:public|protected|private|static|final|abstract|readonly)\s+)*(?:function|class)\b)/

    private def docblock_orphaned?(content : String, attr : RouteAttr) : Bool
      return false unless content[attr.start]? == '@'
      close = content.index("*/", attr.stop) || return false
      !content.match(DOCBLOCK_FOLLOWER_RE, close + 2)
    end

    # The routes a routing file declares, wherever its importers mount it.
    private def emit_config_routes(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      declarations = @route_imports.declarations(path) { |file| read_file_content(file) }
      mounts = @route_imports.mounts_for(path)
      declarations.each_with_index do |declaration, index|
        if declaration.is_a?(RouteImports::Import)
          next unless declaration.path == RouteImports::LOGOUT_LOADER
          # SecurityBundle's loader adds a route at each firewall's logout path.
          firewall_logout_paths(path).each do |logout_path|
            mounts.each do |mount|
              mount = mount.copy_with(chain: mount.chain + [declaration])
              full_path = mounted_path(mount, logout_path)
              mount.methods_for([] of String).each do |method|
                endpoints << Endpoint.new(full_path, method, [] of Param, Details.new(PathInfo.new(path, declaration.line)))
              end
            end
          end
          next
        end
        next unless declaration.certain

        action = declaration.controller.try { |ref| config_action(ref) }
        declaration.paths.each do |locale, route_path|
          route_path = normalize_symfony_placeholders(route_path)
          mounts.each do |mount|
            next unless mount.serves?(locale)
            claim = @route_imports.config_claim(path, mount, declaration, locale, index)
            mounted = mounted_path(mount, route_path)
            resolved = resolve_route_parameters(mounted, path)
            full_path = resolved == mounted ? mounted : normalize_symfony_placeholders(resolved)
            params = dedup_params(extract_brace_path_params(full_path) + (action.try(&.params) || [] of Param))
            mount.methods_for(declaration.methods).each do |method|
              details = Details.new(PathInfo.new(path, declaration.line))
              endpoint = apply_action(Endpoint.new(full_path, method.upcase, params, details), action)
              claim_name(endpoint, claim)
              endpoints << endpoint
            end
          end
        end
      end
      endpoints
    rescue e
      logger.debug "Error reading routes in #{path}: #{e}"
      Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      endpoints || [] of Endpoint
    end

    # The logout paths of the firewalls in config/packages/security.yaml
    # beside this routing file: `logout.path`, or `/logout` when a firewall
    # enables logout without one. A path that is a route name adds no route,
    # and firewalls sharing a path share its route (LogoutRouteLoader).
    private def firewall_logout_paths(routing_file : String) : Array(String)
      config_dir = File.dirname(routing_file)
      3.times { config_dir = File.dirname(config_dir) unless File.basename(config_dir) == "config" }
      security = {"security.yaml", "security.yml"}.map { |name| File.join(config_dir, "packages", name) }.find { |file| File.exists?(file) }
      return [] of String unless security

      firewalls = YAML.parse(read_file_content(security))["security"]?.try(&.["firewalls"]?).try(&.as_h?)
      return [] of String unless firewalls

      firewalls.values.compact_map do |firewall|
        logout = firewall.as_h?.try(&.[YAML::Any.new("logout")]?)
        next if logout.nil? || logout.raw == false
        logout_path = logout.as_h?.try(&.[YAML::Any.new("path")]?.try(&.as_s?)) || "/logout"
        logout_path if logout_path.starts_with?('/')
      end.uniq!
    rescue e
      logger.debug "Error reading firewall logout paths for #{routing_file}: #{e}"
      [] of String
    end

    # The controller method a configured route's `controller` (or
    # `defaults: {_controller: ...}`) names as `Fqcn::method`, or an
    # invocable `Fqcn`. Service ids (`app.foo:bar`) are not resolved.
    private def config_action(ref : String) : Action?
      return unless m = ref.match(/\A\\?([A-Za-z_][\w\\]*)(?:::(\w+))?\z/)
      return unless file = class_file(m[1])
      source = config_controller(file)
      return unless sig = source.signatures[m[2]? || "__invoke"]?
      sig_start = source.offsets.begin(sig)
      klass = source.classes.find { |c| sig_start >= c.body_start && sig_start < c.body_end }
      action_at(file, source.offsets, source.lexer, sig, klass)
    end

    # A parsed controller and the first signature of each method name in it.
    private record ConfigController, lexer : Noir::PhpLexer, offsets : Noir::CharOffsets,
      classes : Array(ClassInfo), signatures : Hash(String, Regex::MatchData)

    @config_controllers = {} of String => ConfigController
    @class_files = {} of String => String?
    @cache_mutex = Mutex.new

    # A controller of configured routes parsed once, however many routes name it.
    # `analyze_file` runs in parallel workers, hence the lock.
    private def config_controller(file : String) : ConfigController
      if cached = @cache_mutex.synchronize { @config_controllers[file]? }
        return cached
      end
      parser = Noir::PhpBlockParser.new(read_file_content(file))
      content = parser.lexer.without_comments
      signatures = {} of String => Regex::MatchData
      content.scan(SIGNATURE_RE) { |sig| signatures[sig[1]] ||= sig }
      controller = ConfigController.new(parser.lexer, Noir::CharOffsets.new(content), extract_classes(content, parser, [] of RouteAttr), signatures)
      @cache_mutex.synchronize { @config_controllers[file] ||= controller }
    end

    # `$request->query->get('x')`, `->all('x')`, `->getInt('x')`, ... per
    # request bag, `$request->request->all()['x']`, the bag-agnostic
    # `$request->get('x')` (reported as query) and the decoded body's
    # `$request->getPayload()->get('x')`.
    private def extract_method_params(method_body : String) : Array(Param)
      params = [] of Param
      return params unless method_body.includes?("$request")

      lexer = nil.as(Noir::PhpLexer?)
      method_body.scan(REQUEST_READ_RE) do |m|
        active_lexer = lexer ||= Noir::PhpLexer.new(method_body, php_mode: true)
        next unless active_lexer.in_code?(m.begin(0))
        if bag = m[1]?
          params << Param.new(m[2], "", REQUEST_BAGS[bag])
        elsif bag = m[3]?
          params << Param.new(m[4], "", REQUEST_BAGS[bag])
        elsif name = m[5]?
          params << Param.new(name, "", "query")
        else
          params << Param.new(m[6], "", "json")
        end
      end
      dedup_params(params)
    end
  end
end
