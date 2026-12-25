require "../../engines/php_engine"

module Analyzer::Php
  # Phalcon (https://phalcon.io/) is a PHP framework implemented as a C
  # extension. It exposes two independent routing styles that real apps mix
  # freely in the same codebase:
  #
  #   * Micro — a Slim-style DSL: `$app->get('/path', function () {...});`,
  #     optionally grouped with `Phalcon\Mvc\Micro\Collection`.
  #   * MVC — `Phalcon\Mvc\Router::add()` (+ `addGet`/`addPost`/…, optionally
  #     grouped with `Phalcon\Mvc\Router\Group`), PHPDoc annotation routing
  #     (`@RoutePrefix`/`@Get`/`@Route`) and convention-based
  #     controller/action dispatch (`ProductsController::showAction` ->
  #     `/products/show`).
  class Phalcon < PhpEngine
    analyzer_for "php_phalcon"

    def analyze
      @phalcon_controller_base_names = build_phalcon_controller_base_names
      super
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")

      include_callee = callees_needed?
      content = read_file_content(path)
      return endpoints unless phalcon_relevant?(content) || extends_phalcon_controller_base?(path, content)
      lexer = Noir::PhpLexer.new(content)
      content = lexer.without_comments

      endpoints.concat(programmatic_routes(content, path, include_callee))
      endpoints.concat(analyze_annotation_routes(path, content, lexer, include_callee))
      endpoints.concat(analyze_convention_routes(path, content, include_callee))

      endpoints.uniq { |endpoint| {endpoint.method, endpoint.url} }
    end

    # Every PHP analyzer is fed every `.php` file in a project-wide scan, so
    # this gate is the only thing keeping Phalcon off other frameworks'
    # route/controller files. "Phalcon" itself is unambiguous — no other
    # ecosystem framework spells this namespace — so a plain substring match
    # is safe without the narrower `use X\Y;`-only matching Laminas needs
    # against the generic word "Zend".
    PHALCON_MARKER_RE = /Phalcon\\/

    private def phalcon_relevant?(content : String) : Bool
      content.matches?(PHALCON_MARKER_RE)
    end

    # Real Phalcon apps overwhelmingly route concrete controllers through a
    # shared local base — `phalcon/invo` and `phalcon/vokuro` (the
    # framework's own reference apps) both name it `ControllerBase` — rather
    # than extending `Phalcon\Mvc\Controller` directly. A concrete
    # `ProductsController extends ControllerBase` file has no reason to
    # mention `Phalcon\` itself, so the marker gate above would otherwise
    # miss the entire app.
    #
    # This resolves exactly one level of indirection: collect every class
    # name that *directly* extends `Phalcon\Mvc\Controller` in each Composer
    # project (computed before workers start), then admit a file
    # whose class extends one of those names even without its own `Phalcon\`
    # reference. A second-level base (a `ControllerBase` that itself extends
    # a *third* local class before reaching `Phalcon\Mvc\Controller`) is not
    # resolved — a deliberate, bounded trade-off against building a full
    # cross-file import graph for this one case.
    @phalcon_controller_base_names : Hash(String, Set(String))? = nil

    private def phalcon_project_scope(path : String) : String
      project = composer_project_root(path)
      project.empty? ? php_base_path_for(path) : project
    end

    private def build_phalcon_controller_base_names : Hash(String, Set(String))
      names = {} of String => Set(String)

      php_source_files.each do |file|
        next unless scan_accepts?(file)
        file_content = read_file_content(file)
        # `Phalcon\Mvc\Controller` also matches a bare `use Phalcon\Mvc\
        # Controller;` import — the shape `ControllerBase` itself uses
        # (`class ControllerBase extends Controller`), not just a fully-
        # qualified `extends \Phalcon\Mvc\Controller`.
        next unless file_content.includes?("Phalcon\\Mvc\\Controller")
        file_content = php_code(file_content)
        next unless file_content.includes?("Phalcon\\Mvc\\Controller")

        file_content.scan(/class\s+(\w+)\s+extends\s+\\?([\w\\]+)\b/) do |m|
          next unless m[2].split('\\').last == "Controller"
          (names[phalcon_project_scope(file)] ||= Set(String).new) << m[1]
        end
      end

      names
    end

    private def phalcon_controller_base_names_for(path : String) : Set(String)?
      names = @phalcon_controller_base_names || build_phalcon_controller_base_names
      names[phalcon_project_scope(path)]?
    end

    private def extends_phalcon_controller_base?(path : String, content : String) : Bool
      bases = phalcon_controller_base_names_for(path)
      return false unless bases

      content.scan(/class\s+\w+\s+extends\s+\\?([\w\\]+)\b/) do |m|
        return true if bases.includes?(m[1].split('\\').last)
      end
      false
    end

    # `->get(...)`/`->add(...)` are not unique to routing in a Phalcon app:
    # `Phalcon\Config`/`Phalcon\Di` objects answer to `->get($key, $default)`
    # (a 2-arg call shape identical to a route registration) and
    # `Phalcon\Validation` answers to `->add($field, $validator)`. Both are
    # extremely common in real Phalcon code — a `config->get('adapter',
    # 'Unknown')` or `validator->add('email', new Uniqueness(...))` call in a
    # model or service provider would otherwise read as a phantom route.
    # These are the receiver names real Phalcon apps conventionally use for
    # those non-routing services; a variable holding an actual Micro app,
    # Router or route Collection/Group is never named one of these.
    NON_ROUTE_RECEIVERS = Set{
      "config", "di", "container", "session", "cookies", "request",
      "response", "validator", "validation", "flash", "filter", "tag",
      "assets", "view", "dispatcher", "acl", "security", "crypt", "cache",
      "eventsmanager", "logger", "translate", "url", "escaper",
      "modelsmanager", "transactionmanager", "annotations",
    }

    private def route_receiver?(name : String) : Bool
      !NON_ROUTE_RECEIVERS.includes?(name.downcase)
    end

    # Micro collections and MVC router groups both use setPrefix.
    private def programmatic_routes(content : String, path : String, include_callee : Bool) : Array(Endpoint)
      parser = Noir::PhpBlockParser.new(content)
      offsets = Noir::CharOffsets.new(content)
      prefixes = {} of String => String
      parser.calls.each do |call|
        next unless call.name.downcase == "setprefix"
        prefix = parser.literal(call.argument(0, "prefix")) || next
        prefixes[call.receiver] ||= prefix
      end
      endpoints = [] of Endpoint
      skip_to = 0
      parser.calls.each do |call|
        next if call.start < skip_to || call.operator != "->" || !call.receiver.starts_with?('$')
        next unless route_receiver?(call.receiver.lchop('$'))
        verb = call.name.upcase
        method = verb.lchop("ADD")
        next unless verb.in?("MAP", "ADD") || ANY_ROUTE_HTTP_METHODS.includes?(method)
        route = parser.literal(call.argument(0, "pattern", "routePattern")) || next
        handler = call.argument(1, "handler", "paths")
        next if !handler && !verb.starts_with?("ADD")
        skip_to = call.stop
        url = build_full_path(prefixes[call.receiver]? || "", normalize_phalcon_route_path(route))
        methods = [method]
        if verb.in?("MAP", "ADD")
          via = parser.chain(call).find { |link| link.name.downcase == "via" }
          spec = via.try(&.argument(0, "httpMethods")) || call.argument(2, "httpMethods")
          methods = spec ? extract_http_methods(parser.text(spec)) : [] of String
          methods << "GET" if methods.empty?
        end
        closure = parser.closure(handler)
        body = closure.try { |node| parser.text(node.body) }
        params = extract_brace_path_params(url)
        params.concat(extract_handler_params(body)) if body
        methods.each do |http_method|
          endpoint = Endpoint.new(url, http_method, dedup_params(params), Details.new(PathInfo.new(path)))
          attach_handler_callees(endpoint, body, path, closure.try { |node| offsets.line(node.body.begin) }) if include_callee
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def extract_http_methods(text : String) : Array(String)
      methods = [] of String
      text.scan(/['"]?(GET|POST|PUT|PATCH|DELETE|OPTIONS|HEAD)['"]?/i) do |m|
        methods << m[1].upcase
      end
      methods.uniq
    end

    # 5. PHPDoc annotation routing:
    #      /**
    #       * @RoutePrefix('/api/products')
    #       */
    #      class ProductsController extends Controller {
    #          /** @Get('/search') */
    #          public function searchAction() {}
    #          /** @Route('/save', methods={'POST', 'PUT'}) */
    #          public function saveAction() {}
    #      }
    ANNOTATION_VERB_RE  = /@(Get|Post|Put|Patch|Delete|Options|Head)\s*\(\s*['"]([^'"]+)['"]/
    ANNOTATION_ROUTE_RE = /@Route\s*\(\s*['"]([^'"]+)['"]([^)]*)\)/m

    private record PhalconClassScope, path : String, body_start : Int32, body_end : Int32

    private def analyze_annotation_routes(path : String, content : String, lexer : Noir::PhpLexer, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless content.includes?("@RoutePrefix") ||
                              content.includes?("@Route") ||
                              content.matches?(ANNOTATION_VERB_RE)

      details = Details.new(PathInfo.new(path))
      class_scopes = extract_class_route_prefixes(content)

      pos = 0
      while m = content.match(ANNOTATION_VERB_RE, pos)
        pos = m.end(0)
        next if lexer.literal?(m.begin(0))
        method = m[1].upcase
        route_path = m[2]

        method_body = extract_php_method_body_after(content, pos)
        prefix = class_prefix_for_position(class_scopes, m.begin(0))
        full_path = build_full_path(prefix, normalize_phalcon_route_path(route_path))

        params = extract_brace_path_params(full_path)
        params.concat(extract_handler_params(method_body[0])) if method_body
        params = dedup_params(params)

        endpoint = Endpoint.new(full_path, method, params, details.dup)
        attach_method_callees(endpoint, method_body, path) if include_callee
        endpoints << endpoint
      end

      pos = 0
      while m = content.match(ANNOTATION_ROUTE_RE, pos)
        pos = m.end(0)
        next if lexer.literal?(m.begin(0))
        route_path = m[1]
        rest = m[2]

        methods = extract_http_methods(rest)
        methods = ["GET"] if methods.empty?

        method_body = extract_php_method_body_after(content, pos)
        prefix = class_prefix_for_position(class_scopes, m.begin(0))
        full_path = build_full_path(prefix, normalize_phalcon_route_path(route_path))

        params = extract_brace_path_params(full_path)
        params.concat(extract_handler_params(method_body[0])) if method_body
        params = dedup_params(params)

        methods.each do |http_method|
          endpoint = Endpoint.new(full_path, http_method, params, details.dup)
          attach_method_callees(endpoint, method_body, path) if include_callee
          endpoints << endpoint
        end
      end

      endpoints
    end

    private def extract_class_route_prefixes(content : String) : Array(PhalconClassScope)
      scopes = [] of PhalconClassScope
      class_regex = /\bclass\s+\w+[^{]*\{/m
      offset = 0

      while class_match = content.match(class_regex, offset)
        class_start = class_match.begin(0)
        brace_pos = class_match.end(0) - 1
        class_end = find_matching_php_close_brace(content, brace_pos)
        if class_end
          prefix = route_prefix_before_class(content, class_start)
          scopes << PhalconClassScope.new(prefix, brace_pos + 1, class_end) if prefix
          offset = class_end + 1
        else
          offset = class_match.end(0)
        end
      end

      scopes
    end

    private def route_prefix_before_class(content : String, class_start : Int32) : String?
      lookbehind_start = Math.max(0, class_start - 600)
      preceding = content[lookbehind_start...class_start]
      m = preceding.match(/@RoutePrefix\s*\(\s*['"]([^'"]+)['"]/)
      m ? m[1] : nil
    end

    private def normalize_phalcon_route_path(route : String) : String
      normalized = Noir::URLPath.normalize(route, *Noir::URLPath::BRACE_THEN_COLON, collapse: true, trim: true)
      normalize_php_interpolation(normalized)
    end

    private def class_prefix_for_position(scopes : Array(PhalconClassScope), pos : Int32) : String
      scope = scopes.find { |s| pos >= s.body_start && pos < s.body_end }
      scope ? scope.path : ""
    end

    # 6. Convention-based controller/action dispatch: a public `fooAction`
    #    method on a controller extending `Phalcon\Mvc\Controller` maps to
    #    `/{controller}/{action}` (default action `index` is omitted), with
    #    any action parameters appended as positional path segments —
    #    `showAction($id)` on `ProductsController` -> `/products/show/{id}`.
    #
    #    Skipped entirely for controllers that already use PHPDoc annotation
    #    routing (case 5): an app wired with `RouterAnnotations` typically
    #    replaces the default convention router outright, so guessing
    #    convention routes alongside real annotation routes would invent
    #    endpoints that are never actually reachable.
    CONTROLLER_CLASS_RE = /class\s+(\w+)Controller\s+extends\s+\\?([\w\\]+)\b[^{]*\{/
    ACTION_METHOD_RE    = /public\s+function\s+(\w+)Action\s*\(([^)]*)\)/

    private def analyze_convention_routes(path : String, content : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints if content.includes?("@RoutePrefix") ||
                          content.includes?("@Route") ||
                          content.matches?(ANNOTATION_VERB_RE)

      class_match = content.match(CONTROLLER_CLASS_RE)
      return endpoints unless class_match

      # `extends \Phalcon\Mvc\Controller` (or a bare `extends Controller`
      # backed by a `use Phalcon\Mvc\Controller;` import) is the direct
      # case; anything else must resolve to a project-wide base collected
      # by `phalcon_controller_base_names` (see `extends_phalcon_controller_
      # base?` above) — the `ControllerBase` indirection real Phalcon apps
      # (phalcon/invo, phalcon/vokuro) actually use.
      parent_short = class_match[2].split('\\').last
      recognized_base = if parent_short == "Controller"
                          content.includes?("Phalcon\\Mvc\\Controller")
                        else
                          phalcon_controller_base_names_for(path).try(&.includes?(parent_short)) || false
                        end
      return endpoints unless recognized_base

      controller_name = class_match[1].downcase
      details = Details.new(PathInfo.new(path))

      pos = 0
      while m = content.match(ACTION_METHOD_RE, pos)
        action_name = m[1].downcase
        params_sig = m[2]
        after_signature = m.end(0)
        pos = after_signature

        brace_pos = content.index('{', after_signature)
        next unless brace_pos

        body_end = find_matching_php_close_brace(content, brace_pos)
        method_body = body_end ? {content[(brace_pos + 1)...body_end], line_number_for_index(content, brace_pos)} : nil
        pos = body_end + 1 if body_end

        segments = [controller_name]
        segments << action_name unless action_name == "index"
        route_path = "/" + segments.join("/")
        route_path = "/" if controller_name == "index" && action_name == "index"

        positional_params = extract_positional_param_names(params_sig)
        route_path += positional_params.map { |name| "/{#{name}}" }.join unless route_path == "/"

        params = extract_brace_path_params(route_path)
        params.concat(extract_handler_params(method_body[0])) if method_body
        params = dedup_params(params)

        endpoint = Endpoint.new(route_path, "GET", params, details.dup)
        attach_method_callees(endpoint, method_body, path) if include_callee
        endpoints << endpoint
      end

      endpoints
    end

    private def extract_positional_param_names(params_sig : String) : Array(String)
      names = [] of String
      params_sig.scan(/\$(\w+)/) do |m|
        names << m[1]
      end
      names
    end

    # Request/response accessors a Phalcon handler (Micro closure, MVC
    # controller action, or annotation-routed action) reads incoming data
    # through. `$this->request`/`$this->cookies` are available in every one
    # of those contexts — Phalcon binds Micro closures to the application
    # instance, so `$this` resolves the same way it does inside a
    # controller action.
    INPUTS = {
      "request"    => {"getQuery" => "query", "getPost" => "form", "getPut" => "form", "getPatch" => "form", "get" => "query", "getHeader" => "header"},
      "cookies"    => {"get" => "cookie"},
      "dispatcher" => {"getParam" => "path"},
    }

    private def extract_handler_params(body : String) : Array(Param)
      parser = Noir::PhpBlockParser.new(body, php_mode: true)
      parser.calls.compact_map do |call|
        owner = call.receiver.split("->").last
        type = INPUTS[owner]?.try(&.[call.name]?) || next
        key = parser.literal(call.argument(0, "name")) || next
        Param.new(key, "", type)
      end
    end
  end
end
