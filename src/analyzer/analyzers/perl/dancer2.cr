require "../../engines/perl_engine"
require "../../../miniparsers/perl_callee_extractor"

module Analyzer::Perl
  # Dancer2 route DSL analyzer.
  #
  # Dancer2 (https://github.com/PerlDancer/Dancer2) exposes routes through
  # a keyword DSL exported by `use Dancer2`:
  #
  #   get  '/'            => sub { ... };
  #   post '/users'       => sub { ... };
  #   del  '/users/:id'   => sub { ... };   # `del`, not `delete`
  #   any  ['get','post'] => '/feed' => sub { ... };
  #   any  '/all'         => sub { ... };   # every HTTP verb
  #
  #   prefix '/api' => sub {                 # block-scoped prefix
  #     get '/status' => sub { ... };        # => /api/status
  #   };
  #   prefix '/v2';                          # procedural prefix
  #   get '/ping' => sub { ... };            # => /v2/ping
  #
  # Route paths support named placeholders (`:id`, with optional type
  # constraints `:id[Int]`), splat (`*`) / megasplat (`**`) wildcards, and
  # regex routes (`qr{...}`). Handlers read input through the modern
  # accessors (`route_parameters`, `query_parameters`, `body_parameters`,
  # `cookies`, `request->header`, `upload`) as well as the legacy
  # `param`/`params` helpers.
  class Dancer2 < PerlEngine
    analyzer_for "perl_dancer2"

    private alias Input = Helper::Input

    # Verb spellings accepted inside an `any [...]` method list. Dancer2
    # normalizes `del` to `delete` and registers HEAD alongside GET, so the
    # arrayref form takes both the route-keyword spelling (`del`) and the
    # HTTP-method spelling (`delete`, `head`).
    ANY_LIST_VERBS = %w[get head post put del delete patch options]
    ANY_METHODS    = %w[GET POST PUT DELETE PATCH OPTIONS HEAD]

    VERB_STRING_RE  = /^\s*(get|post|put|patch|options|del)(?:\s*\(\s*|\s+)(['"])([^'"]*)\2/
    VERB_QR_RE      = /^\s*(get|post|put|patch|options|del)(?:\s*\(\s*|\s+)qr\s*(?:\{([^}]*)\}|\/((?:[^\/\\]|\\.)*)\/|!([^!]*)!|#([^#]*)#|\(([^)]*)\))/
    ANY_LIST_RE     = /^\s*any\s*\(?\s*\[([^\]]*)\]\s*=>\s*(['"])([^'"]*)\2/
    ANY_BARE_RE     = /^\s*any(?:\s*\(\s*|\s+)(['"])([^'"]*)\1/
    PREFIX_BLOCK_RE = /^\s*prefix\s+(['"])([^'"]*)\1\s*=>\s*sub\b/
    PREFIX_RESET_RE = /^\s*prefix\s+(?:undef|''|""|'\/'|"\/")\s*;/
    PREFIX_PROC_RE  = /^\s*prefix\s+(['"])([^'"]*)\1\s*;/
    CODEREF_RE      = /=>\s*\\&\s*([A-Za-z_]\w*)/
    ROUTE_MARKER_RE = /\b(?:get|post|put|patch|options|del|any)\b/

    private struct RouteHit
      property url, methods, statement_index, handler_name

      def initialize(@url : String,
                     @methods : Array(String),
                     @statement_index : Int32,
                     @handler_name : String?)
      end
    end

    def analyze
      include_callee = callees_needed?
      ordered_file_scan do |path|
        analyze_file(path, include_callee)
      end.each { |file_endpoints| result.concat(file_endpoints) }
      result
    end

    def analyze_file(path : String) : Array(Endpoint)
      analyze_file(path, callees_needed?)
    end

    private def analyze_file(path : String, include_callee : Bool) : Array(Endpoint)
      ext = File.extname(path)
      return [] of Endpoint unless ext == ".pl" || ext == ".pm" ||
                                   ext == ".psgi" || ext == ".t"
      return [] of Endpoint if perl_test_path?(path, ext)

      content = read_file_content(path)
      analyze_content(content, path, include_callee)
    end

    def analyze_content(content : String, file_path : String) : Array(Endpoint)
      analyze_content(content, file_path, false)
    end

    def analyze_content(content : String, file_path : String, include_callee : Bool) : Array(Endpoint)
      return [] of Endpoint unless content.matches?(ROUTE_MARKER_RE)

      source = PerlEngine.source_index(content, nested_callbacks: true)
      # Lite and Dancer2 share verb names. Check actual imports so an
      # example in POD or a comment cannot switch the framework.
      if content.includes?("Mojolicious::Lite") && source.statements.any? { |stmt| stmt.text.matches?(/\Ause\s+Mojolicious::Lite\b/) }
        return [] of Endpoint unless source.statements.any?(&.text.matches?(/\Ause\s+Dancer2\b/))
      end
      routes = collect_routes(source)
      return [] of Endpoint if routes.empty?

      named = source.named_subs if routes.any?(&.handler_name)
      endpoints = [] of Endpoint
      routes.each do |route|
        index = route.statement_index
        handler = route.handler_name
        body_index = handler ? named.try(&.[handler]?) : index
        body = source.body(body_index) if body_index
        inputs = body.try { |text, _| extract_inputs(text) }
        callees = Noir::PerlCalleeExtractor.callees_for_body(body[0], file_path, body[1]) if include_callee && body

        path_params = Noir::URLPath.params(route.url, Noir::URLPath::COLON_ASCII, Noir::URLPath::NAMED_CAPTURE)

        route.methods.each do |method|
          endpoint = Endpoint.new(route.url, method)
          endpoint.details = Details.new(PathInfo.new(file_path, source.statements[index].row))
          path_params.each { |param| endpoint.push_param(param) unless param.name.empty? }
          inputs.try &.each { |input| endpoint.push_param(input.param(method)) }
          Noir::PerlCalleeExtractor.attach_to(endpoint, callees) if callees
          endpoints << endpoint
        end
      end

      endpoints
    end

    # Walk the file tracking brace depth so block-scoped `prefix` calls
    # propagate to the routes nested inside them, while procedural
    # `prefix '/x';` declarations set a running top-level prefix.
    private def collect_routes(source : Noir::PerlSourceIndex) : Array(RouteHit)
      routes = [] of RouteHit
      prefix_stack = [] of Tuple(Int32, String, String)
      proc_prefix = ""

      source.statements.each_with_index do |statement, index|
        depth = statement.depth
        while !prefix_stack.empty? && prefix_stack.last[0] >= depth
          prefix_stack.pop
        end
        line = statement.text
        if line.starts_with?("prefix")
          if block = line.match(PREFIX_BLOCK_RE)
            segment = normalize_prefix(block[2])
            prefix_stack << {depth, segment, join_url(current_prefix(proc_prefix, prefix_stack), segment)}
          elsif line.matches?(PREFIX_RESET_RE)
            proc_prefix = ""
            cumulative = proc_prefix
            prefix_stack.each_with_index do |entry, entry_index|
              cumulative = join_url(cumulative, entry[1])
              prefix_stack[entry_index] = {entry[0], entry[1], cumulative}
            end
          elsif (proc = line.match(PREFIX_PROC_RE)) && prefix_stack.empty?
            proc_prefix = normalize_prefix(proc[2])
          end
        elsif dancer_route_lead?(line)
          if route = line_to_route(line, index, current_prefix(proc_prefix, prefix_stack))
            routes << route
          end
        end
      end

      routes
    end

    private def current_prefix(proc_prefix : String, prefix_stack : Array(Tuple(Int32, String, String))) : String
      prefix_stack.last?.try(&.[2]) || proc_prefix
    end

    private def line_to_route(line : String, index : Int32, prefix : String) : RouteHit?
      handler = line.includes?("\\&") ? line.match(CODEREF_RE).try(&.[1]) : nil

      if m = line.match(VERB_STRING_RE)
        url = join_url(prefix, m[3])
        RouteHit.new(url, [http_method(m[1])], index, handler)
      elsif line.includes?("qr") && (m = line.match(VERB_QR_RE))
        body = m[2]? || m[3]? || m[4]? || m[5]? || m[6]? || ""
        url = join_url(prefix, regex_route_path(body))
        RouteHit.new(url, [http_method(m[1])], index, handler)
      elsif m = line.match(ANY_LIST_RE)
        url = join_url(prefix, m[3])
        methods = methods_from_list(m[1])
        return if methods.empty?
        RouteHit.new(url, methods, index, handler)
      elsif m = line.match(ANY_BARE_RE)
        url = join_url(prefix, m[2])
        RouteHit.new(url, ANY_METHODS, index, handler)
      end
    end

    private def dancer_route_lead?(leading : String) : Bool
      leading.starts_with?("get") || leading.starts_with?("post") ||
        leading.starts_with?("put") || leading.starts_with?("patch") ||
        leading.starts_with?("options") || leading.starts_with?("del") ||
        leading.starts_with?("any")
    end

    private def http_method(verb : String) : String
      v = verb.downcase
      v == "del" ? "DELETE" : v.upcase
    end

    private def methods_from_list(spec : String) : Array(String)
      methods = [] of String
      spec.scan(/[A-Za-z]+/) do |m|
        token = m[0].downcase
        next if token == "qw"
        methods << http_method(token) if ANY_LIST_VERBS.includes?(token)
      end
      methods.uniq
    end

    # Best-effort URL for a regex route (`qr{/product/(\d+)}`): use the
    # pattern body as the path so the endpoint stays visible, anchor it
    # at `/`, and surface named captures (`(?<id>...)`) as path params.
    private def regex_route_path(body : String) : String
      path = body.strip
      path = path.lchop('^') if path.starts_with?('^')
      path = path.rchop('$') if path.ends_with?('$')
      return "/" if path.empty?
      path.starts_with?('/') ? path : "/#{path}"
    end

    COLLECTIONS     = {"route_parameters" => "path", "query_parameters" => "query", "body_parameters" => "form", "cookies" => "cookie"}
    REQUEST         = /(?:request\s*(?:\(\s*\)\s*)?|\$(?:req|request)\s*)->\s*/
    COLLECTION_READ = /(?<![:\w>$@%])(?:#{REQUEST})?(route_parameters|query_parameters|body_parameters|params|cookies)\s*(?:\(\s*\)\s*)?->\s*(?:#{Helper::HASH_KEY}|get(?:_all)?\s*\(\s*['"]([^'"]+)['"]\s*\))/
    SINGLE_READ     = /(?<![:\w>$@%])(?:#{REQUEST})?(param|upload|cookie)(?:\s*\(\s*['"]([^'"]+)['"]\s*\)|\s+['"]([^'"]+)['"](?!\s*(?:=>|,)))/
    HEADER_READ     = /(?<![:\w>$@%])#{REQUEST}(?:headers\s*->\s*)?header\s*\(\s*['"]([^'"]+)['"]\s*\)/

    private def extract_inputs(body : String) : Array(Input)
      inputs = [] of Input
      expression = Noir::PerlSourceIndex::Expression.new(body)
      if body.includes?("->")
        expression.each_match(COLLECTION_READ) do |match|
          name = match[2]? || match[3]? || match[4]? || match[5]
          inputs << Input.new(name, COLLECTIONS[match[1]]?)
        end
        if body.includes?("header")
          expression.each_match(HEADER_READ) { |match| inputs << Input.new(match[1], "header") }
        end
      end
      if body.includes?("param") || body.includes?("upload") || body.includes?("cookie")
        expression.each_match(SINGLE_READ) do |match|
          source = case match[1]
                   when "upload" then "form"
                   when "cookie" then "cookie"
                   end
          inputs << Input.new(match[2]? || match[3], source)
        end
      end
      inputs
    end

    private def normalize_prefix(prefix : String) : String
      cleaned = prefix.strip
      return "" if cleaned.empty? || cleaned == "/"
      cleaned
    end

    private def join_url(prefix : String, leaf : String) : String
      cleaned_leaf = leaf.includes?('[') ? strip_type_constraints(leaf) : leaf
      Noir::URLPath.normalize(Noir::URLPath.join(prefix, cleaned_leaf, :preserve_root_prefix), trim: true)
    end

    # Drop Dancer2 type constraints (`:id[Int]`) from the displayed URL
    # while leaving the placeholder name intact.
    private def strip_type_constraints(path : String) : String
      path.gsub(/(:[A-Za-z_][A-Za-z0-9_]*)\[[^\]]*\]/, "\\1")
    end
  end
end
