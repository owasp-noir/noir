require "../../../miniparsers/lua_source_index"
require "../../../models/analyzer"
require "../../../miniparsers/lua_callee_extractor"

module Analyzer::Lua
  # Lapis is a Lua/MoonScript web framework on top of OpenResty. Routes
  # can be expressed in several styles:
  #
  #   * Method-specific calls — `app:get("/path", handler)`,
  #     `app:post`, `app:put`, `app:delete`, `app:patch`,
  #     `app:head`, `app:options`.
  #   * Generic `app:match(path, handler)` and the named
  #     `app:match("name", "/path", handler)` form, both of which
  #     dispatch on any HTTP method.
  #   * Application-table style: `["/path"] = "handler_name"`,
  #     `["/path"] = function(self) ... end`, or a table keyed by the
  #     verbs the path implements — `["/path"] = { GET = ..., DELETE = ... }`,
  #     which Lapis dispatches through `respond_to` and which answers 405
  #     for every verb it does not name.
  #   * MoonScript class actions: `"/path": =>` and the named form
  #     `[name: "/path"]: =>`.
  #
  # Path parameters use `:name` and splats use `*name`, which already
  # match noir's URL convention so they are surfaced verbatim. Lapis
  # route patterns additionally carry Lua-pattern constraints
  # (`:id[%d]`, `:slug[%w]`) and optional groups (`(/page/:page)`),
  # neither of which belong in a concrete URL — both are normalised
  # away. Sub-apps mounted with `app:include(...)` carry an
  # `app.path = "/prefix"` that every route inherits, so the prefix is
  # detected per file and prepended to the routes bound on that app.
  class Lapis < Analyzer
    analyzer_for "lua_lapis"

    HTTP_METHODS     = %w[GET POST PUT DELETE PATCH HEAD OPTIONS]
    FALLBACK_METHODS = ["GET", "POST", "PUT", "DELETE", "PATCH"]
    APP_VAR_RE       = /(?:^|[^A-Za-z0-9_])(?:local\s+)?([A-Za-z_]\w*)\s*=\s*lapis\.Application(?:\b|:extend|\s*\()/
    APP_PATH_RE      = /(?:^|[^A-Za-z0-9_.])([A-Za-z_]\w*)\.path\s*=\s*(['"])([^'"]*)\2/
    MOON_PATH_RE     = /@path\s*:\s*(['"])([^'"]*)\1/
    # `moonscript_action?`'s two OR-ed String#includes? scans, folded into
    # one precompiled union so the boolean gate costs a single PCRE2 match
    # instead of up to two naive substring scans.
    MOON_ACTION_MARKER_RE = Regex.union("=>", "respond_to")
    RESPOND_TO            = "respond_to"
    # Literal values a Lapis route entry can never hold.
    NON_HANDLER_KEYWORDS = %w[true false nil]

    def analyze
      include_callee = callees_needed?

      get_files_by_extensions([".lua", ".moon"]).each do |path|
        # Skip Busted / OpenResty spec files. Lapis's own
        # `spec/**/*_spec.moon` and `spec_openresty/`/`spec_cqueues/`
        # trees define ~143 phantom routes against inline test
        # apps. Production Lua never adopts the `_spec` filename
        # or the `spec*/` directory layout.
        next if lapis_test_path?(path)

        content = read_file_content(path)
        process_file(path, content, include_callee)
      end

      @result
    end

    # Busted convention: `<name>_spec.lua` / `<name>_spec.moon`,
    # plus `spec/` / `spec_<variant>/` (e.g. `spec_openresty/`,
    # `spec_cqueues/`) directories anywhere in the path *below*
    # the configured `base_paths` root. The filename suffix is
    # unambiguous anywhere in the tree; the directory match is
    # anchored against `base_paths` (so our own fixture tree under
    # `spec/functional_test/fixtures/lua/...` doesn't accidentally
    # match) but otherwise walks every relative segment — vendored
    # Lapis sources frequently live at `<project>/lapis/spec/...`
    # and would slip past a top-segment-only check.
    private def lapis_test_path?(path : String) : Bool
      base = File.basename(path)
      return true if base.ends_with?("_spec.lua") || base.ends_with?("_spec.moon")
      expanded_path = Noir::PathScope.expand(path)

      base_paths.any? do |root|
        next false unless path_under_root?(expanded_path, root)

        expanded_root = Noir::PathScope.expand(root)
        expanded_root = expanded_root.rstrip('/') unless expanded_root == "/"
        tail = expanded_path[expanded_root.size..]?.try(&.lchop('/')) || ""
        tail.split('/').any? { |seg| seg == "spec" || seg.starts_with?("spec_") }
      end
    end

    private def process_file(path : String, content : String, include_callee : Bool)
      index = Noir::LuaSourceIndex.new(content)
      cleaned = index.source
      handler_bodies = if include_callee
                         Noir::LuaCalleeExtractor.function_bodies(content, path)
                       else
                         {} of String => Noir::LuaCalleeExtractor::FunctionBody
                       end
      app_vars = detect_app_vars(index.code)
      app_paths = detect_app_paths(cleaned, app_vars)
      moon_prefix = detect_moonscript_prefix(cleaned)

      emit_calls(path, content, index, include_callee, handler_bodies, app_vars, app_paths)
      emit_table_routes(path, content, index, include_callee, handler_bodies)
      emit_moonscript_routes(path, content, cleaned, include_callee, moon_prefix)
    end

    # Lapis projects typically bind their application to a `local app`,
    # but production code uses any variable name — `users_app`,
    # `api_app`, `dashboard` — and Lapis's own README opens with
    # `local app = lapis.Application()`. We surface every such
    # binding and accept `<var>:<verb>(...)` route calls against
    # them, falling back to the bare `app` identifier when no
    # binding is detected so legacy files keep working.
    private def detect_app_vars(cleaned : String) : Array(String)
      vars = Set(String).new
      if cleaned.includes?("lapis.Application")
        cleaned.scan(APP_VAR_RE) do |match|
          name = match[1]
          next if name == "local"
          vars << name
        end
      end
      vars << "app" if vars.empty?
      vars.to_a
    end

    # Sub-apps declare their mount prefix as `app.path = "/api/users"`.
    # When the app is `include`d by a parent every route is served
    # under that prefix, so `app:match("users", "", ...)` resolves to
    # `/api/users` and `app:match("user", "/:id", ...)` to
    # `/api/users/:id`. We map each application variable to its prefix
    # and only keep the binding when the variable is a known app var,
    # so unrelated `*.path` assignments (`parsed_url.path = ...`,
    # `manifest.path = ...`) never pollute the lookup.
    private def detect_app_paths(cleaned : String, app_vars : Array(String)) : Hash(String, String)
      known = app_vars.to_set
      paths = {} of String => String
      if cleaned.includes?(".path")
        cleaned.scan(APP_PATH_RE) do |match|
          var = match[1]
          next unless known.includes?(var)
          paths[var] = match[3]
        end
      end
      paths
    end

    # MoonScript Lapis controllers declare their mount prefix as a
    # class field — `@path: "/account"` — the MoonScript analogue of
    # Lua's `app.path = "/account"`. Without it every included
    # controller's `[list: "/list"]` route collapses to a bare `/list`
    # and distinct controllers' routes dedupe into one. We take the
    # first `@path` literal in the file (one Application class per file
    # is the universal convention) and prefix the file's MoonScript
    # class actions with it.
    private def detect_moonscript_prefix(cleaned : String) : String
      if cleaned.includes?("@path") && (match = cleaned.match(MOON_PATH_RE))
        match[2]
      else
        ""
      end
    end

    # `app:get "/path"`, `app:post("/path", handler)`, etc.
    # Also handles the named form `app:get("name", "/path", handler)`
    # documented in Lapis's README — when the first string isn't a
    # path, look for the second.
    private def emit_calls(path : String,
                           content : String,
                           index : Noir::LuaSourceIndex,
                           include_callee : Bool,
                           handler_bodies : Hash(String, Noir::LuaCalleeExtractor::FunctionBody),
                           app_vars : Array(String),
                           app_paths : Hash(String, String))
      index.calls.each do |call|
        var = call.receiver
        next unless var && app_vars.includes?(var)
        verb = call.name.upcase
        next unless HTTP_METHODS.includes?(verb) || call.name == "match"
        first = call.first || next
        literal = first.text.starts_with?("/") ? first : call.second
        next unless literal
        url = resolve_url(app_paths[var]?, literal.text)
        limits = call.limits(content, literal.finish)
        methods = call.name == "match" ? match_methods(index.code, call.start, limits[0]) : [verb]
        callees = include_callee ? route_call_callees(path, content, call.start, literal.finish, handler_bodies, limits) : [] of Noir::LuaCalleeExtractor::Entry
        emit_endpoint(path, content, call.start, url, methods, callees)
      end
    end

    private def match_methods(cleaned : String, route_offset : Int32, search_limit : Int32) : Array(String)
      region = cleaned[route_offset...search_limit]? || ""
      if region.includes?("respond_to")
        verbs = scan_respond_to_verbs(region)
        return verbs unless verbs.empty?
      end
      FALLBACK_METHODS
    end

    # Pull the HTTP verbs a `respond_to` table names. The verb must sit in
    # a table-key position — directly after the opening `(`/`{`, a `,`
    # separator, or a newline — so a verb-shaped token buried inside a
    # handler body (`local POST = …`, a `"POST: "` string, a nested
    # `{ DELETE = true }`) is not miscounted as a dispatched method.
    private def scan_respond_to_verbs(region : String) : Array(String)
      verbs = [] of String
      region.scan(/[\n{,(]\s*(GET|POST|PUT|DELETE|PATCH|HEAD|OPTIONS)\b\s*[=:]/) do |match|
        verb = match[1].upcase
        verbs << verb unless verbs.includes?(verb)
      end
      verbs
    end

    # `["/path"] = "handler"`, `["/path"] = function(self) ... end` and
    # `["/path"] = { GET = ..., DELETE = ... }` — application-table style.
    # The method set comes from the value when the value declares one
    # (see `table_route_methods`), and falls back to all verbs otherwise.
    private def emit_table_routes(path : String,
                                  content : String,
                                  index : Noir::LuaSourceIndex,
                                  include_callee : Bool,
                                  handler_bodies : Hash(String, Noir::LuaCalleeExtractor::FunctionBody))
      chars = index.offsets.chars
      content_chars : Array(Char)? = nil
      index.each_string_key do |url, route_offset, after_assignment|
        next unless url.starts_with?("/")
        next if non_handler_literal?(chars, index.skip_space(after_assignment))
        methods = table_route_methods(index, after_assignment) || FALLBACK_METHODS
        callees = if include_callee
                    source_chars = content_chars ||= content.chars
                    table_route_callees(path, source_chars, after_assignment, handler_bodies)
                  else
                    [] of Noir::LuaCalleeExtractor::Entry
                  end
        emit_endpoint(path, content, route_offset, url, methods, callees)
      end
    end

    # A Lapis application-table value is a handler: a function, a
    # `respond_to` table, or the string name of one. A boolean, `nil` or
    # a number never is, so `["/path"] = <literal>` is a lookup table
    # keyed by URL, not a route — Kong's
    # `ACCEPTS_YAML = { ["/config"] = true }` is the canonical example,
    # and it was fanning `/config` out to five methods.
    private def non_handler_literal?(chars : Array(Char), value_start : Int32) : Bool
      return false unless value_start < chars.size
      char = chars[value_start]
      return true if char.ascii_number?
      if (char == '-' || char == '.') && chars[value_start + 1]?.try(&.ascii_number?)
        return true
      end
      NON_HANDLER_KEYWORDS.any? { |keyword| keyword_at?(chars, value_start, keyword) }
    end

    private def keyword_at?(chars : Array(Char), index : Int32, keyword : String) : Bool
      return false unless index + keyword.size <= chars.size
      keyword.each_char_with_index do |char, offset|
        return false unless chars[index + offset] == char
      end
      !identifier_part?(chars[index + keyword.size]? || '\0')
    end

    # Only direct fields in the handler table or its methods subtable
    # participate in dispatch. Ignore keys in nested tables and strings.
    private def table_route_methods(index : Noir::LuaSourceIndex, after_assignment : Int32) : Array(String)?
      start = index.skip_space(after_assignment)
      if index.mask.match(/\Grespond_to\b/, start)
        start = index.skip_space(start + RESPOND_TO.size)
        start = index.skip_space(start + 1) if index.mask.chars[start]? == '('
      end
      return unless index.mask.chars[start]? == '{'
      keys = index.fields(start)
      verbs = keys.map(&.[0]).select { |name| HTTP_METHODS.includes?(name) }
      return verbs unless verbs.empty?
      if nested = keys.find { |name, _| name == "methods" }
        open = index.skip_space(nested[1])
        if index.mask.chars[open]? == '{'
          verbs = index.fields(open).map(&.[0]).select { |name| HTTP_METHODS.includes?(name) }
          return verbs unless verbs.empty?
        end
      end
      nil
    end

    private def skip_ws_chars(chars : Array(Char), index : Int32) : Int32
      cursor = index
      while cursor < chars.size && chars[cursor].whitespace?
        cursor += 1
      end
      cursor
    end

    # MoonScript class actions come in several shapes, all keyed by the
    # route path:
    #
    #   "/path": =>                              -- inline arrow (any verb)
    #   [name: "/path"]: =>                      -- named, inline arrow
    #   [name: "/path"]: respond_to { GET: => }  -- verb-specific handlers
    #   [name: "/path"]: capture_errors_json =>  -- wrapped arrow
    #   [name: "/path"]: capture_errors_json respond_to { ... }
    #
    # The earlier implementation only matched the two inline-arrow forms,
    # dropping every `respond_to` / wrapped handler — the dominant idiom
    # in real MoonScript Lapis apps. We now match the route header
    # regardless of what follows the `:` and inspect the action region to
    # recover the HTTP verbs (from a `respond_to` block) and callees.
    private def emit_moonscript_routes(path : String, content : String, cleaned : String, include_callee : Bool, moon_prefix : String)
      return unless path.ends_with?(".moon")
      # Bracketed named routes `[name: "/path"]:` are unambiguous Lapis
      # syntax, so we accept any action body. Bare `"/path":` keys are
      # only treated as routes when the path is rooted and the body
      # carries an action marker (`=>` / `respond_to`), so string→string
      # config tables in non-route files are not mistaken for endpoints.
      named = /(?:^|\n)[ \t]*\[\s*[A-Za-z_]\w*\s*:\s*(['"])([^'"]+)\1\s*\]\s*:/
      cleaned.scan(named) do |match|
        url = match[2]
        next unless url.starts_with?("/")
        emit_moonscript_route(path, content, cleaned, include_callee, moon_prefix, url,
          match.begin(2) || match.begin(0) || 0, match.end(0) || 0, require_action: false)
      end

      simple = /(?:^|\n)[ \t]*(['"])(\/[^'"]*)\1\s*:/
      cleaned.scan(simple) do |match|
        url = match[2]
        emit_moonscript_route(path, content, cleaned, include_callee, moon_prefix, url,
          match.begin(2) || match.begin(0) || 0, match.end(0) || 0, require_action: true)
      end
    end

    private def emit_moonscript_route(path : String, content : String, cleaned : String,
                                      include_callee : Bool, moon_prefix : String, url : String,
                                      route_offset : Int32, value_start : Int32, require_action : Bool)
      region = Noir::LuaCalleeExtractor.moonscript_value_region(cleaned, value_start)
      region_text = region ? region[0] : ""
      return if require_action && !moonscript_action?(region_text)

      methods = moonscript_methods(region_text)
      callees = include_callee ? moonscript_route_callees(path, content, value_start) : [] of Noir::LuaCalleeExtractor::Entry
      emit_endpoint(path, content, route_offset, resolve_url(moon_prefix, url), methods, callees)
    end

    # Decide whether a bare `"/path":` key is a route. Its value is an
    # action when it is an arrow (`=>`), a `respond_to` block, or a
    # handler expression — `require "lapis.console" .make!`,
    # `capture_errors_json with_params {...}, (p) =>`, an action class.
    # Those all begin with an identifier/`@`. A value that opens with a
    # string or number literal (`"/old": "/new"`) is a config-table
    # entry, not a route, so it is rejected — guarding the broadened
    # bare-key match against string→string maps in non-route files.
    private def moonscript_action?(region_text : String) : Bool
      return true if region_text.matches?(MOON_ACTION_MARKER_RE)
      stripped = region_text.lstrip
      return false if stripped.empty?
      first = stripped[0]
      first.ascii_letter? || first == '_' || first == '@'
    end

    # Recover the HTTP verbs a MoonScript action serves. A
    # `respond_to { GET: =>, POST: => }` block names its verbs
    # explicitly; a bare arrow handles every method, so fall back to the
    # full verb set.
    private def moonscript_methods(region_text : String) : Array(String)
      if region_text.includes?("respond_to")
        verbs = scan_respond_to_verbs(region_text)
        return verbs unless verbs.empty?
      end
      FALLBACK_METHODS
    end

    private def emit_endpoint(path : String, content : String, offset : Int32,
                              url : String, methods : Array(String),
                              callees : Array(Noir::LuaCalleeExtractor::Entry) = [] of Noir::LuaCalleeExtractor::Entry)
      url = normalize_lapis_url(url)
      params = Noir::URLPath.params(url, Noir::URLPath::COLON_OR_STAR)
      line = line_number_for_index(content, offset)
      details = Details.new(PathInfo.new(path, line))
      methods.each do |verb|
        endpoint_params = params.map { |p| Param.new(p.name, p.value, p.param_type) }
        endpoint = Endpoint.new(url, verb, endpoint_params, details)
        Noir::LuaCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
        @result << endpoint
      end
    end

    private def route_call_callees(path : String,
                                   content : String,
                                   route_offset : Int32,
                                   after_url : Int32,
                                   handler_bodies : Hash(String, Noir::LuaCalleeExtractor::FunctionBody),
                                   limits : Tuple(Int32, Int32)? = nil) : Array(Noir::LuaCalleeExtractor::Entry)
      search_limit, body_limit = limits || Noir::LuaCalleeExtractor.route_call_limits(content, route_offset, after_url)
      if body = Noir::LuaCalleeExtractor.extract_function_after(content, after_url, search_limit, body_limit)
        body_text, start_line = body
        return Noir::LuaCalleeExtractor.callees_for_body(body_text, path, start_line)
      end

      if handler_name = string_handler_after(content, after_url, search_limit)
        return callees_for_named_handler(handler_name, handler_bodies)
      end

      if handler_name = identifier_handler_after(content, after_url, search_limit)
        return callees_for_named_handler(handler_name, handler_bodies)
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def table_route_callees(path : String,
                                    chars : Array(Char),
                                    after_assignment : Int32,
                                    handler_bodies : Hash(String, Noir::LuaCalleeExtractor::FunctionBody)) : Array(Noir::LuaCalleeExtractor::Entry)
      value_start = skip_ws_chars(chars, after_assignment)
      if starts_with_keyword?(chars, value_start, "function")
        if body = Noir::LuaCalleeExtractor.extract_function_at(chars, value_start)
          body_text, start_line = body
          return Noir::LuaCalleeExtractor.callees_for_body(body_text, path, start_line)
        end
      elsif handler_name = string_literal_at(chars, value_start)
        return callees_for_named_handler(handler_name, handler_bodies)
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def moonscript_route_callees(path : String, content : String, value_start : Int32) : Array(Noir::LuaCalleeExtractor::Entry)
      if region = Noir::LuaCalleeExtractor.moonscript_value_region(content, value_start)
        body_text, start_line = region
        return Noir::LuaCalleeExtractor.callees_for_body(body_text, path, start_line)
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def callees_for_named_handler(handler_name : String,
                                          handler_bodies : Hash(String, Noir::LuaCalleeExtractor::FunctionBody)) : Array(Noir::LuaCalleeExtractor::Entry)
      if body = handler_bodies[handler_name]?
        return Noir::LuaCalleeExtractor.callees_for_body(body[:body], body[:path], body[:start_line])
      end

      [] of Noir::LuaCalleeExtractor::Entry
    end

    private def string_handler_after(content : String, start_index : Int32, limit : Int32) : String?
      chars = content.chars
      cursor = skip_ws_and_commas(chars, start_index)
      return if cursor >= limit

      string_literal_at(chars, cursor)
    end

    private def identifier_handler_after(content : String, start_index : Int32, limit : Int32) : String?
      chars = content.chars
      cursor = skip_ws_and_commas(chars, start_index)
      return if cursor >= limit
      return unless identifier_start?(chars[cursor])

      ident_start = cursor
      cursor += 1
      while cursor < limit && cursor < chars.size && identifier_part?(chars[cursor])
        cursor += 1
      end

      trailing = skip_ws_chars(chars, cursor)
      return if trailing < limit && chars[trailing] == '('

      chars[ident_start...cursor].join
    end

    private def string_literal_at(chars : Array(Char), index : Int32) : String?
      return if index >= chars.size
      quote = chars[index]
      return unless quote == '"' || quote == '\''

      cursor = index + 1
      escaped = false
      value = String::Builder.new
      while cursor < chars.size
        char = chars[cursor]
        if escaped
          value << char
          escaped = false
        elsif char == '\\'
          escaped = true
        elsif char == quote
          return value.to_s
        else
          value << char
        end
        cursor += 1
      end

      nil
    end

    private def skip_ws_and_commas(chars : Array(Char), index : Int32) : Int32
      cursor = index
      while cursor < chars.size && (chars[cursor].whitespace? || chars[cursor] == ',')
        cursor += 1
      end
      cursor
    end

    private def starts_with_keyword?(chars : Array(Char), index : Int32, keyword : String) : Bool
      return false unless index + keyword.size <= chars.size
      keyword.each_char_with_index do |char, offset|
        return false unless chars[index + offset] == char
      end
      before = index > 0 ? chars[index - 1] : '\0'
      after_index = index + keyword.size
      after = after_index < chars.size ? chars[after_index] : '\0'
      !identifier_part?(before) && !identifier_part?(after)
    end

    private def identifier_start?(char : Char) : Bool
      char.ascii_letter? || char == '_'
    end

    private def identifier_part?(char : Char) : Bool
      char.ascii_alphanumeric? || char == '_'
    end

    # Join a sub-app's `app.path` prefix (if any) with a route's
    # declared pattern. Lapis concatenates the two strings, so an empty
    # pattern collapses to the bare prefix (`/api/users`) and a
    # slash-prefixed pattern appends cleanly. The final normalisation in
    # `normalize_lapis_url` collapses any `//` the join introduces.
    private def resolve_url(prefix : String?, relative : String) : String
      prefix ||= ""
      combined = if relative.empty?
                   prefix
                 elsif prefix.empty?
                   relative
                 elsif relative.starts_with?("/")
                   "#{prefix}#{relative}"
                 else
                   "#{prefix}/#{relative}"
                 end
      combined = "/#{combined}" unless combined.starts_with?("/")
      combined
    end

    # Lapis route patterns are not concrete URLs: a param can carry a
    # Lua-pattern constraint (`:id[%d]`, `:slug[%w%-]`) and any portion
    # of the path can be wrapped in an optional group (`(/page/:page)`,
    # `(#:anchor)`). Strip the constraints back to the bare param name
    # and peel every (possibly nested) optional group down to its
    # required base, matching the convention noir's Rails analyzer uses,
    # then collapse the `//` and trailing-`/` artifacts that remain.
    private def normalize_lapis_url(url : String) : String
      result = url.gsub(/([:*][A-Za-z_]\w*)\[[^\]]*\]/, "\\1")
      result = strip_optional_groups(result) if result.includes?('(')
      Noir::URLPath.normalize(result, collapse: true, trim: true, rooted: false, empty: "/")
    end

    # Peel Lapis optional groups `(...)` down to their required base in a
    # single linear pass (depth-tracked): characters inside any (possibly
    # nested) group are dropped. This is equivalent to repeatedly removing
    # the innermost group on balanced input but runs in O(n) — a repeated
    # `gsub(/\([^()]*\)/, "")` loop is O(n²) on deeply nested patterns and
    # lets a crafted route string (`/x(((((…)))))`) stall a scan.
    private def strip_optional_groups(url : String) : String
      result = String::Builder.new
      depth = 0
      url.each_char do |char|
        case char
        when '('
          depth += 1
        when ')'
          depth -= 1 if depth > 0
        else
          result << char if depth == 0
        end
      end
      result.to_s
    end
  end
end
