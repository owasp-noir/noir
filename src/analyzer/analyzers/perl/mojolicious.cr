require "../../engines/perl_engine"
require "./perl_helper"
require "../../../miniparsers/perl_callee_extractor"

module Analyzer::Perl
  class Mojolicious < PerlEngine
    analyzer_for "perl_mojolicious"

    HTTP_VERBS   = %w[get post put delete patch options head]
    LITE_VERB_RE = /^\s*(get|post|put|patch|delete|del|options|head|websocket)(?:\s*\(\s*|\s+)['"]([^'"]+)['"]/
    LITE_ANY_RE  = /^\s*any(?:\s*\(\s*|\s+)(?:\[([^\]]+)\]\s*=>\s*)?['"]([^'"]+)['"]/
    # Leaf path may be empty (`$r->get('')`) — a Mojolicious idiom for a
    # route that *is* its receiver's prefix (e.g. `$auth->get('')`), so the
    # capture is `[^'"]*` rather than `+`.
    #
    # A quoted argument does NOT make the call a route: `$cache->get("ttl")`
    # and `$self->stash->get("current_user")` are ordinary data accessors and
    # are the *common* shape, not an exotic one. Every `->verb(...)` match is
    # therefore additionally gated on `route_receiver?`.
    FULL_ROUTE_RE = /->\s*(get|post|put|patch|delete|del|options|head|websocket|any|route)\s*\(\s*
                     (?:\[([^\]]+)\]\s*(?:=>|,)\s*)?
                     (?:['"]([^'"]*)['"]|\$([A-Za-z_]\w*))
                     (?=\s*(?:\)|,|=>))
                     (?:\s*\)\s*->\s*via\s*\(\s*([^)]+)\))?/x
    # A prefix-building segment (`->under`/`->any`/`->route`) whose argument
    # is either a quoted literal or a `$var` resolved against `path_vars`
    # (a scalar holding a path string, e.g. `my $p = '/tests/<id:num>'`).
    PREFIX_SEGMENT_RE  = /->\s*(?:under|any|route)\s*\(\s*(?:\[[^\]]+\]\s*,?\s*=?>?\s*)?(?:(['"])([^'"]*)\1|\$([A-Za-z_]\w*))/
    PATH_VAR_RE        = /^\s*(?:my|our|local)?\s*\$([A-Za-z_]\w*)\s*=\s*(['"])(\/[^'"]*)\2\s*;?\s*$/
    ASSIGNMENT_HEAD_RE = /^\s*(?:my|our|local)?\s*\$([A-Za-z_]\w*)\s*=(?![=~>])\s*(.+)$/
    CHAIN_RECEIVER_RE  = /\$([A-Za-z_]\w*)\s*->/
    # Mojolicious angle-bracket placeholders: `<id>`, `<:id>`, `<#id>`,
    # `<*id>`, and the type-constrained `<id:num>` / `<id:[^/]+>`. Normalize
    # them to the sigil form (`:id`, `#id`, `*id`) so URLs read consistently
    # and the path-param scanner picks them up.
    ANGLE_PLACEHOLDER_RE = /<([:#*]?)([A-Za-z_]\w*)(?::[^<>]*)?>/
    # A receiver chain that names the router itself: `$self->routes->get(…)`,
    # `$app->routes->any(…)`, `shift->routes->under(…)`.
    ROUTES_ACCESSOR_RE = /->\s*routes\b/
    # A receiver chain that is already building a route: `$r->under('/v2')->get(…)`.
    CHAIN_ROUTE_CALL_RE = /->\s*(?:under|any|route)\s*\(/
    # The bare `$var` sitting immediately left of the call, with nothing
    # between it and the `->`: the `$cache` of `$cache->get("ttl")`.
    TRAILING_VAR_RE = /\$([A-Za-z_]\w*)\s*$/
    # `$foo->get(` / `$foo->under(` …: `$foo` holds a route with children.
    NESTED_RECEIVER_RE = /\$([A-Za-z_]\w*)\s*->\s*(?:get|post|put|patch|delete|del|options|head|websocket|any|under|route)\s*\(/
    # Mojolicious names its route object `$r` (or `$routes`/`$route`/`$router`)
    # by universal convention, including in helper subs that receive it as an
    # argument (`sub _api ($r) { $r->get('/x') }`) where no assignment exists
    # to record.
    CONVENTIONAL_ROUTE_VARS = Set{"r", "route", "routes", "router"}
    # The file has to be Mojolicious before any of its `->get(…)` calls can be
    # a Mojolicious route. `Mojolicious` covers `use Mojolicious`,
    # `Mojolicious::Lite`, `Mojo::Base 'Mojolicious…'`, and the
    # Plugin/Controller base classes; `Mojo::Base` covers a controller that
    # subclasses another one of the app's controllers.
    MOJO_MARKERS = ["Mojolicious", "Mojo::Base"]
    private alias Expression = Noir::PerlSourceIndex::Expression
    alias ControllerActionKey = Tuple(String, String)
    alias ControllerCalleeIndex = Hash(ControllerActionKey, Array(Noir::PerlCalleeExtractor::Entry))

    # Only look at files belonging to a project that actually depends on
    # Mojolicious. In a repo holding a Dancer2 service beside a Mojolicious
    # one, this keeps this analyzer out of the Dancer2 tree entirely. A
    # project with no manifest at all is still scanned — see
    # `PerlEngine#path_under_perl_roots?`.
    protected def cpan_dependencies : Array(String)
      ["Mojolicious"]
    end

    def analyze
      include_callee = callees_needed?
      controller_callees = include_callee ? index_controller_callees : ControllerCalleeIndex.new

      ordered_file_scan do |path|
        analyze_file(path, include_callee, controller_callees)
      end.each { |file_endpoints| result.concat(file_endpoints) }
      result
    end

    def analyze_file(path : String) : Array(Endpoint)
      analyze_file(path, callees_needed?, ControllerCalleeIndex.new)
    end

    private def analyze_file(path : String,
                             include_callee : Bool,
                             controller_callees : ControllerCalleeIndex) : Array(Endpoint)
      ext = File.extname(path)
      return [] of Endpoint unless ext == ".pl" || ext == ".pm" ||
                                   ext == ".psgi" || ext == ".t"
      # Skip standard Perl test conventions: anything under `/t/`
      # (CPAN convention for test scripts) or with a `.t` filename
      # (which is also a test script — accepted above so analyzers
      # *could* opt in, but Mojolicious's own `t/mojolicious/*.t`
      # accounts for ~1100 phantom endpoints).
      return [] of Endpoint if perl_test_path?(path, ext)

      content = read_file_content(path)
      analyze_content(content, path, include_callee, controller_callees)
    end

    def analyze_content(content : String,
                        file_path : String,
                        include_callee : Bool = false,
                        controller_callees : ControllerCalleeIndex = ControllerCalleeIndex.new) : Array(Endpoint)
      endpoints = [] of Endpoint
      # A Mojolicious route is only ever declared inside a Mojolicious file.
      # Without this the `->verb('literal')` matchers below fire on any Perl
      # source in the scan, so a Dancer2 app sitting beside a Mojolicious one
      # had 14 of its lines reported as `perl_mojolicious` endpoints.
      return endpoints unless mojolicious_file?(content)

      syntax = PerlEngine.source_index(content, nested_callbacks: true)
      statements = syntax.statements
      return endpoints unless statements.any? { |statement| mojolicious_code_line?(statement.text) }
      handlers = [] of Tuple(Int32, Array(Endpoint))
      # Index child receivers up front, but resolve assignments in source
      # order. A scalar declared later cannot supply an earlier route path.
      parent_vars = nesting_route_vars(statements)
      var_prefix = {} of String => String
      path_vars = {} of String => String
      route_vars = Set(String).new

      statements.each_with_index do |statement, i|
        while !handlers.empty? && handlers.last[0] <= i
          handlers.pop
        end
        line = statement.text
        if line.starts_with?('$') || line.matches?(/\A(?:my|our|local)\s+\$/)
          update_var_prefix(line, var_prefix, path_vars, route_vars)
        end

        line_endpoints = line_to_endpoints(line, var_prefix, path_vars, route_vars)
        # `my $foo = $r->any('/foo')` that later gets `$foo->get('/bar')`:
        # a route with children never matches on its own.
        if !line_endpoints.empty? && (assigned = line.match(ASSIGNMENT_HEAD_RE)) && parent_vars.includes?(assigned[1])
          line_endpoints.clear
        end
        if include_callee && !line_endpoints.empty?
          callees = route_callees(syntax, i, file_path, controller_callees)
        end
        line_endpoints.each do |endpoint|
          endpoint.details = Details.new(PathInfo.new(file_path, statement.row))
          Noir::URLPath.add_params(endpoint, endpoint.url, Noir::URLPath::COLON_STAR_HASH)
          Noir::PerlCalleeExtractor.attach_to(endpoint, callees) if callees
          endpoints << endpoint
        end

        # A single callback can serve several verbs. Keep all of them
        # active through nested blocks, only until the callback closes.
        targets = line_endpoints
        if targets.empty?
          next if handlers.empty?
          targets = handlers.last[1]
        elsif finish = syntax.ends[i]?
          handlers << {finish, targets}
        end

        next unless line.includes?("->")
        extract_inputs(line).each do |input|
          targets.each do |target|
            # Generic param also resolves route placeholders.
            next if !input.source && target.params.any? { |p| p.param_type == "path" && p.name == input.name }
            target.push_param(input.param(target.method))
          end
        end
      end

      endpoints
    end

    private def index_controller_callees : ControllerCalleeIndex
      callees = ControllerCalleeIndex.new

      scan_target_files.each do |path|
        ext = File.extname(path)
        next unless ext == ".pl" || ext == ".pm" || ext == ".psgi" || ext == ".t"
        next if perl_test_path?(path, ext)
        next unless path_under_perl_roots?(path)
        # Controllers always declare `package …::Controller::…`; skip the
        # full strip/scan on files that can't contribute action callees.
        content = read_file_content(path)
        next unless content.includes?("::Controller::") && content.includes?("package")

        base_path = configured_base_for(path)
        Noir::PerlCalleeExtractor.controller_action_callees(content, path).each do |key, entries|
          callees[{base_path, key}] ||= entries
        end
      end

      callees
    end

    # True when `content` is Mojolicious source. Cheap substring probes, run
    # once per file before any of the route regexes.
    private def mojolicious_file?(content : String) : Bool
      MOJO_MARKERS.any? { |marker| content.includes?(marker) }
    end

    private def mojolicious_code_line?(line : String) : Bool
      return false unless mojolicious_file?(line)
      mojolicious_file?(Expression.new(line).code)
    end

    def line_to_endpoints(line : String) : Array(Endpoint)
      line_to_endpoints(line, {} of String => String, {} of String => String)
    end

    def line_to_endpoints(line : String, var_prefix : Hash(String, String)) : Array(Endpoint)
      line_to_endpoints(line, var_prefix, {} of String => String)
    end

    def line_to_endpoints(line : String,
                          var_prefix : Hash(String, String),
                          path_vars : Hash(String, String)) : Array(Endpoint)
      line_to_endpoints(line, var_prefix, path_vars, Set(String).new)
    end

    def line_to_endpoints(line : String,
                          var_prefix : Hash(String, String),
                          path_vars : Hash(String, String),
                          route_vars : Set(String)) : Array(Endpoint)
      result = [] of Endpoint

      # A route path is a literal or a previously resolved scalar.
      return result unless line.includes?("'") || line.includes?("\"") || (path_vars.size > 0 && line.includes?("->"))

      leading = line.lstrip
      # Mojolicious::Lite keywords sit at statement start.
      if lite_route_lead?(leading)
        # Mojolicious::Lite: `get '/path' => ...`
        if m = line.match(LITE_VERB_RE)
          url = m[2]
          result << build_endpoint(url, m[1]) unless disallowed_route_url?(url)
        end

        # Mojolicious::Lite: `any '/path'` or `any [GET => 'POST'] => '/path'`
        if m = line.match(LITE_ANY_RE)
          url = m[2]
          unless disallowed_route_url?(url)
            methods_str = m[1]?
            full = normalize_placeholders(url)
            methods_for_any(methods_str).each do |verb|
              result << Endpoint.new(full, verb)
            end
          end
        end
      end

      # Full-app DSL always uses `->verb(…)`.
      return result unless line.includes?("->")

      expression = Expression.new(line)
      # In a chain, only the final route matches. Earlier any/route
      # calls contribute to its prefix, not additional endpoints.
      last = nil.as(Regex::MatchData?)
      expression.each_match(FULL_ROUTE_RE) { |call| last = call }
      return result unless match = last
      return result unless route_receiver?(expression.code, match.begin(0), route_vars)
      leaf = match[3]? || path_vars[match[4]]?
      return result unless leaf
      return result if disallowed_route_url?(leaf)
      prefix = compute_chain_prefix(line, match.begin(0), var_prefix, path_vars)
      full = join_url(prefix, leaf)
      return result if full.empty?

      verb = match[1]
      if verb == "any" || verb == "route"
        full = normalize_placeholders(full)
        methods_for_any(match[2]? || match[5]?).each { |method| result << Endpoint.new(full, method) }
      else
        result << build_endpoint(full, verb)
      end

      result
    end

    # True when the (already lstripped) line could be a Mojolicious::Lite
    # route keyword. Avoids running LITE_* regexes on ordinary statements.
    private def lite_route_lead?(leading : String) : Bool
      leading.starts_with?("get") || leading.starts_with?("post") ||
        leading.starts_with?("put") || leading.starts_with?("patch") ||
        leading.starts_with?("delete") || leading.starts_with?("del") ||
        leading.starts_with?("options") || leading.starts_with?("head") ||
        leading.starts_with?("websocket") || leading.starts_with?("any")
    end

    # True when the receiver of the `->verb(…)` call starting at `call_start`
    # is a Mojolicious route object rather than an arbitrary expression.
    #
    # `FULL_ROUTE_RE` on its own reads `$cache->get("session_timeout")` and
    # `$self->stash->get("current_user")` — a `Mojo::Cache` lookup and a stash
    # accessor — as routes, and a data accessor with a *string* key is the
    # common shape in a real app, not a corner case.
    private def route_receiver?(line : String, call_start : Int32, route_vars : Set(String)) : Bool
      prelude = call_start > 0 ? line[0, call_start] : ""

      # `$self->routes->get(…)` / `$app->routes->any(…)`.
      return true if prelude.matches?(ROUTES_ACCESSOR_RE)
      # `$r->under('/v2')->get(…)` — the chain is already building a route.
      if chain = prelude.match(CHAIN_ROUTE_CALL_RE)
        prelude = prelude[0, chain.begin(0)]
      end
      # A continuation line (`$r->under('/api')\n  ->get('/x')`) carries no
      # receiver at all. Accepting it keeps a real route rather than dropping
      # it; the false-positive shapes all name their receiver inline.
      return true if prelude.blank?

      # `$admin->get(…)`: the receiver is a variable, and it has to be one
      # known — or conventionally named — to hold a route object.
      if m = prelude.match(TRAILING_VAR_RE)
        name = m[1]
        return route_vars.includes?(name) || CONVENTIONAL_ROUTE_VARS.includes?(name)
      end

      false
    end

    # `$ua->get('http://example.com/foo')` is a `Mojo::UserAgent` HTTP
    # client call, not a route — and `Mojolicious::Lite`'s `get '/foo'`
    # never names a fully-qualified URL with a scheme. Skip any route
    # whose declared path contains `://` to suppress these UA-call FPs.
    #
    # A `$` marks Perl scalar interpolation (`$cache->get("$method:$path")`,
    # a `Mojo::Cache` lookup) — Mojolicious route paths use `:name`/`*name`
    # placeholders, never interpolated scalars, so a `$` in the path means
    # the call is not a route declaration.
    private def disallowed_route_url?(url : String) : Bool
      url.includes?("://") || url.includes?('$') || host_like_leaf?(url)
    end

    # A scheme-less `Mojo::UserAgent` target like `->get('example.com/v1')`
    # or `->put('[::1]:3000')` is an HTTP-client call, not a route. Real
    # Mojolicious leaves either start with `/` or are a relative path segment
    # (`test_suites`, `register`) — never a host, which is recognizable by a
    # dot, a `:port`, or an IPv6 `[...]` in the first segment.
    private def host_like_leaf?(leaf : String) : Bool
      return false if leaf.empty? || leaf.starts_with?('/')
      first_segment = leaf.split('/', 2)[0]
      return true if first_segment.starts_with?('[')
      return true if first_segment.includes?('.')
      !!first_segment.matches?(/:\d/)
    end

    private def nesting_route_vars(statements : Array(Noir::PerlSourceIndex::Statement)) : Set(String)
      parents = Set(String).new
      statements.each do |statement|
        line = statement.text
        next unless line.includes?("->") && line.matches?(NESTED_RECEIVER_RE)
        Expression.new(line).code.scan(NESTED_RECEIVER_RE) { |m| parents << m[1] }
      end
      parents
    end

    private def update_var_prefix(line : String,
                                  var_prefix : Hash(String, String),
                                  path_vars : Hash(String, String),
                                  route_vars : Set(String))
      # `my $p = '/tests/<id:num>';` — a scalar holding a path string that a
      # later `$r->any($p)` uses as a route prefix. Record it so the prefix
      # resolves instead of collapsing to the top level.
      return unless m = line.match(ASSIGNMENT_HEAD_RE)
      var = m[1]
      rhs = m[2]
      path_vars.delete(var)
      route_vars.delete(var)
      var_prefix.delete(var)
      if pm = line.match(PATH_VAR_RE)
        path_vars[var] = pm[3]
        return
      end
      return unless rhs.includes?("->")

      # `my $r = $self->routes;`, `my $admin = $r->any('/admin');`,
      # `my $sub = $admin->under('/x')->to(...)` — anything whose right-hand
      # side names the router or continues a route chain hands back a route
      # object. Recorded even when the resulting prefix is empty.
      code = Expression.new(rhs).code
      if code.matches?(ROUTES_ACCESSOR_RE) || ((chain = code.match(CHAIN_ROUTE_CALL_RE)) && route_receiver?(code, chain.begin(0), route_vars))
        route_vars << var
      elsif (rm = code.match(CHAIN_RECEIVER_RE)) && route_vars.includes?(rm[1])
        route_vars << var
      end

      return unless route_vars.includes?(var)
      segments = [] of String
      each_prefix_segment(rhs, path_vars) { |seg| segments << seg }
      return if segments.empty?

      receiver_prefix = ""
      if rm = code.match(CHAIN_RECEIVER_RE)
        if existing = var_prefix[rm[1]]?
          receiver_prefix = existing
        end
      end

      combined = segments.reduce(receiver_prefix) { |acc, seg| join_url(acc, seg) }
      var_prefix[var] = combined unless combined.empty?
    end

    # Yield each `->under/any/route(...)` prefix segment in `text`, resolving
    # a `$var` argument against `path_vars` (skipped when unknown).
    private def each_prefix_segment(text : String, path_vars : Hash(String, String), &)
      Expression.new(text).each_match(PREFIX_SEGMENT_RE) do |m|
        if literal = m[2]?
          yield literal
        elsif var = m[3]?
          if value = path_vars[var]?
            yield value
          end
        end
      end
    end

    # Compute the URL prefix to prepend to a leaf route appearing at
    # `leaf_start` on `line`. Considers two sources:
    #   * Inline chains — `$r->under('/a')->get('/leaf')` → `/a` prefix
    #     even when nothing is assigned to a variable.
    #   * Variable receiver — `$V->get('/leaf')` where `$V` was
    #     previously assigned a tracked prefix.
    private def compute_chain_prefix(line : String,
                                     leaf_start : Int32,
                                     var_prefix : Hash(String, String),
                                     path_vars : Hash(String, String)) : String
      prelude = leaf_start > 0 ? line[0, leaf_start] : ""
      prefix = ""

      # The last scalar might be a path argument in ->under($path).
      # Only a receiver can contribute an assigned prefix.
      code = Expression.new(prelude).code
      if receiver = code.match(CHAIN_RECEIVER_RE) || code.match(TRAILING_VAR_RE)
        prefix = var_prefix[receiver[1]]? || ""
      end

      each_prefix_segment(prelude, path_vars) { |seg| prefix = join_url(prefix, seg) }

      prefix
    end

    private def join_url(prefix : String, leaf : String) : String
      return leaf if prefix.empty?
      return prefix if leaf.empty?

      Noir::URLPath.normalize(Noir::URLPath.join(prefix, leaf, :preserve_root_prefix), rooted: false, trim: true)
    end

    private def build_endpoint(path : String, verb : String) : Endpoint
      path = normalize_placeholders(path)
      v = verb.downcase
      if v == "websocket"
        endpoint = Endpoint.new(path, "GET")
        endpoint.protocol = "ws"
        endpoint
      else
        v = "delete" if v == "del"
        Endpoint.new(path, v.upcase)
      end
    end

    # Rewrite Mojolicious angle-bracket placeholders to the equivalent sigil
    # form so URLs stay consistent with `:id`/`#id`/`*id` routes and the
    # path-param scanner (which keys off those sigils) sees them.
    private def normalize_placeholders(path : String) : String
      return path unless path.includes?('<')
      path.gsub(ANGLE_PLACEHOLDER_RE) do
        sigil = $~[1]
        sigil = ":" if sigil.empty?
        "#{sigil}#{$~[2]}"
      end
    end

    private def methods_for_any(methods_str : String?) : Array(String)
      return HTTP_VERBS.map(&.upcase) if methods_str.nil?
      methods_from_via(methods_str)
    end

    private def methods_from_via(spec : String) : Array(String)
      verbs = [] of String
      spec.scan(/['"]?([A-Za-z]+)['"]?/) do |m|
        verb = m[1].upcase
        next if verb == "QW"
        verbs << verb if HTTP_VERBS.includes?(verb.downcase)
      end
      verbs.uniq!
    end

    private def extract_inputs(line : String) : Array(Helper::Input)
      inputs = [] of Helper::Input
      expression = Expression.new(line)
      if line.includes?("header")
        expression.each_match(/->\s*req\s*->\s*headers\s*->\s*(?:every_)?header\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
          inputs << Helper::Input.new(m[1], "header")
        end
      end
      if line.includes?("cookie") || line.includes?("upload")
        expression.each_match(/->\s*(?:req\s*->\s*)?(?:every_)?(cookie|upload)\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
          inputs << Helper::Input.new(m[2], m[1] == "cookie" ? "cookie" : "form")
        end
      end
      if line.includes?("param")
        expression.each_match(/(?:->\s*(query_params|body_params)\s*)?->\s*(?:every_)?param\s*\(\s*['"]([^'"]+)['"]\s*\)/) do |m|
          source = case m[1]?
                   when "query_params" then "query"
                   when "body_params"  then "form"
                   end
          inputs << Helper::Input.new(m[2], source)
        end
      end
      inputs
    end

    private def route_callees(syntax : Noir::PerlSourceIndex, index : Int32, path : String,
                              controller_callees : ControllerCalleeIndex)
      if body = syntax.body(index)
        return Noir::PerlCalleeExtractor.callees_for_body(body[0], path, body[1])
      end
      if target = controller_action_target(syntax.statements[index].text)
        controller_callees[{configured_base_for(path), target}]?
      end
    end

    private def controller_action_target(line : String) : String?
      if match = line.match(/->\s*to\s*\(\s*['"]([A-Za-z_][A-Za-z0-9_:\/-]*)#([A-Za-z_][A-Za-z0-9_]*)['"]\s*\)/)
        return "#{controller_key(match[1])}##{match[2]}"
      end

      if match = line.match(/->\s*to\s*\(([^)]*)\)/)
        args = match[1]
        controller = named_to_arg(args, "controller")
        action = named_to_arg(args, "action")
        "#{controller_key(controller)}##{action}" if controller && action
      end
    end

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile). Only `controller` and `action` are looked
    # up, so precompile their matchers once at load time.
    NAMED_TO_ARG_PATTERNS = {
      "controller" => /(?:^|[,\s])controller\s*=>\s*['"]([A-Za-z_][A-Za-z0-9_:\/-]*)['"]/,
      "action"     => /(?:^|[,\s])action\s*=>\s*['"]([A-Za-z_][A-Za-z0-9_:\/-]*)['"]/,
    }

    private def named_to_arg(args : String, name : String) : String?
      name_regex = NAMED_TO_ARG_PATTERNS[name]? || /(?:^|[,\s])#{name}\s*=>\s*['"]([A-Za-z_][A-Za-z0-9_:\/-]*)['"]/
      if match = args.match(name_regex)
        match[1]
      end
    end

    private def controller_key(controller : String) : String
      controller.gsub("::", "/").split('/').reject(&.empty?).map do |segment|
        Helper.underscore(segment.gsub("-", "_"))
      end.join("/")
    end
  end
end
