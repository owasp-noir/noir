require "../../../models/analyzer"
require "../../../miniparsers/zig_callee_extractor"

module Analyzer::Zig
  # zap exposes routes two ways:
  #
  #   * Endpoint structs — a struct (often the whole file via
  #     `pub const X = @This();`) carrying a `path` slug and one verb method
  #     per supported HTTP method (`pub fn get/post/put/delete/patch/options/
  #     head`). The slug is usually bound where the endpoint is instantiated
  #     (`X.init("/users", …)`, `.{ .path = "/stop" }`), not inside the
  #     struct, so paths are resolved project-wide and keyed by struct type.
  #   * `zap.Router` — `router.handle_func("/p", &inst, &T.method)` and
  #     `router.handle_func_unbound("/p", handler)` map a path to a handler
  #     for any method.
  class Zap < Analyzer
    analyzer_for "zig_zap"

    VERBS       = %w[get post put delete patch options head]
    VERB_METHOD = {
      "get" => "GET", "post" => "POST", "put" => "PUT", "delete" => "DELETE",
      "patch" => "PATCH", "options" => "OPTIONS", "head" => "HEAD",
    }

    STRUCT_DECL_RE = /(?:^|[^A-Za-z0-9_.])(?:pub\s+)?const\s+([A-Za-z_]\w*)\s*=\s*struct\s*\{/
    THIS_DECL_RE   = /(?:^|[^A-Za-z0-9_.])(?:pub\s+)?const\s+([A-Za-z_]\w*)\s*=\s*@This\(\)/
    FIELD_PATH_RE  = /\bpath\s*:\s*\[\]const u8\s*=\s*"([^"]*)"/
    # `.` is intentionally NOT in the lookbehind: endpoint types are commonly
    # reached through a namespace re-export (`Endpoints.UserWeb.init("/u")`),
    # and the meaningful key is the final segment (`UserWeb`), which is itself
    # preceded by a `.`.
    INIT_RE = /(?<![A-Za-z0-9_])([A-Za-z_]\w*)\.init\s*\(([^()]*)\)/
    # Cheap path-binding gate: one precompiled `Regex.union` scan (PCRE2 JIT)
    # in place of two naive `String#includes?` char scans. Equivalent to
    # `includes?(".path") || includes?(".init(")`.
    PATH_OR_INIT_RE  = Regex.union(".path", ".init(")
    LITERAL_PATH_RE  = /\.path\s*=\s*"([^"]*)"/
    HANDLE_FUNC_RE   = /\.\s*handle_func(_unbound)?\s*\(/
    IMPORT_RE        = /(?:pub\s+)?(?:const|var)\s+([A-Za-z_]\w*)\s*=\s*@import\s*\(\s*"([^"]+\.zig)"\s*\)/
    ZIG_TEST_SOURCES = Noir::FileRole::Convention.new(:test,
      path: Regex.union("/test/", "/tests/", "/__tests__/", "/spec/", "/specs/"),
      lowercase_path: true,
      name: /^(?:test|spec).*\.zig\z|.*(?:_test|\.test|_spec|\.spec)\.zig\z/i)
    # Modern `zap.Endpoint.init(.{ .path = …, .get = handler, … })` API: the
    # supported HTTP methods are declared as option *fields* bound to handler
    # functions, instead of as `pub fn get`/… verb methods on the struct. The
    # path field is usually a parameter resolved at the `T.init("/p", …)` call
    # site, so it is reused through the same `bindings` machinery.
    ENDPOINT_INIT_RE = /(?:zap\s*\.\s*)?Endpoint\s*\.\s*init\s*\(\s*\.\s*\{/
    INIT_VERB_RE     = /\.\s*(get|post|put|delete|patch|options|head)\s*=\s*&?\s*([A-Za-z_][\w.]*)/

    private record StructRegion, name : String, start : Int32, stop : Int32

    # by_type:        instantiation type name => candidate URL paths.
    # aliases_by_file: absolute struct file => the identifiers other files
    #   import it as. Endpoint structs are idiomatically written as
    #   `const Self = @This();`, so a path bound at the instantiation site
    #   (`Foo.init("/x")`, `.{ .path = "/x" }`) is keyed by the *import alias*
    #   `Foo`, never the internal `Self`. Mapping file => aliases lets the
    #   struct recover its own bindings.
    private record PathBindings,
      by_type : Hash(String, Array(String)),
      by_import : Hash(Tuple(String, String), Array(String)),
      aliases_by_file : Hash(String, Array(String))

    def analyze
      include_callee = callees_needed?
      zig_files = all_files.select do |f|
        f.ends_with?(".zig") &&
          !Noir::ZigCalleeExtractor.vendored_framework_path?(base_relative_path(f)) &&
          !file_role(f, ZIG_TEST_SOURCES).test?
      end

      bindings = build_path_bindings(zig_files)

      zig_files.each do |path|
        content = read_file_content(path)
        next unless content.includes?("zap")
        process_file(path, content, bindings, include_callee)
      end

      @result
    end

    # Collected across the whole project: type => candidate paths from
    # `init()` call sites and `.path = "…"` struct literals, plus the
    # file => import-alias map. Over-collection of `by_type` is harmless: a
    # binding is only consumed for a type later confirmed to be an endpoint
    # struct (one that defines verb methods).
    private def build_path_bindings(files : Array(String)) : PathBindings
      by_type = Hash(String, Array(String)).new
      by_import = Hash(Tuple(String, String), Array(String)).new
      aliases_by_file = Hash(String, Array(String)).new
      files.each do |path|
        content = read_file_content(path)
        need_import = content.includes?("@import")
        need_paths = content.matches?(PATH_OR_INIT_RE)
        next unless need_import || need_paths

        prepared = Noir::ZigCalleeExtractor.prepare(content)
        text = prepared[:comments]
        imported_files = {} of String => String

        if need_import
          dir = File.dirname(path)
          text.scan(IMPORT_RE) do |m|
            resolved = Noir::PathScope.expand(File.join(dir, m[2]))
            imported_files[m[1]] = resolved
            list = aliases_by_file[resolved] ||= [] of String
            list << m[1] unless list.includes?(m[1])
          end
        end

        next unless need_paths

        # Path literals/bindings inside `test { … }` blocks are unit-test
        # fixtures (the zap framework's own `test_auth.zig` binds `.path =
        # "/test"`); excluding them keeps those phantom paths off real
        # endpoint structs that happen to share a type name.
        test_blocks = Noir::ZigCalleeExtractor.test_block_ranges(prepared[:non_code])

        text.scan(INIT_RE) do |m|
          next if Noir::ZigCalleeExtractor.in_test_block?(m.begin(0) || 0, test_blocks)
          type = m[1]
          if pm = m[2].match(/"(\/[^"]*)"/)
            if target = imported_files[type]?
              add_import_binding(by_import, target, type, pm[1])
            else
              add_binding(by_type, type, pm[1])
            end
          end
        end

        text.scan(LITERAL_PATH_RE) do |m|
          next if Noir::ZigCalleeExtractor.in_test_block?(m.begin(0) || 0, test_blocks)
          lit = m[1]
          next if lit.empty? || lit == "(undefined)"
          if type = nearest_type_before(text, m.begin(0) || 0)
            if target = imported_files[type]?
              add_import_binding(by_import, target, type, lit)
            else
              add_binding(by_type, type, lit)
            end
          end
        end
      end
      PathBindings.new(by_type, by_import, aliases_by_file)
    end

    private def add_binding(bindings, type, path)
      list = bindings[type] ||= [] of String
      list << path unless list.includes?(path)
    end

    private def add_import_binding(bindings, file, alias_name, path)
      key = {Noir::PathScope.expand(file), alias_name}
      list = bindings[key] ||= [] of String
      list << path unless list.includes?(path)
    end

    # The last Uppercase-initial identifier in the window preceding a
    # `.path = "…"` literal — almost always the struct type being
    # instantiated. Liberal by design (see build_path_bindings). `.` is
    # allowed in the lookbehind so a namespaced type (`Endpoints.UserWeb`)
    # resolves to its final segment (`UserWeb`).
    private def nearest_type_before(text : String, offset : Int32) : String?
      start = offset > 160 ? offset - 160 : 0
      window = text[start...offset]
      type = nil
      window.scan(/(?<![A-Za-z0-9_])([A-Z][A-Za-z0-9_]*)/) { |m| type = m[1] }
      type
    end

    private def process_file(path : String, content : String, bindings : PathBindings, include_callee : Bool)
      prepared = Noir::ZigCalleeExtractor.prepare(content)
      comment_stripped = prepared[:comments]
      # Comments + all literals blanked once; reused for struct-region brace
      # matching and the `@This()` file-struct scan.
      stripped = prepared[:non_code]
      code_chars = prepared[:non_code_chars]
      line_starts = prepared[:line_starts]
      test_blocks = Noir::ZigCalleeExtractor.test_block_ranges(stripped)
      all_fns = Noir::ZigCalleeExtractor.function_table_from(code_chars, path, line_starts)
      functions_by_name = {} of String => Noir::ZigCalleeExtractor::FunctionInfo
      all_fns.each { |fn| functions_by_name[fn[:name]] ||= fn }
      callee_cache = {} of Int32 => Array(Noir::ZigCalleeExtractor::Entry)

      explicit = explicit_struct_regions(stripped, code_chars)
      emit_endpoint_structs(path, content, stripped, code_chars, line_starts, comment_stripped, bindings, explicit, all_fns, functions_by_name, callee_cache, test_blocks, include_callee)
      emit_router_routes(path, comment_stripped, code_chars, line_starts, functions_by_name, test_blocks, callee_cache, include_callee)
    end

    private def explicit_struct_regions(stripped : String, chars : Array(Char)) : Array(StructRegion)
      regions = [] of StructRegion
      stripped.scan(STRUCT_DECL_RE) do |m|
        name = m[1]
        brace = (m.end(0) || 0) - 1
        close = Noir::ZigCalleeExtractor.find_matching(chars, brace, '{', '}')
        next if close.nil?
        regions << StructRegion.new(name, brace, close)
      end
      regions
    end

    private def emit_endpoint_structs(path, content, stripped, code_chars, line_starts, comment_stripped, bindings, explicit, all_fns, functions_by_name, callee_cache, test_blocks, include_callee)
      # Explicit `const X = struct { … }` endpoints.
      explicit.each do |region|
        verbs = verb_methods_in(all_fns, region.start, region.stop) do |off|
          innermost_region(explicit, off) == region
        end
        api_verbs = endpoint_api_verbs(comment_stripped, code_chars) do |off|
          off > region.start && off < region.stop && innermost_region(explicit, off) == region && !Noir::ZigCalleeExtractor.in_test_block?(off, test_blocks)
        end
        next if verbs.empty? && api_verbs.empty?
        paths = resolve_paths(region.name, path, comment_stripped, region.start, region.stop, bindings)
        emit_struct_endpoints(path, region.name, paths, verbs, callee_cache, include_callee) unless verbs.empty?
        emit_endpoint_api(path, paths, api_verbs, functions_by_name, line_starts, callee_cache, include_callee) unless api_verbs.empty?
      end

      # File-as-struct (`pub const X = @This();`) endpoints: every verb method
      # (or `Endpoint.init` verb field) not already claimed by an explicit
      # nested struct belongs to it.
      if m = stripped.match(THIS_DECL_RE)
        name = m[1]
        verbs = all_fns.select do |f|
          VERBS.includes?(f[:name]) && innermost_region(explicit, f[:open]).nil?
        end
        api_verbs = endpoint_api_verbs(comment_stripped, code_chars) do |off|
          innermost_region(explicit, off).nil? && !Noir::ZigCalleeExtractor.in_test_block?(off, test_blocks)
        end
        unless verbs.empty? && api_verbs.empty?
          paths = resolve_paths(name, path, comment_stripped, 0, content.size, bindings)
          emit_struct_endpoints(path, name, paths, verbs, callee_cache, include_callee) unless verbs.empty?
          emit_endpoint_api(path, paths, api_verbs, functions_by_name, line_starts, callee_cache, include_callee) unless api_verbs.empty?
        end
      end
    end

    private record ApiVerb, verb : String, handler : String, off : Int32

    # Verb fields of `zap.Endpoint.init(.{ .get = h, .post = h, … })` blocks
    # whose opening offset satisfies the given scope predicate. Each yields the
    # HTTP verb plus the handler function it is bound to.
    private def endpoint_api_verbs(comment_stripped : String, code_chars : Array(Char), & : Int32 -> Bool) : Array(ApiVerb)
      result = [] of ApiVerb
      comment_stripped.scan(ENDPOINT_INIT_RE) do |m|
        off = m.begin(0) || 0
        next unless yield off
        brace = (m.end(0) || 0) - 1
        close = Noir::ZigCalleeExtractor.find_matching(code_chars, brace, '{', '}')
        next if close.nil?
        block = comment_stripped[(brace + 1)...close]? || ""
        block.scan(INIT_VERB_RE) do |vm|
          entry = ApiVerb.new(vm[1], vm[2], off)
          result << entry unless result.includes?(entry)
        end
      end
      result
    end

    private def emit_endpoint_api(path, paths, api_verbs : Array(ApiVerb), functions_by_name, line_starts : Array(Int32), callee_cache, include_callee)
      return if paths.empty?
      paths.each do |url|
        api_verbs.each do |entry|
          method = VERB_METHOD[entry.verb]
          name = entry.handler.includes?('.') ? entry.handler.split('.').last : entry.handler
          fn = functions_by_name[name]?
          line = fn ? fn[:declaration_line] : Noir::ZigCalleeExtractor.line_at(line_starts, entry.off)
          endpoint = Endpoint.new(url, method, [] of Param, Details.new(PathInfo.new(path, line)))
          if include_callee && fn
            callees = callee_cache[fn[:open]]? || (callee_cache[fn[:open]] = Noir::ZigCalleeExtractor.callees_for_body(fn[:body], path, fn[:start_line]))
            Noir::ZigCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
          end
          @result << endpoint
        end
      end
    end

    private def verb_methods_in(all_fns, start, stop, &)
      all_fns.select do |f|
        next false unless VERBS.includes?(f[:name])
        next false unless f[:open] > start && f[:open] < stop
        yield f[:open]
      end
    end

    # The smallest explicit struct region containing `offset`, or nil.
    private def innermost_region(explicit : Array(StructRegion), offset : Int32) : StructRegion?
      best : StructRegion? = nil
      explicit.each do |r|
        next unless offset > r.start && offset < r.stop
        if best.nil? || (r.stop - r.start) < (best.stop - best.start)
          best = r
        end
      end
      best
    end

    # Resolve an endpoint struct's URL paths. Instantiation-site bindings
    # (keyed by the struct's own name and by every alias the file is imported
    # as) take precedence; a `path` field default is only the fallback for a
    # struct that is constructed bare (`.{}`). Preferring the binding drops a
    # dead/overridden field default (e.g. a copy-pasted `path = "/post"` that
    # the call site replaces with `.path = "/comment"`).
    private def resolve_paths(type : String, file_path : String, comment_stripped : String, start : Int32, stop : Int32, bindings : PathBindings) : Array(String)
      keys = [type]
      if aliases = bindings.aliases_by_file[Noir::PathScope.expand(file_path)]?
        aliases.each { |a| keys << a unless keys.includes?(a) }
      end

      binding_paths = [] of String
      keys.each do |key|
        bindings.by_import[{Noir::PathScope.expand(file_path), key}]?.try(&.each { |p| binding_paths << p unless binding_paths.includes?(p) })
        bindings.by_type[key]?.try(&.each { |p| binding_paths << p unless binding_paths.includes?(p) })
      end
      return binding_paths unless binding_paths.empty?

      field_paths = [] of String
      region = comment_stripped[start...stop]? || ""
      region.scan(FIELD_PATH_RE) do |m|
        lit = m[1]
        next if lit.empty? || lit == "(undefined)"
        field_paths << lit unless field_paths.includes?(lit)
      end
      field_paths
    end

    private def emit_struct_endpoints(path, type, paths, verbs, callee_cache, include_callee)
      return if paths.empty?
      paths.each do |url|
        verbs.each do |fn|
          method = VERB_METHOD[fn[:name]]
          details = Details.new(PathInfo.new(path, fn[:declaration_line]))
          endpoint = Endpoint.new(url, method, [] of Param, details)
          if include_callee
            callees = callee_cache[fn[:open]]? || (callee_cache[fn[:open]] = Noir::ZigCalleeExtractor.callees_for_body(fn[:body], path, fn[:start_line]))
            Noir::ZigCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
          end
          @result << endpoint
        end
      end
    end

    # `router.handle_func("/p", …)` / `handle_func_unbound("/p", handler)`.
    private def emit_router_routes(path, comment_stripped, code_chars, line_starts, functions_by_name, test_blocks, callee_cache, include_callee)
      # Paths are read from `comment_stripped` (string contents kept), but the
      # `(`/`)` matching must run on the string-blanked char array — a paren
      # inside a string argument would otherwise corrupt the argument span.
      # Both strips share offsets, so `close` indexes `comment_stripped` too.
      # `code_chars` is the non-code strip already produced by `prepare`.
      comment_stripped.scan(HANDLE_FUNC_RE) do |m|
        next if Noir::ZigCalleeExtractor.in_test_block?(m.begin(0) || 0, test_blocks)
        open_paren = (m.end(0) || 0) - 1
        close = Noir::ZigCalleeExtractor.find_matching(code_chars, open_paren, '(', ')')
        next if close.nil?
        args = comment_stripped[(open_paren + 1)...close]
        url_match = args.match(/\s*"([^"]*)"/)
        next if url_match.nil?
        url = url_match[1]
        next if url.empty?

        line = Noir::ZigCalleeExtractor.line_at(line_starts, m.begin(0) || 0)
        details = Details.new(PathInfo.new(path, line))
        endpoint = Endpoint.new(url, "GET", [] of Param, details)

        if include_callee
          if handler = router_handler_name(args)
            if body = functions_by_name[handler]?
              callees = callee_cache[body[:open]]? || (callee_cache[body[:open]] = Noir::ZigCalleeExtractor.callees_for_body(body[:body], path, body[:start_line]))
              Noir::ZigCalleeExtractor.attach_to(endpoint, callees) unless callees.empty?
            end
          end
        end

        @result << endpoint
      end
    end

    # The handler argument's simple function name: the last `.`-segment of the
    # final `&Type.method` / bare identifier token in the call's argument list.
    private def router_handler_name(args : String) : String?
      candidates = [] of String
      args.scan(/&?\s*([A-Za-z_]\w*(?:\s*\.\s*[A-Za-z_]\w*)*)/) do |m|
        token = m[1].gsub(/\s+/, "")
        candidates << token unless token.empty?
      end
      return if candidates.empty?
      last = candidates.last
      last.includes?('.') ? last.split('.').last : last
    end
  end
end
