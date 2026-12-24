require "../../../models/analyzer"
require "../../../miniparsers/zig_source_index"
require "../../../utils/url_path"

module Analyzer::Zig
  # http.zig (httpz) registers routes on a router object:
  #
  #   router.get("/api/user/:id", getUser, .{});
  #   router.post("/api/users", createUser, .{});
  #   router.all("/*", notFound, .{});
  #   router.method("TEA", "/", teaList, .{});
  #
  # Prefixed groups compose: `var admin = router.group("/admin", .{});`
  # followed by `admin.get("/users", …)` yields `/admin/users`. The handler
  # is the second argument; its function body supplies the callees.
  class Httpz < Analyzer
    analyzer_for "zig_httpz"

    VERBS       = %w[get post put delete head patch trace options connect all]
    VERB_METHOD = {
      "get" => "GET", "post" => "POST", "put" => "PUT", "delete" => "DELETE",
      "head" => "HEAD", "patch" => "PATCH", "trace" => "TRACE",
      "options" => "OPTIONS", "connect" => "CONNECT", "all" => "ANY",
    }

    GROUP_RE = /(?:(?:var|const)\s+)?(\w+)\s*=\s*(\w+)\s*\.\s*group\s*\(\s*"([^"]*)"/
    # The handler is the 2nd argument. It can be a plain/qualified identifier
    # (`getUser`, `Users.list`) or a `@"…"` quoted identifier — Zig spells a
    # reserved word used as a name that way, so `router.get("/error", @"error")`
    # is idiomatic. The `@"…"` alternative keeps that form from being dropped.
    ROUTE_RE  = /(\w+)\s*\.\s*(get|post|put|delete|head|patch|trace|options|connect|all)\s*\(\s*"(\/[^"]*)"\s*,\s*(@"[^"]*"|[A-Za-z_][\w.]*)/
    METHOD_RE = /(\w+)\s*\.\s*method\s*\(\s*"([^"]*)"\s*,\s*"(\/[^"]*)"\s*,\s*(@"[^"]*"|[A-Za-z_][\w.]*)/
    # Route gate tolerates common Zig whitespace before route paths and group
    # calls, as the route patterns themselves do.
    ROUTE_SIGNAL_RE = /\(\s*"\/|\.group\s*\(/

    def analyze
      include_callee = callees_needed?

      all_files.each do |path|
        next unless path.ends_with?(".zig")
        next if Noir::ZigCalleeExtractor.vendored_framework_path?(base_relative_path(path))
        content = read_file_content(path)
        # Route-bearing files don't always reference `httpz` literally — a
        # common layout registers routes in a helper `fn group(router: *Foo)`
        # whose file only imports an app-local `Router` alias (book-store's
        # `api/category.zig`). Gate on a cheap routing signal (a `/…` string
        # argument, or a `.group(` call) instead of the framework name so
        # those files are still scanned. The analyzer only runs at all when
        # the project is already detected as httpz.
        next unless content.matches?(ROUTE_SIGNAL_RE)
        process_file(path, content, include_callee)
      end

      @result
    end

    private def process_file(path : String, content : String, include_callee : Bool)
      syntax = Noir::ZigSourceIndex.new(content)
      text = syntax.text
      line_starts = syntax.line_starts
      # Routes registered inside `test { … }` blocks are test fixtures (and, in
      # an httpz framework source vendored as a loose file, its own self-tests),
      # not runtime endpoints. Reuse the non-code strip from `prepare`.
      test_blocks = syntax.tests
      bodies = if include_callee
                 table = syntax.functions(path)
                 Noir::ZigCalleeExtractor.function_bodies_from(table, path)
               else
                 {} of String => Noir::ZigCalleeExtractor::FunctionBody
               end
      callee_cache = {} of String => Array(Noir::ZigCalleeExtractor::Entry)

      events = [] of NamedTuple(kind: Symbol, off: Int32, receiver: String, name: String, prefix: String, method: String, route: String, handler: String)
      text.scan(GROUP_RE) do |m|
        events << {kind: :group, off: m.begin(0) || 0, receiver: m[2], name: m[1], prefix: m[3], method: "", route: "", handler: ""}
      end
      text.scan(ROUTE_RE) do |m|
        events << {kind: :route, off: m.begin(0) || 0, receiver: m[1], name: "", prefix: "", method: VERB_METHOD[m[2]], route: m[3], handler: m[4]}
      end
      text.scan(METHOD_RE) do |m|
        events << {kind: :route, off: m.begin(0) || 0, receiver: m[1], name: "", prefix: "", method: m[2].upcase, route: m[3], handler: m[4]}
      end
      events.sort_by! { |event| event[:off] }

      # A group binding can be inherited by inner blocks but must never
      # leak to a sibling function that reuses the receiver's name.
      group_prefixes = {} of Tuple(Int32, String) => String
      events.each do |event|
        offset = event[:off]
        next if Noir::ZigCalleeExtractor.in_test_block?(offset, test_blocks)
        prefix = ""
        syntax.each_scope(offset) do |scope|
          if bound = group_prefixes[{scope, event[:receiver]}]?
            prefix = bound
            break
          end
        end
        if event[:kind] == :group
          group_prefixes[{syntax.scope_at(offset), event[:name]}] = Noir::URLPath.join(prefix, event[:prefix])
          next
        end

        url = Noir::URLPath.join(prefix, event[:route])
        emit(path, line_starts, offset, url, event[:method], event[:handler], bodies, callee_cache, include_callee)
      end
    end

    private def emit(path, line_starts, offset, url, method, handler, bodies, callee_cache, include_callee)
      params = Noir::URLPath.params(url, Noir::URLPath::COLON_IDENT)
      line = Noir::ZigCalleeExtractor.line_at(line_starts, offset)
      details = Details.new(PathInfo.new(path, line))
      endpoint = Endpoint.new(url, method, params, details)

      if include_callee
        name = handler.includes?('.') ? handler.split('.').last : handler
        if body = bodies[name]?
          callees = callee_cache[name]? || (callee_cache[name] = Noir::ZigCalleeExtractor.callees_for_body(body[:body], body[:path], body[:start_line]))
          Noir::ZigCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
        end
      end

      @result << endpoint
    end
  end
end
