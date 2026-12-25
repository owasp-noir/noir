require "../../miniparsers/php_calls"
require "../../models/analyzer"
require "../../utils/char_offsets"
require "../../miniparsers/php_callee_extractor"
require "../../miniparsers/php_block_parser"
require "../../minilexers/php_lexer"
require "../../utils/utils.cr"

require "./file_scan_engine"

module Analyzer::Php
  abstract class PhpEngine < FileScanEngine
    # A sorted scan is cheap for normal applications. Large monorepos use
    # ancestor membership so each lookup avoids checking every Composer root.
    COMPOSER_ROOT_ANCESTOR_LOOKUP_THRESHOLD = 8

    # Built only when a PHP analyzer asks for a project root; pure PHP scans
    # do not need to build the basename index. Calls can come from file
    # workers, so publish the index under a lock.
    @composer_project_roots : Array(String)?
    @composer_root_lookup : Set(String)?
    @composer_root_index_lock = Mutex.new

    private def composer_root_index : Tuple(Array(String), Set(String))
      @composer_root_index_lock.synchronize do
        if roots = @composer_project_roots
          if lookup = @composer_root_lookup
            return {roots, lookup}
          end
        end

        roots = get_files_by_basename("composer.json")
          .map { |file| Noir::PathScope.normalize_root(File.dirname(file)) }
          .uniq!
          .sort_by! { |root| -root.size }
        @composer_project_roots = roots
        lookup = roots.to_set
        @composer_root_lookup = lookup
        {roots, lookup}
      end
    end

    # See AGENTS.md §"Two engine shapes" (and
    # docs/content/development/analyzer_architecture/) for when to override
    # `analyze_file` vs. `analyze` + `parallel_file_scan`.

    # Default source set for PHP framework adapters: every registered
    # `.php` file. Symfony overrides this to also include YAML route
    # configs (`.yaml` / `.yml`). Prefer the extension index over
    # walking the whole monorepo `file_map`.
    protected def php_source_files : Array(String)
      get_files_by_extension(".php")
    end

    # Extension + test-path filtering lives here so adapters don't
    # re-check every monorepo path. Paths come from CodeLocator (regular
    # files only); missing files error on read and are logged.
    protected def scan_target_files : Array(String)
      php_source_files
    end

    protected def scan_accepts?(path : String) : Bool
      !PhpEngine.test_path?(base_relative_path(path), root_docs: root_docs_skipped?)
    end

    # Whether a `docs/` tree at the scan base is skipped as runnable doc
    # snippets. True for framework adapters, where nothing under `docs/` is a
    # route; the plain PHP analyzer turns it off, because there a `docs/`
    # section is served like any other directory (`docs/index.php?page=…`).
    protected def root_docs_skipped? : Bool
      true
    end

    TEST_DIR_RE = %r{/(?:Tests|tests|Fixtures|workbench|legacy_tests)/|/Test/(?:Unit|Integration|Mftf|Integrity|Legacy|Fixture|_files)/|/test/phpunit/|/config/routes/test/}

    # Standard PHP test-source conventions:
    #
    #   * `/Tests/`               — PSR-4 / Symfony convention
    #     (`src/Symfony/Bundle/FrameworkBundle/Tests/...`)
    #   * `/tests/`               — Laravel / CakePHP / PHPUnit default
    #   * `/Test/Unit/`, `/Test/Mftf/`, … — Magento's per-module test trees
    #     (`Test/Unit/_files/webapi.xml`), `/test/phpunit/` — Dolibarr, and
    #     `/config/routes/test/` — Symfony's test-env routes. A bare
    #     `Test/` or `test/` is *not* a test dir: it is the `Test` namespace
    #     of `app/Http/Controllers/Test/` (Laravel), `src/Controller/Test/`
    #     (Symfony), a ThinkPHP `application/test/` or Yii `modules/test/`
    #     module, all real routes.
    #   * `/Fixtures/`, `/legacy_tests/` — test data and Dusk suites
    #   * `/workbench/`           — Orchestra Testbench skeleton app
    #   * `/docs/` at the scan base — runnable doc snippets
    #     (API Platform `docs/guides`); anchored, because Folio mounts
    #     `resources/views/docs` as a real route. `root_docs: false` drops
    #     it for the plain PHP analyzer, which serves a `docs/` section.
    #   * `*Test.php` filename    — PHPUnit suffix convention
    #   * `*Tests.php` filename   — pluralized variant (rare)
    #
    # symfony/symfony's own repo accounts for ~63 phantom endpoints
    # under `src/Symfony/Bundle/FrameworkBundle/Tests/...`. The
    # conventions are unambiguous — production routing never adopts
    # any of them.
    #
    # Takes the scan-base-relative path (`Analyzer#base_relative_path`),
    # never the absolute one. The conventions describe a location inside
    # the project, so matching the absolute path handed the decision to
    # whatever directory the checkout happened to live in: the same tree
    # scanned from `~/work/tests/myapp` reported 0 endpoints instead of
    # 235.
    def self.test_path?(relative_path : String, root_docs : Bool = true) : Bool
      return true if relative_path.matches?(TEST_DIR_RE)
      return true if root_docs && relative_path.starts_with?("/docs/")
      base = File.basename(relative_path)
      return true if base.ends_with?("Test.php")
      base.ends_with?("Tests.php")
    end

    # `content` with comments blanked (docblocks kept), offsets and lines
    # intact — see `Noir::PhpLexer#without_comments`. Adapters that pull
    # routes out with regexes run them on this so commented-out routes stay
    # dead. Call it after the adapter's relevance gate: it lexes the file.
    protected def php_code(content : String) : String
      Noir::PhpLexer.new(content).without_comments
    end

    # First match at or after the character offset `pos` whose start is in
    # executable PHP. Route literals have to remain visible to regexes as
    # arguments, so masking strings wholesale would drop real routes; filter
    # their call sites against the shared lexer instead.
    protected def next_php_code_match(offsets : Noir::CharOffsets,
                                      lexer : Noir::PhpLexer,
                                      regex : Regex,
                                      pos : Int32) : Regex::MatchData?
      while match = offsets.match(regex, pos)
        return match if lexer.in_code?(offsets.begin(match))
        following = offsets.end(match)
        pos = following > pos ? following : pos + 1
      end
      nil
    end

    # Regex fragment for the rest of a call's argument list, up to the `)`
    # that closes it. Quoted strings are skipped whole so a `)` in one
    # (`'placeholder' => '(:num)'`) does not end the list; nested calls are
    # not balanced, so the text stops at their first bare `)`. Possessive
    # throughout, so it never backtracks.
    CALL_ARGS_TAIL = /(?:[^)'"]++|'(?:[^'\\]|\\.)*+'|"(?:[^"\\]|\\.)*+")*+/.source

    RESOURCE_FILTER_RE = /['"](only|except)['"]\s*=>\s*(?:['"]([^'"]*)['"]|(?:\[|array\s*\()([^\])]*))/i

    # Whether a resource action survives the call's `only`/`except` options,
    # given as `['index', 'show']`, `'index,show'` or `array('new')`.
    protected def resource_action_allowed?(args : String, action : String) : Bool
      args.scan(RESOURCE_FILTER_RE) do |m|
        names = if single = m[2]?
                  single.split(',').map(&.strip)
                else
                  m[3].scan(/['"]([^'"]+)['"]/).map(&.[1])
                end
        return false if names.includes?(action) == (m[1].downcase == "except")
      end
      true
    end

    # Find `'<key>' => [` within `[from, to)` and return the index of the `[`,
    # verified to be real code (not a comment / heredoc). Mautic's
    # `Config/config.php` and Nextcloud's `appinfo/routes.php` both declare
    # routes as keyed array literals.
    protected def find_key_array_open(content : String, lexer : Noir::PhpLexer, key : String, from : Int32, to : Int32) : Int32?
      regex = Regex.new("['\"]#{Regex.escape(key)}['\"]\\s*=>\\s*\\[")
      pos = from
      while match = content.match(regex, pos)
        match_text = match[0]
        start = content.index(match_text, pos)
        break unless start && start < to
        bracket_pos = start + match_text.size - 1
        # Validate the `[` (a code char) rather than the key's opening quote,
        # which the lexer masks as string content — so a real `'routes' => [`
        # passes while one buried in a heredoc/comment (masked `[`) is rejected.
        return bracket_pos if lexer.in_code?(bracket_pos)
        pos = start + match_text.size
      end
      nil
    end

    protected def php_base_path_for(path : String) : String
      configured_base_for(path)
    end

    # Directory (normalized) of the nearest `composer.json` above `path`, or
    # "" — the app a file belongs to in a monorepo.
    protected def composer_project_root(path : String) : String
      roots, root_lookup = composer_root_index
      return "" if roots.empty?
      expanded = Noir::PathScope.expand(path)

      if roots.size < COMPOSER_ROOT_ANCESTOR_LOOKUP_THRESHOLD
        return roots.find do |root|
          Noir::PathScope.under_normalized_root?(expanded, root)
        end || ""
      end

      return expanded if root_lookup.includes?(expanded)
      ancestor = File.dirname(expanded)
      loop do
        return ancestor if root_lookup.includes?(ancestor)
        parent = File.dirname(ancestor)
        break if parent == ancestor
        ancestor = parent
      end
      ""
    end

    # Short name (or alias) => FQCN for every `use` import in `content`.
    protected def parse_use_imports(content : String) : Hash(String, String)
      imports = {} of String => String

      # Plain imports: `use App\Http\Controllers\FooController;` (optional alias).
      content.scan(/(?:\A|[;\n{])\s*use\s+([A-Za-z_\\][\w\\]*)(?:\s+as\s+([A-Za-z_]\w*))?\s*;/) do |match|
        fqcn = match[1]
        short = match[2]? || fqcn.split('\\').last
        imports[short] = fqcn unless short.empty?
      end

      # Grouped imports: `use App\Http\Controllers\{FooController, BarController as Bar};`
      content.scan(/(?:\A|[;\n{])\s*use\s+([A-Za-z_\\][\w\\]*\\)\{([^}]+)\}/) do |match|
        prefix = match[1]
        match[2].split(',').each do |entry|
          item = entry.strip
          next if item.empty?
          next unless m = item.match(/\A([A-Za-z_\\][\w\\]*)(?:\s+as\s+([A-Za-z_]\w*))?\z/)
          fqcn = prefix + m[1]
          short = m[2]? || m[1].split('\\').last
          imports[short] = fqcn unless short.empty?
        end
      end

      imports
    end

    # `ref` as a fully-qualified class name, resolved through `imports` and
    # the file's `namespace` the way PHP resolves a class reference.
    protected def qualify_class(ref : String, imports : Hash(String, String), namespace : String?) : String
      return ref.lchop('\\') if ref.starts_with?('\\')
      head, _, rest = ref.partition('\\')
      if mapped = imports[head]?
        mapped = mapped.lchop('\\')
        return rest.empty? ? mapped : "#{mapped}\\#{rest}"
      end
      namespace ? "#{namespace}\\#{ref}" : ref
    end

    SUPERGLOBAL_READ_RE  = /\$_(GET|POST|REQUEST|SERVER|COOKIE|FILES)\s*\[\s*(['"])([^'"]+)\2\s*\]/
    FILTER_INPUT_READ_RE = /filter_input\s*\(\s*INPUT_(GET|POST|REQUEST|SERVER|COOKIE)\s*,\s*(['"])([^'"]+)\2/

    # Each executable `$_GET['x']` / `filter_input(INPUT_GET, 'x')` read in
    # `code`, as the superglobal's name without `$_` and the key. The lexer
    # rejects route-shaped text in comments and strings when supplied. A
    # double-quoted PHP key that interpolates a variable is dynamic.
    protected def each_superglobal_read(code : String, lexer : Noir::PhpLexer? = nil, offset : Int32 = 0, & : String, String ->) : Nil
      code.scan(SUPERGLOBAL_READ_RE) do |m|
        next if lexer && !lexer.in_code?(offset + m.begin(0))
        if input_name = php_input_name_value(m[3], m[2])
          yield m[1], input_name
        end
      end
      code.scan(FILTER_INPUT_READ_RE) do |m|
        next if lexer && !lexer.in_code?(offset + m.begin(0))
        if input_name = php_input_name_value(m[3], m[2])
          yield m[1], input_name
        end
      end
    end

    # Route-group bodies nested deeper than this are not followed: each level
    # is one recursion, and a hostile depth overflows the stack.
    ROUTE_GROUP_MAX_DEPTH = 32

    protected def record_route_group_depth_skip(path : String) : Nil
      Noir::SkippedFiles.record(tech, path, "route groups nested deeper than #{ROUTE_GROUP_MAX_DEPTH} levels were not followed")
    end

    # Route composition helper. Will migrate to a PHP route extractor when that
    # layer is introduced; kept here for now so Laravel/CakePHP/Symfony stop
    # duplicating it.
    protected def build_full_path(prefix : String, path : String) : String
      prefix = normalize_php_interpolation(prefix)
      path = normalize_php_interpolation(path)

      return prefix if path == "/" && !prefix.empty?
      return path if prefix.empty?

      full_path = "/#{prefix.strip('/')}/#{path.strip('/')}"
      full_path = full_path.gsub(/\/+/, "/")
      full_path = full_path.chomp('/') if full_path.size > 1
      full_path
    end

    # PHP double-quoted strings interpolate `$var`, `{$var}`, and
    # `${var}`. The route extractor captures the literal characters
    # between the quotes, so `"/api/{$VERSION}/items"` came out as
    # `/api/{$VERSION}/items` with the `$` leaking into the URL.
    # Rewrite each shape to `{name}` so the path-parameter
    # extractor picks it up and the URL template reads cleanly.
    # Same posture as the Python f-string and Ruby `#{}` fixes.
    INTERPOLATION_DOLLAR_BRACE_RE = /\$\{([A-Za-z_]\w*)\}/
    INTERPOLATION_BRACE_DOLLAR_RE = /\{\$([A-Za-z_]\w*)\}/
    INTERPOLATION_DOLLAR_RE       = /\$([A-Za-z_]\w*)/

    protected def normalize_php_interpolation(path : String) : String
      # Most route literals have no interpolation; skip three PCRE
      # gsub passes when `$` is absent.
      return path unless path.includes?('$')

      Noir::URLPath.normalize(path, INTERPOLATION_DOLLAR_BRACE_RE, INTERPOLATION_BRACE_DOLLAR_RE, INTERPOLATION_DOLLAR_RE, rooted: false)
    end

    # Naive English singular of a resource name (`photos` -> `photo`,
    # `categories` -> `category`), for nested-resource parameter names.
    ES_PLURAL_RE = /(?:alias|[^aou]us|t[lm]as|gas|ris|ss|x)es\z/i

    protected def singularize_resource_segment(segment : String) : String
      return segment[0...-3] + "y" if segment.ends_with?("ies") && segment.size > 3
      # `statuses` -> `status` but `licenses` -> `license`: only the stems
      # that take `-es` lose it (Doctrine's rule list, which Laravel's
      # `Str::singular` follows).
      return segment[0...-2] if segment.matches?(ES_PLURAL_RE)
      return segment[0...-1] if segment.ends_with?("s") && segment.size > 1
      segment
    end

    protected def extract_brace_path_params(route_path : String) : Array(Param)
      params = [] of Param
      return params unless route_path.includes?('{')

      depth = 0
      start = -1
      escaped = false
      route_path.each_char_with_index do |ch, i|
        if escaped
          escaped = false
          next
        end
        if ch == '\\'
          escaped = true
          next
        end
        if ch == '{'
          start = i + 1 if depth == 0
          depth += 1
        elsif ch == '}' && depth > 0
          depth -= 1
          if depth == 0 && start >= 0
            name = route_path[start...i].split(':', 2)[0].rstrip('?')
            params << Param.new(name, "", "path") if name.matches?(/\A[A-Za-z_]\w*\z/)
            start = -1
          end
        end
      end
      params
    end

    protected def attach_php_callees(endpoint : Endpoint, callees : Array(Noir::PhpCalleeExtractor::Entry))
      Noir::PhpCalleeExtractor.attach_to(endpoint, callees)
    end

    SUBSCRIPT_TYPES = {"getQueryParams" => "query", "getParsedBody" => "form", "getUploadedFiles" => "form", "getCookieParams" => "cookie"}

    protected def psr_request_params(body : String, route_args : Bool = false) : Array(Param)
      params = [] of Param
      parser = Noir::PhpBlockParser.new(body, php_mode: true)
      parser.calls.each do |call|
        if type = SUBSCRIPT_TYPES[call.name]?
          key = parser.key_after(call.stop) || next
          params << Param.new(key, "", type)
        elsif call.name.in?("getHeaderLine", "getHeader")
          key = parser.literal(call.argument(0, "name")) || next
          params << Param.new(key, "", "header")
        end
      end
      return params unless route_args
      body.scan(/\$args\b/) do |match|
        next unless parser.lexer.in_code?(match.begin(0))
        parser.key_after(match.end(0)).try { |name| params << Param.new(name, "", "path") }
      end
      params
    end

    # Callees of an inline handler body, when there is one.
    protected def attach_handler_callees(endpoint : Endpoint, body : String?, file_path : String, start_line : Int32?)
      return unless body && start_line

      attach_php_callees(endpoint, Noir::PhpCalleeExtractor.callees_for_body(body, file_path, start_line))
    end

    protected def attach_method_callees(endpoint : Endpoint, method_body : Tuple(String, Int32)?, path : String)
      return unless method_body

      body, start_line = method_body
      callees = Noir::PhpCalleeExtractor.callees_for_body(body, path, start_line)
      attach_php_callees(endpoint, callees)
    end

    # Body of an inline `function (...) use (...) { ... }` closure handler
    # starting at `pos`: `{body, position after the closure, body start line}`,
    # or `{nil, pos, nil}` when no closure starts there.
    INLINE_CLOSURE_HEAD_RE = /\G(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/i

    # Char positions in and out, like the rest of the route loops, but every
    # step goes through `offsets`: this runs once per route, and the plain
    # `String` forms are O(file) per call on non-ASCII content.
    protected def extract_inline_closure_body(offsets : Noir::CharOffsets, pos : Int32, base_line : Int32) : Tuple(String?, Int32, Int32?)
      size = offsets.content.size
      return {nil, pos, nil} unless pos < size

      scan_pos = pos
      while offsets.ascii_whitespace?(scan_pos)
        scan_pos += 1
      end
      return {nil, pos, nil} unless scan_pos < size

      match = offsets.match(INLINE_CLOSURE_HEAD_RE, scan_pos)
      return {nil, pos, nil} unless match

      close_byte = find_matching_php_close_brace_at_byte(offsets.content, match.byte_end(0) - 1)
      return {nil, pos, nil} unless close_byte

      brace_pos = offsets.end(match) - 1
      body_end = offsets.char(close_byte)
      body_start_line = base_line + offsets.line(brace_pos) - 1
      {offsets.slice(brace_pos + 1, body_end), body_end + 1, body_start_line}
    end

    private def skip_whitespace(content : String, pos : Int32) : Int32
      while pos < content.size && content[pos].ascii_whitespace?
        pos += 1
      end
      pos
    end

    protected def extract_php_method_body_after(content : String, start_pos : Int32) : Tuple(String, Int32)?
      return unless start_pos < content.size

      context = content[start_pos..]
      func_match = context.match(/(?:public|protected|private)\s+(?:static\s+)?function\s+\w+[^{]*\{/m)
      return unless func_match

      func_start = context.index(func_match[0])
      return unless func_start

      brace_start = start_pos + func_start + func_match[0].size - 1
      method_end = find_matching_php_close_brace(content, brace_start)
      return unless method_end
      return if method_end <= brace_start + 1

      body_start_line = line_number_for_index(content, brace_start)
      {content[(brace_start + 1)...method_end], body_start_line}
    end

    # Newlines strictly before `pos`, a CHAR offset — i.e. the 0-based line
    # index where `line_number_for_index` gives the 1-based number.
    #
    # Four analyzers (laravel, lumen, slim, thinkphp) each carried a
    # byte-identical `content[0...pos].count('\n')` copy of this. That form
    # allocates a prefix substring per call; routing through the inherited
    # helper drops the allocation and keeps one definition of "which line is
    # this offset on" for the whole engine.
    protected def newline_count_before(content : String, pos : Int32) : Int32
      line_number_for_index(content, pos) - 1
    end

    # Drop repeat `(param_type, name)` pairs, keeping the first.
    #
    # Was five byte-identical private copies (hyperf, laminas, lumen, slim,
    # thinkphp). The NUL separator matters: it cannot occur in either field,
    # so `("query", "a\0b")` and `("query\0a", "b")` cannot collide.
    protected def dedup_params(params : Array(Param)) : Array(Param)
      seen = Set(String).new
      params.select do |param|
        key = "#{param.param_type}\0#{param.name}"
        if seen.includes?(key)
          false
        else
          seen.add(key)
          true
        end
      end
    end

    # `Illuminate\Http\Request` reads (Laravel, Lumen): `$request->input('x')`,
    # `request()->query('x')`, `$request->header('X-Token')`, ... Capture 1 is
    # the accessor, captures 2 and 3 the quote and input name.
    ILLUMINATE_ACCESSORS       = "input|post|get|query|header|cookie|file|hasFile|has|filled|string|str|integer|boolean|float|date|enum|array|collect|json|missing|whenHas|whenFilled|hasHeader|hasCookie|validated"
    ILLUMINATE_REQUEST_READ_RE = /(?:\$request|\brequest\(\s*\))\s*->\s*(#{ILLUMINATE_ACCESSORS})\s*\(\s*(['"])([^'"]+)\2/
    # `$request->only('a', 'b')` / `->only(['a', 'b'])`: several literal
    # input names per call, as arguments or one array. Capture 1 the list.
    # (`except` names the inputs the code drops, often `_token`.)
    ILLUMINATE_MULTI_READ_RE = /(?:\$request|\brequest\(\s*\))\s*->\s*(?:only|hasAny)\s*\(\s*(\[?\s*['"][^'"]+['"](?:\s*,\s*['"][^'"]+['"])*\s*,?\s*\]?)\s*\)/
    ILLUMINATE_READ_TYPES    = {"get" => "query", "query" => "query", "header" => "header", "cookie" => "cookie", "hasHeader" => "header", "hasCookie" => "cookie"}
    # The `request()` helper given the input itself: `request('sort', 'asc')`
    # (captures 1 and 2) or `request(['search', 'category'])` (capture 3),
    # not a method or a static call of that name.
    ILLUMINATE_HELPER_READ_RE = /(?<![>:\w$])request\(\s*(?:(['"])([^'"]+)\1|\[((?:\s*['"][^'"]+['"]\s*,?)+)\])/
    # `bearerToken()` reads the `Authorization` header.
    ILLUMINATE_BEARER_RE = /(?:\$request|\brequest\(\s*\))\s*->\s*bearerToken\s*\(/
    # `use Illuminate\Support\Facades\Request [as X];`: `Request::input('x')`
    # reads the current request like `request()->input('x')`.
    ILLUMINATE_FACADE_USE_RE = /\buse\s+\\?Illuminate\\Support\\Facades\\Request(?:\s+as\s+(\w+))?\s*;/
    # Calls taking a validation rules array: `$request->validate([...])`,
    # `$this->validate($request, [...])`, `Validator::make($data, [...])`.
    ILLUMINATE_VALIDATE_RE = /(?:->\s*validate(?:WithBag)?|\bValidator::make)\s*\(/
    # A rules-array key: `'title' =>`, `'author.name' =>` (input `author`).
    RULE_KEY_RE = /['"]([\w-]+)(?:\.[^'"]*)?['"]\s*=>/

    # A dynamic property read, `$request->email`: `Request::__get` returns
    # that input. Not a call, not a chain, not an assignment, and not one of
    # the request's own public properties (`$request->query->get(...)`).
    ILLUMINATE_DYNAMIC_READ_RE    = /(?:\$request|(?<![>:\w$])request\(\s*\))\s*->\s*([a-z_]\w*)\b(?!\s*(?:\(|->|=(?![=>])))/
    ILLUMINATE_REQUEST_PROPERTIES = Set{"attributes", "request", "query", "server", "files", "cookies", "headers", "content", "json", "session"}

    # The raw body of an `Illuminate\Http\Request`: `$request->getContent()`
    # or `request()->getContent()`.
    ILLUMINATE_CONTENT_READ = %q((?:\$request|(?<![>:\w$])request\(\s*\))\s*->\s*getContent\s*\(\s*\))
    # `$raw = $request->getContent();`: the variable holding the raw body.
    ILLUMINATE_CONTENT_VAR_RE = /(?<![\w$>:])\$(\w+)\s*=\s*#{ILLUMINATE_CONTENT_READ}\s*;/
    # `$data = json_decode(request()->getContent(), true);`
    ILLUMINATE_JSON_ASSIGN         = %q((?<![\w$>:])\$(\w+)\s*=\s*(?:\x5c)?json_decode\s*\x28\s*)
    ILLUMINATE_CONTENT_JSON_VAR_RE = /#{ILLUMINATE_JSON_ASSIGN}#{ILLUMINATE_CONTENT_READ}\s*(?=[,)])/
    ILLUMINATE_ALIAS_JSON_VAR_RE   = /#{ILLUMINATE_JSON_ASSIGN}\$(\w+)\s*(?=[,)])/

    # Keys read off a body the handler decodes itself, as a webhook does:
    #
    #   $data = json_decode(request()->getContent(), true);
    #   $data['orderId']
    #
    #   $raw   = $request->getContent();
    #   $event = json_decode($raw);
    #   $event->type
    private def illuminate_decoded_body_params(body : String) : Array(Param)
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      raw_vars = Hash(String, Int32).new
      body.scan(ILLUMINATE_CONTENT_VAR_RE) do |match|
        raw_vars[match[1]] ||= match.end(0) if lexer.in_code?(match.begin(0))
      end
      json_vars = body.scan(ILLUMINATE_CONTENT_JSON_VAR_RE).compact_map do |match|
        match[1] if lexer.in_code?(match.begin(0))
      end
      body.scan(ILLUMINATE_ALIAS_JSON_VAR_RE) do |match|
        if (raw_end = raw_vars[match[2]]?) && raw_end <= match.begin(0) && lexer.in_code?(match.begin(0))
          json_vars << match[1]
        end
      end
      php_json_keys(body, json_vars.uniq!, lexer).map { |name| Param.new(name, "", "json") }
    end

    # First-level keys read off `json_vars` in `code`, in first-seen order:
    # `$data['orderId']` (array style) or `$json->orderId` (object style).
    # `$data['customer']['email']` is the `customer` key, and a method call
    # (`$json->toArray()`) is not a key. Scan once for any variable access;
    # compiling and running a separate whole-source regex for each decoded
    # variable made large handlers scale with both file size and variable count.
    PHP_JSON_KEY_READ_RE = /\$(\w+)\s*(?:\[\s*['"]([^'"\]]+)['"]\s*\]|->\s*([A-Za-z_]\w*)(?!\w|\s*\())/

    protected def php_json_keys(code : String, json_vars : Array(String), lexer : Noir::PhpLexer? = nil, offset : Int32 = 0) : Array(String)
      return [] of String if json_vars.empty?

      variables = json_vars.to_set
      seen = Set(Tuple(String, String)).new
      keys_by_variable = {} of String => Array(String)
      code.scan(PHP_JSON_KEY_READ_RE) do |m|
        variable = m[1]
        next unless variables.includes?(variable)
        next if lexer && !lexer.in_code?(offset + m.begin(0))
        name = m[2]? || m[3]?
        next unless name

        next unless seen.add?({variable, name})
        (keys_by_variable[variable] ||= [] of String) << name
      end

      # Keep the established variable order (and each variable's source
      # order), even when reads from decoded values are interleaved.
      keys = [] of String
      seen_names = Set(String).new
      json_vars.each do |variable|
        keys_by_variable[variable]?.try do |variable_keys|
          variable_keys.each { |name| keys << name if seen_names.add?(name) }
        end
      end
      keys
    end

    # Where an accessor's input comes from; body inputs as "form".
    protected def illuminate_read_type(accessor : String) : String
      ILLUMINATE_READ_TYPES[accessor]? || "form"
    end

    # PHP interpolates `$name` and `{$name}` only in double-quoted strings.
    # Such a read is not a literal input name; single-quoted names remain
    # static even when they contain a dollar sign.
    protected def static_php_input_name?(name : String, quote : String) : Bool
      return true unless quote == "\""

      bytes = name.to_slice
      bytes.each_with_index do |byte, index|
        next unless byte == '$'.ord.to_u8
        following = bytes[index + 1]?
        next unless following == '{'.ord.to_u8 || following == '_'.ord.to_u8 ||
                    (following && ((following >= 65_u8 && following <= 90_u8) ||
                    (following >= 97_u8 && following <= 122_u8) || following >= 128_u8))

        slashes = 0
        cursor = index - 1
        while cursor >= 0 && bytes[cursor] == '\\'.ord.to_u8
          slashes += 1
          cursor -= 1
        end
        return false if slashes.even?
      end
      true
    end

    # Return the PHP string value of a literal request name. In a double-
    # quoted key, `\$` is a literal dollar and the escape slash is not part
    # of the input name; preceding slash pairs still collapse correctly.
    protected def php_input_name_value(name : String, quote : String) : String?
      return unless static_php_input_name?(name, quote)
      return name unless quote == "\"" && name.includes?("\\$")

      name.gsub(/\\+\$/) { |escaped| "\\" * ((escaped.size - 1) // 2) + "$" }
    end

    # Input an `Illuminate\Http\Request` handler body reads: accessor calls,
    # dynamic properties and the keys of its validation rules. Body inputs
    # come back as "form". `klass`, the source of the class the body belongs
    # to, lets a rules argument that is not a literal (`$this->rules['update']`)
    # be read.
    protected def illuminate_request_params(body : String, klass : String? = nil) : Array(Param)
      if body.includes?("/*") || body.includes?("//") || body.includes?('#')
        body = Noir::PhpLexer.new(body, php_mode: true).without_comments(keep_docblocks: false)
      end
      params = [] of Param
      if klass && body.includes?("::") && (facade = klass.match(ILLUMINATE_FACADE_USE_RE))
        body = body.gsub(/(?<![\w\\$])#{facade[1]? || "Request"}::(?=\w+\s*\()/, "request()->")
      end
      body.scan(ILLUMINATE_HELPER_READ_RE) do |m|
        if name = m[2]?
          if input_name = php_input_name_value(name, m[1])
            params << Param.new(input_name, "", "form")
          end
        else
          m[3].scan(/(['"])([^'"]+)\1/) do |entry|
            if input_name = php_input_name_value(entry[2], entry[1])
              params << Param.new(input_name, "", "form")
            end
          end
        end
      end
      params << Param.new("Authorization", "", "header") if body.matches?(ILLUMINATE_BEARER_RE)
      body.scan(ILLUMINATE_REQUEST_READ_RE) do |m|
        if input_name = php_input_name_value(m[3], m[2])
          params << Param.new(input_name, "", illuminate_read_type(m[1]))
        end
      end
      body.scan(ILLUMINATE_MULTI_READ_RE) do |m|
        m[1].scan(/(['"])([^'"]+)\1/) do |name|
          if input_name = php_input_name_value(name[2], name[1])
            params << Param.new(input_name, "", "form")
          end
        end
      end
      body.scan(ILLUMINATE_DYNAMIC_READ_RE) do |m|
        params << Param.new(m[1], "", "form") unless ILLUMINATE_REQUEST_PROPERTIES.includes?(m[1])
      end
      if klass && body.matches?(ILLUMINATE_CONST_READ_RE)
        body.scan(ILLUMINATE_CONST_READ_RE) do |m|
          klass.match(/\bconst\s+#{m[2]}\s*=\s*(['"])([^'"\\$]+)\1\s*;/).try { |c| params << Param.new(c[2], "", illuminate_read_type(m[1])) }
        end
      end
      params.concat(illuminate_decoded_body_params(body)) if body.includes?("getContent")
      params.concat(illuminate_loop_reads(body)) if body.includes?("foreach")
      params.concat(illuminate_paginator_reads(body)) if body.includes?("aginate")
      if body.matches?(ILLUMINATE_VALIDATE_RE)
        lexer = Noir::PhpLexer.new(body, php_mode: true)
        body.scan(ILLUMINATE_VALIDATE_RE) do |m|
          open = m.end(0) - 1
          next unless lexer.in_code?(open) && (close = lexer.matching_delimiter(open))
          # The rules are the first argument that reads as a rules array; a
          # later one is custom messages (keyed by rule name), an earlier one
          # the request or its data.
          top_level_args(lexer, body, open + 1, close).each do |arg|
            if rules = resolve_rules(arg, body, lexer, klass, 0)
              params.concat(rules)
              break
            end
          end
        end
      end
      dedup_params(params)
    end

    # `$request->has(self::ENTITY_KEY)`: the input named by a class constant.
    ILLUMINATE_CONST_READ_RE = /(?:\$request|\brequest\(\s*\))\s*->\s*(#{ILLUMINATE_ACCESSORS})\s*\(\s*(?:self|static)::([A-Z_][A-Z0-9_]*)\s*[,)]/
    # `->paginate(...)` / `simplePaginate` read the current page from the
    # request's `page` input, `cursorPaginate` its `cursor`.
    ILLUMINATE_PAGINATE_RE = /->\s*(paginate|simplePaginate|cursorPaginate)\s*\(/
    # `foreach ($fields as $field)` / `foreach (['a', 'b'] as $k => $field)`.
    ILLUMINATE_FOREACH_RE = /\bforeach\s*\(\s*(\$\w+|\[[^\[\]]*\])\s+as\s+(?:\$\w+\s*=>\s*)?\$(\w+)\s*\)\s*\{/
    STRING_LIST_RE        = /\A\s*(?:(['"])[\w.-]+\1\s*(?:,\s*|\z))+\z/

    # A paginator reads the request unless the call passes the page itself
    # (`paginate($perPage, $columns, $pageName, $page)`, cursor as 4th too);
    # a literal `$pageName` renames the input.
    private def illuminate_paginator_reads(body : String) : Array(Param)
      params = [] of Param
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      body.scan(ILLUMINATE_PAGINATE_RE) do |m|
        open = m.end(0) - 1
        next unless lexer.in_code?(open) && (close = lexer.matching_delimiter(open))
        args = top_level_args(lexer, body, open + 1, close)
        next if args.size >= 4
        name = m[1] == "cursorPaginate" ? "cursor" : "page"
        if page_name = args[2]?
          next unless literal = page_name.match(/\A(['"])([\w.-]+)\1\z/)
          name = literal[2]
        end
        params << Param.new(name, "", "form")
      end
      params
    end

    # Input read in a loop over a literal list of names: `$fields = ['a',
    # 'b']; foreach ($fields as $field) { $request->input($field); }` reads
    # `a` and `b`. Only a list assigned once, of plain string names, and a
    # loop variable the body never reassigns.
    private def illuminate_loop_reads(body : String) : Array(Param)
      params = [] of Param
      lexer = Noir::PhpLexer.new(body, php_mode: true)
      body.scan(ILLUMINATE_FOREACH_RE) do |m|
        next unless lexer.in_code?(m.begin(0)) && (close = lexer.matching_delimiter(m.end(0) - 1))
        var = m[2]
        loop_body = body[m.end(0)...close]
        next if loop_body.matches?(/\$#{var}\s*(?:[.+\-*\/]|\?\?)?=(?![=>])/)
        reads = loop_body.scan(/(?:\$request|\brequest\(\s*\))\s*->\s*(#{ILLUMINATE_ACCESSORS})\s*\(\s*\$#{var}\s*[,)]/)
        next if reads.empty?
        list = m[1]
        if list.starts_with?('$')
          assigns = body.scan(/#{Regex.escape(list)}\b\s*(?:\[[^\]]*\]\s*)?=(?![=>])/)
          next unless assigns.size == 1 && (open = body.index('[', assigns[0].end(0))) && body[assigns[0].end(0)...open].blank?
          next unless list_close = lexer.matching_delimiter(open)
          list = body[open..list_close]
        end
        inner = list[1...-1]
        next unless inner.matches?(STRING_LIST_RE)
        names = inner.scan(/['"]([\w.-]+)['"]/).map(&.[1])
        reads.each { |read| names.each { |name| params << Param.new(name, "", illuminate_read_type(read[1])) } }
      end
      params
    end

    # The comma-separated arguments between `from` and `to` (exclusive).
    private def top_level_args(lexer : Noir::PhpLexer, source : String, from : Int32, to : Int32) : Array(String)
      args = [] of String
      pos = from
      while pos < to
        stop = Math.min(lexer.expression_end(pos), to)
        arg = source[pos...stop].strip
        args << arg unless arg.empty?
        pos = stop + 1
      end
      args
    end

    RULES_SUBSCRIPT_RE = /\A(.*?)\[\s*['"]([\w-]+)['"]\s*\]\z/m
    THIS_MEMBER_RE     = /\A\$this->(\w+)\s*(\(\s*\))?\z/
    LOCAL_VAR_RE       = /\A\$(\w+)\z/

    # Rule keys of a validate call's argument, read only where they are
    # literal: an array, `array_merge(...)` of such, a `$this->rules()`
    # method's returned array or `$this->rules` property initializer of the
    # same class, optionally subscripted (`$this->rules()['update']`), or a
    # local `$rules` assigned one of those (plus its `$rules['x'] = ...` keys).
    # nil when the argument is not a rules array.
    protected def resolve_rules(expr : String, body : String, lexer : Noir::PhpLexer, klass : String?, depth : Int32) : Array(Param)?
      return if depth > 2
      expr = expr.strip
      return rule_key_params(expr) if expr.starts_with?('[')

      if merge = expr.match(/\Aarray_merge\s*\((.*)\)\z/m)
        inner = merge[1]
        merged = top_level_args(Noir::PhpLexer.new(inner, php_mode: true), inner, 0, inner.size)
          .compact_map { |arg| resolve_rules(arg, body, lexer, klass, depth + 1) }.flatten
        return merged.empty? ? nil : merged
      end

      key = nil
      if subscript = expr.match(RULES_SUBSCRIPT_RE)
        expr, key = subscript[1].strip, subscript[2]
      end

      if member = expr.match(THIS_MEMBER_RE)
        array = klass.try { |source| class_member_array(source, member[1], !member[2]?.nil?) }
        array = array_entry(array, key) if array && key
        return array.try { |text| rule_key_params(text) }
      end

      return unless key.nil? && (local = expr.match(LOCAL_VAR_RE))
      name = local[1]
      return if name == "this" || name == "request"
      params = [] of Param
      body.scan(/\$#{name}\s*=(?![=>])/) do |assign|
        next unless lexer.in_code?(assign.begin(0))
        value = body[assign.end(0)...lexer.expression_end(assign.end(0))]
        resolve_rules(value, body, lexer, klass, depth + 1).try { |found| params.concat(found) }
      end
      body.scan(/\$#{name}\[\s*['"]([\w-]+)['"]\s*\](?:\[\s*\])?\s*=(?![=>])/) do |entry|
        next unless lexer.in_code?(entry.begin(0))
        params << Param.new(entry[1], "", "form")
        value = body[entry.end(0)...lexer.expression_end(entry.end(0))]
        params << Param.new("#{entry[1]}_confirmation", "", "form") if value.matches?(/['"][^'"]*\bconfirmed\b/)
      end
      params.empty? ? nil : params
    end

    # The array literal a class's `name()` method returns, or its `$name`
    # property is initialized to.
    # When the class defines no `rules()` method, use its `$rules` property, the usual backing
    # property for inherited rules.
    private def class_member_array(klass : String, name : String, method : Bool) : String?
      if method && (sig = klass.match(/(?:public|protected|private)\s+(?:static\s+)?function\s+#{name}\s*\(/))
        return unless method_body = extract_php_method_body_after(klass, sig.begin(0))
        return unless ret = method_body[0].match(/\breturn\s+\[/)
        return literal_array_at(method_body[0], ret.end(0) - 1)
      end
      return unless prop = klass.match(/(?:public|protected|private|var)\s+(?:static\s+)?(?:\??[\w\\|]+\s+)?\$#{name}\s*=\s*\[/)
      literal_array_at(klass, prop.end(0) - 1)
    end

    private def literal_array_at(source : String, open : Int32) : String?
      close = Noir::PhpLexer.new(source, php_mode: true).matching_delimiter(open)
      source[open..close] if close
    end

    # The array value of `key` at the top level of an array literal.
    private def array_entry(array : String, key : String) : String?
      parser = Noir::PhpBlockParser.new(array, php_mode: true)
      keyed_array_value(parser, 0, key).try { |(open, close)| parser.lexer.source(open..close) }
    end

    # `{open, close}` of the array literal `key` maps to at the top level of
    # the array literal opening at `open`.
    protected def keyed_array_value(parser : Noir::PhpBlockParser, open : Int32, key : String) : Tuple(Int32, Int32)?
      parser.array_entries(open).try &.each do |entry|
        next unless (k = entry.key) && php_string_key(parser, k) == key && parser.lexer.masked[entry.value.begin]? == '['
        close = parser.close_of(entry.value.begin)
        return {entry.value.begin, close} if close
      end
      nil
    end

    # The text of a quoted array key (`'prefix'`), or nil for any other key.
    protected def php_string_key(parser : Noir::PhpBlockParser, range : Range(Int32, Int32)) : String?
      parser.lexer.source(range).match(/\A(['"])([^'"]*)\1\z/).try(&.[2])
    end

    # `'password' => 'required|confirmed'`: Laravel's `confirmed` rule reads
    # a second input, `password_confirmation`.
    RULE_CONFIRMED_RE = /['"]([\w-]+)['"]\s*=>\s*(?:['"][^'"]*\bconfirmed\b|\[[^\]]*['"]confirmed['"])/

    # One "form" param per key of a validation rules array or `rules()` body.
    protected def rule_key_params(rules : String) : Array(Param)
      params = rules.scan(RULE_KEY_RE).map { |m| Param.new(m[1], "", "form") }
      rules.scan(RULE_CONFIRMED_RE) { |m| params << Param.new("#{m[1]}_confirmation", "", "form") }
      params
    end

    # ASCII byte values for the structural delimiters scanned below.
    # All are < 0x80, so they can never collide with a UTF-8 multi-byte
    # continuation/lead byte (>= 0x80) — see `find_matching_php_close_brace`.
    private BYTE_NEWLINE     = '\n'.ord.to_u8
    private BYTE_STAR        = '*'.ord.to_u8
    private BYTE_SLASH       = '/'.ord.to_u8
    private BYTE_HASH        = '#'.ord.to_u8
    private BYTE_BACKSLASH   = '\\'.ord.to_u8
    private BYTE_DQUOTE      = '"'.ord.to_u8
    private BYTE_SQUOTE      = '\''.ord.to_u8
    private BYTE_OPEN_BRACE  = '{'.ord.to_u8
    private BYTE_CLOSE_BRACE = '}'.ord.to_u8

    # Find the `}` that closes the `{` at `open_pos`, skipping braces inside
    # strings and comments.
    #
    # Scans the raw byte buffer for O(1) positional access instead of
    # `String#[](Int)`, which is O(n) on strings containing multi-byte
    # characters and turned this loop into O(n^2). CJK-commented PHP (e.g.
    # CRMEB's Chinese docblocks) made noir hang for minutes per large
    # controller; byte scanning keeps it linear. Every delimiter we look for
    # is ASCII, and UTF-8 only uses bytes >= 0x80 for multi-byte sequences,
    # so a Chinese character can never be mistaken for a quote or brace.
    #
    # NOTE: a heredoc/nowdoc-aware, fully shared replacement lives in
    # `Noir::PhpLexer` (see the Laravel analyzer). Analyzers that call this in
    # a loop should migrate to building one `PhpLexer` per file and reusing
    # `matching_delimiter` — constructing a lexer per call re-lexes the whole
    # file and is ~hundreds of times slower on method-heavy controllers.
    protected def find_matching_php_close_brace(content : String, open_pos : Int32) : Int32?
      start = content.char_index_to_byte_index(open_pos)
      return unless start
      close = find_matching_php_close_brace_at_byte(content, start)
      content.byte_index_to_char_index(close) if close
    end

    # BYTE-offset form of `find_matching_php_close_brace`: takes and returns
    # byte offsets, so a per-route caller pays no O(n) char/byte conversion.
    protected def find_matching_php_close_brace_at_byte(content : String, start : Int32) : Int32?
      bytes = content.to_slice
      return unless start < bytes.size && bytes[start] == BYTE_OPEN_BRACE

      depth = 0
      in_string = false
      in_line_comment = false
      in_block_comment = false
      escaped = false
      quote = 0_u8
      pos = start
      size = bytes.size

      while pos < size
        char = bytes[pos]
        next_char = pos + 1 < size ? bytes[pos + 1] : 0_u8

        if in_line_comment
          in_line_comment = false if char == BYTE_NEWLINE
        elsif in_block_comment
          if char == BYTE_STAR && next_char == BYTE_SLASH
            in_block_comment = false
            pos += 1
          end
        elsif in_string
          if escaped
            escaped = false
          elsif char == BYTE_BACKSLASH
            escaped = true
          elsif char == quote
            in_string = false
          end
        elsif char == BYTE_SLASH && next_char == BYTE_SLASH
          in_line_comment = true
          pos += 1
        elsif char == BYTE_SLASH && next_char == BYTE_STAR
          in_block_comment = true
          pos += 1
        elsif char == BYTE_HASH
          in_line_comment = true
        elsif char == BYTE_DQUOTE || char == BYTE_SQUOTE
          in_string = true
          quote = char
        elsif char == BYTE_OPEN_BRACE
          depth += 1
        elsif char == BYTE_CLOSE_BRACE
          depth -= 1
          return pos if depth == 0
        end

        pos += 1
      end

      nil
    end
  end
end
