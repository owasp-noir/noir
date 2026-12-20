require "../../engines/php_engine"
require "../../../utils/char_offsets"
require "./php_switch_routes"

module Analyzer::Php
  class Php < PhpEngine
    analyzer_for "php_pure"

    # Precompiled once at load. The per-line gate below runs on every line
    # of every `.php` file in the project, and Crystal's `String#includes?`
    # is measurably slower than a single precompiled `Regex#matches?` call,
    # so one union regex beats seven `includes?` scans per line.
    ALLOW_PATTERNS_RE = Regex.union(["$_GET", "$_POST", "$_REQUEST", "$_SERVER", "$_COOKIE", "$_FILES", "filter_input"])

    # The raw request body: `file_get_contents('php://input')`.
    PHP_INPUT_READ    = %q(file_get_contents\s*\(\s*['"]php://input['"]\s*\))
    PHP_INPUT_READ_RE = /#{PHP_INPUT_READ}/
    # `$raw = file_get_contents('php://input');`, possibly wrapped in a call
    # such as `trim(` — captures the variable holding the body.
    PHP_INPUT_VAR_RE = /\$(\w+)\s*=\s*(?:\w+\s*\(\s*)*#{PHP_INPUT_READ}/
    # `$data = json_decode(file_get_contents('php://input'), true);`
    PHP_INPUT_JSON_VAR_RE = /\$(\w+)\s*=\s*json_decode\s*\(\s*#{PHP_INPUT_READ}/

    # Directory names that conventionally hold the document root. A
    # directory only counts as one when it *also* contains an
    # `index.php` front controller — that requirement is what keeps this
    # safe: a static-site build output like `docs/public/` ships
    # `index.html`, never `index.php`, so it is not mistaken for a web
    # root. (See the warning in `Analyzer#web_root_path` about bare
    # `public/` / `www/` markers.)
    WEBROOT_DIR_NAMES = ["public", "webroot", "public_html", "htdocs", "www", "web"]

    # Siblings of a document root that a layout with one served directory has
    # and a site served from its root does not: dependencies, application
    # code, configuration, runtime data and CLI/CI tooling.
    MANAGED_SIBLING_DIRS = %w[vendor src app config storage bootstrap var database bin scripts dev build tools tests test]

    # A plain PHP tree serves a root-level `docs/` section like any other
    # directory (`docs/index.php?page=…`, `docs/search.php`), so it is not
    # skipped here as it is for framework adapters.
    protected def root_docs_skipped? : Bool
      false
    end

    # Per document root: {expanded web root, normalized web root}.
    # Lazily built; fibers are cooperative and nothing here yields, so a
    # plain memo is safe under `parallel_file_scan`.
    @php_web_roots : Array(Tuple(String, String))? = nil
    # Normalized roots of composer-managed projects.
    @php_managed_roots : Array(String)? = nil
    # Normalized directories whose own `.htaccess` keeps PHP from running.
    @php_denied_roots : Array(String)? = nil

    # `.htaccess` directives that turn a whole directory away, one per line
    # (a CRLF file ends each one in `\r`).
    HTACCESS_DENY_RE = /^[ \t]*(?:Deny[ \t]+from[ \t]+all|Require[ \t]+all[ \t]+denied)[ \t\r]*$/mi
    # Any grant at all (`Allow from`, `Require ip/granted/valid-user`) means
    # the deny is conditional, so the directory is left alone.
    HTACCESS_GRANT_RE = /^[ \t]*(?:Allow[ \t]+from|Require[ \t]+(?!all[ \t]+denied\b))/mi
    # Blocks that scope a deny to some files/URLs or to a request condition
    # (`<If "%{HTTP_USER_AGENT} =~ /bot/">`): a deny inside one is not a deny
    # of the directory.
    HTACCESS_SCOPED_BLOCK_RE = /<(Files|FilesMatch|Limit|LimitExcept|Directory|DirectoryMatch|Location|LocationMatch|ElseIf|Else|If)\b.*?<\/\1>/mi
    # A `<Files>` / `<FilesMatch>` block: its pattern and its body.
    HTACCESS_FILES_BLOCK_RE = /<Files(?:Match)?\b([^>]*)>(.*?)<\/Files(?:Match)?>/mi
    # The pattern of a block that takes in every PHP file: `*.php`, `\.php$`,
    # `.*\.php$`, `\.(php|phtml)$`. What precedes `.php` is nothing, an
    # anchor or a wildcard, and the extension is `php` or a group holding it
    # as a whole alternative. A literal name (`config.php`,
    # `^(config|settings)\.php$`, `^(xmlrpc|wp-login)\.php$`) or another
    # extension (`.phps`, `.php5`, `.php.bak`, `.php[0-9]`) is a few files,
    # which hardening idioms deny while the rest of the site stays served.
    HTACCESS_ALL_PHP_PATTERN_RE = /\A\s*(?:~\s*)?["']?(?:\(\?-?i\))?(?:\^?\.[*+]|\^?\[\^\/\]\*|\^|\*)?\\?\.(?:php|\((?:\?:)?(?:\w+\|)*php(?:\|\w+)*\))\$?["']?\s*\z/i
    HTACCESS_PHP_OFF_RE         = /^[ \t]*(?:SetHandler[ \t]+!|RemoveHandler\b|Deny[ \t]+from[ \t]+all\b|Require[ \t]+all[ \t]+denied\b)/mi
    # The block regexes above rescan to EOF from every unclosed opening tag,
    # so a hostile file of them is quadratic: 440KB stalled a scan for 8s and
    # 64KB of unclosed `<Files>` still costs about 0.35s per file. Real
    # `.htaccess` files are a few KB; past this size the file is read as not
    # denying anything, as if the check did not exist, which holds the worst
    # case to a few tens of milliseconds.
    # Treat oversized files as having no denial evidence.
    HTACCESS_MAX_BYTES = 16_384

    # `<?php`, `?>` and whitespace: what is left of an `index.php` once
    # these and its comments go, if it is only a placeholder.
    PHP_TAG_OR_SPACE_RE = /<\?(?:php)?|\?>|\s+/i

    # URL with a hidden directory (`.github/`, `.phan/`) in it; `.well-known`
    # is a real served path.
    HIDDEN_DIR_URL_RE = %r{(?:^|/)\.(?!well-known/)[^/]+/}

    LARAVEL_ROUTE_IMPORT_RE = /\buse\s+\\?Illuminate\\Support\\Facades\\Route\s*;/i
    LARAVEL_ROUTE_CALL_RE   = /\bRoute\s*::\s*(\w+)\s*\(/i
    LARAVEL_ROUTE_CHAIN_RE  = /\G\s*->\s*(\w+)\s*\(/i
    LARAVEL_ROUTE_METHOD_RE = /\A(?:get|post|put|patch|delete|options|head|query|any|match|addRoute|group|prefix|middleware|(?:api)?(?:resources?|singleton)|redirect|permanentRedirect|view|inertia|livewire)\z/i

    # Document roots discovered in this scan.
    #
    # Framework layouts (Laravel, Slim → `public/`; CakePHP → `webroot/`)
    # serve exactly one directory; everything else — controllers, config,
    # `bootstrap/`, `bin/` — is on disk but not addressable over HTTP.
    # Emitting those as endpoints invents attack surface that does not
    # exist, which is why they used to be suppressed wholesale by dropping
    # this analyzer whenever a framework was present.
    #
    # Returning an empty list means "no dedicated document root", which is
    # the correct reading for WordPress and for plain-PHP trees: there the
    # repository root *is* the web root, so every `.php` really is
    # reachable and the caller keeps the base-relative behaviour.
    private def php_web_roots : Array(Tuple(String, String))
      cached = @php_web_roots
      return cached if cached

      roots = [] of Tuple(String, String)
      get_files_by_extension(".php").each do |file|
        next unless File.basename(file).compare("index.php", case_insensitive: true) == 0

        dir = File.dirname(file)
        next unless WEBROOT_DIR_NAMES.includes?(File.basename(dir).downcase)
        # A "Silence is golden" `index.php` guards a directory listing; it is
        # not a front controller, so it does not make its folder a doc root.
        next if php_code(read_file_content(file)).gsub(PHP_TAG_OR_SPACE_RE, "").empty?

        expanded = Noir::PathScope.expand(dir)
        next if roots.any? { |existing, _| existing == expanded }
        roots << {expanded, Noir::PathScope.normalize_root(expanded)}
      end

      @php_web_roots = roots
      roots
    end

    # Roots of composer-managed projects. A `composer.json` means the tree
    # is an application or library with a defined entry point, not a
    # directory of directly-served scripts.
    private def php_managed_roots : Array(String)
      cached = @php_managed_roots
      return cached if cached

      roots = [] of String
      # Basename index rather than a walk of the whole `file_map` — a
      # monorepo holds a few `composer.json` files among tens of
      # thousands of entries.
      get_files_by_basename("composer.json").each do |file|
        normalized = Noir::PathScope.normalize_root(File.dirname(file))
        roots << normalized unless roots.includes?(normalized)
      end
      # A Nextcloud/ownCloud app (`<app>/appinfo/info.xml`) is likewise
      # served only through the server's front controller, so its own
      # `.php` files are not URLs.
      get_files_by_basename("info.xml").each do |file|
        appinfo = File.dirname(file)
        next unless File.basename(appinfo) == "appinfo"
        normalized = Noir::PathScope.normalize_root(File.dirname(appinfo))
        roots << normalized unless roots.includes?(normalized)
      end
      # A real document root likewise names the one directory that is served:
      # `scripts/`, `dev/` and `test/` next to Dolibarr's `htdocs/` are CLI and
      # CI tooling even though the repo has no `composer.json`. Only when the
      # parent looks like that kind of layout, though: a legacy site served
      # from its root (`index.php`, `admin/`, `api/`) that happens to have a
      # `public/` folder serves the rest of the tree too.
      php_web_roots.each do |expanded, _|
        parent = File.dirname(expanded)
        next unless managed_layout?(parent)
        normalized = Noir::PathScope.normalize_root(parent)
        roots << normalized unless roots.includes?(normalized)
      end

      @php_managed_roots = roots
      roots
    end

    # Whether `parent`, the directory holding a document root, is a managed
    # layout rather than a site served from its own root: it has no
    # `index.php` of its own (that would be a front controller there) and
    # sits beside at least one of `MANAGED_SIBLING_DIRS`.
    private def managed_layout?(parent : String) : Bool
      return false if File.exists?(File.join(parent, "index.php"))
      MANAGED_SIBLING_DIRS.any? { |name| Dir.exists?(File.join(parent, name)) }
    end

    # Directories the app's own `.htaccess` makes unreachable: everything is
    # denied (osTicket `include/`), or PHP files are not handed to PHP
    # (Dolibarr `htdocs/includes/`, upload dirs).
    private def php_denied_roots : Array(String)
      cached = @php_denied_roots
      return cached if cached

      roots = [] of String
      get_files_by_basename(".htaccess").each do |file|
        next unless htaccess_denies_php?(read_file_content(file))
        roots << Noir::PathScope.normalize_root(File.dirname(file))
      end

      @php_denied_roots = roots
      roots
    end

    private def htaccess_denies_php?(text : String) : Bool
      return false if text.bytesize > HTACCESS_MAX_BYTES
      return false if text.matches?(HTACCESS_GRANT_RE)
      return true if text.gsub(HTACCESS_SCOPED_BLOCK_RE, "").matches?(HTACCESS_DENY_RE)
      text.scan(HTACCESS_FILES_BLOCK_RE).any? { |block| block[1].matches?(HTACCESS_ALL_PHP_PATTERN_RE) && block[2].matches?(HTACCESS_PHP_OFF_RE) }
    end

    # URL base for `path`, or nil when the file is not web-servable.
    #
    # Three layouts, decided per file so a monorepo can hold all of them:
    #
    #   1. Under a document root (`public/`, `webroot/`, …) — servable;
    #      the URL is relative to that root. This is what keeps a legacy
    #      `public/upload.php` visible next to a Laravel app.
    #   2. Inside a composer-managed project but outside its document
    #      root — not servable. Controllers, `config/`, `bootstrap/` and
    #      `vendor/` live on disk but are never addressable, and emitting
    #      them invents attack surface. This is the noise that used to be
    #      suppressed by dropping the whole analyzer.
    #   3. Neither — the directory *is* the document root. WordPress and
    #      plain-PHP trees serve every `.php` where it sits, so the
    #      original base-relative behaviour is correct and preserved.
    #
    # Whichever layout applies, a directory whose `.htaccess` denies it (or
    # disables PHP in it) serves nothing. A deny *above* the document root
    # only protects what lies outside it, so only denies below it count.
    # Returns {base, path, explicit_web_root}, or nil for a file outside the
    # served tree. The first two values go to `get_relative_path`.
    #
    # Both elements must be in the same shape. Document roots are stored
    # expanded (they are discovered via `File.expand_path`), while `path`
    # arrives however the scan base was given — relative for `-b spec/...`.
    # Mixing the two silently fails to strip the prefix and emits the whole
    # path as the URL, so the doc-root branch pairs the expanded root with
    # the expanded path, and the fallback keeps both as-given.
    private def php_url_base_for(path : String) : Tuple(String, String, Bool)?
      expanded = Noir::PathScope.expand(path)

      inside = php_web_roots.find { |_, web_root| Noir::PathScope.under_normalized_root?(expanded, web_root) }
      above = inside ? inside[1].size : 0
      return if php_denied_roots.any? { |root| root.size > above && Noir::PathScope.under_normalized_root?(expanded, root) }
      return {inside[0], expanded, true} if inside

      return if php_managed_roots.any? { |root| Noir::PathScope.under_normalized_root?(expanded, root) }

      {php_base_path_for(path), path, false}
    end

    def analyze_file(path : String) : Array(Endpoint)
      return [] of Endpoint unless File.extname(path).downcase == ".php"

      resolved = php_url_base_for(path)
      return [] of Endpoint unless resolved
      url_base, url_path, explicit_web_root = resolved

      relative_path = get_relative_path(url_base, url_path)
      # Hidden directories hold tooling and caches, not pages.
      return [] of Endpoint if relative_path.matches?(HIDDEN_DIR_URL_RE)

      endpoints = [] of Endpoint
      include_callee = callees_needed?

      content = read_file_content(path)
      # A front controller that routes with `switch ($uri)` is its routes;
      # `/index.php` itself is not an address of its own then.
      if routes = switch_route_endpoints(content, path, include_callee)
        return routes
      end

      # A partial Laravel checkout may have the route declarations without
      # the Composer manifest or front controller. Files inside a known
      # document root still have their own URLs.
      return endpoints if !explicit_web_root && laravel_route_declarations?(path, content)

      params_query = [] of Param
      params_body = [] of Param
      methods = [] of String

      has_superglobals = content.includes?("$_") || content.includes?("filter_input")
      has_json_body = content.includes?("php://input")
      if has_superglobals || has_json_body
        lexer = Noir::PhpLexer.new(content)
        code = lexer.without_comments
        # Pure-PHP still emits a GET pseudo-endpoint per file even when no
        # superglobals are present. Only the input-reference walk is gated.
        scan_superglobal_reads(code, params_query, params_body, methods, lexer) if has_superglobals

        # A JSON API reads its body from `php://input` instead of `$_POST`.
        if has_json_body
          json_keys = php_input_json_keys(code, lexer)
          if json_keys
            methods << "POST"
            json_keys.each { |name| params_body << Param.new(name, "", "json") }
          end
        end
      end

      # For the pure-PHP analyzer we are parameter-driven (not route-driven).
      # A file with thousands of superglobal references (e.g. a large controller
      # with many action methods) used to produce thousands of near-identical
      # Endpoint objects for the same pseudo-path. The optimizer would later
      # collapse them by (method, url) while merging params. Creating the
      # duplicates up-front was extremely expensive on large files.
      #
      # We emit at most the POST pseudo-endpoint (when any POST/REQUEST/FILES
      # reference was seen) plus the always-present GET pseudo-endpoint (for
      # query/cookie/header params discovered in the file). We also deduplicate
      # params by (name, param_type) in first-seen order so that the Endpoint
      # objects we hand to later stages carry the same logical set that the
      # optimizer would have produced. This is semantically identical to the
      # previous behaviour for all observable outputs and test expectations,
      # but avoids the O(N) explosion in intermediate objects.
      #
      # Note: unlike real framework analyzers, this one only ever contributes
      # "POST" (or nothing) to the methods list; the GET is emitted separately.
      # The wording is intentionally specific to avoid implying full multi-verb
      # route support here.
      distinct_methods = methods.uniq
      query_params = unique_params_preserve_order(params_query)
      body_params = unique_params_preserve_order(params_body)

      details = Details.new(PathInfo.new(path))
      distinct_methods.each do |method|
        endpoints << Endpoint.new("/#{relative_path}", method, body_params, details)
      end
      endpoints << Endpoint.new("/#{relative_path}", "GET", query_params, details)
      attach_file_callees(endpoints, content, path) if include_callee

      endpoints
    end

    private def laravel_route_declarations?(path : String, content : String) : Bool
      return false unless File.basename(path).in?("web.php", "api.php") && File.basename(File.dirname(path)) == "routes"
      return false unless content.matches?(LARAVEL_ROUTE_IMPORT_RE)

      lexer = Noir::PhpLexer.new(content)
      code = lexer.masked.join
      return false unless code.matches?(LARAVEL_ROUTE_IMPORT_RE)

      offsets = Noir::CharOffsets.new(code)
      code.scan(LARAVEL_ROUTE_CALL_RE) do |call|
        loop do
          return true if call[1].matches?(LARAVEL_ROUTE_METHOD_RE)

          # Follow registrar calls such as Route::name(...)->get(...).
          closing = lexer.matching_delimiter(offsets.end(call) - 1)
          break unless closing
          chained = offsets.match(LARAVEL_ROUTE_CHAIN_RE, closing + 1)
          break unless chained
          call = chained
        end
      end
      false
    end

    # Every superglobal read in `code`, which has its comments blanked
    private def scan_superglobal_reads(code : String,
                                       params_query : Array(Param),
                                       params_body : Array(Param),
                                       methods : Array(String),
                                       lexer : Noir::PhpLexer? = nil,
                                       offset : Int32 = 0)
      return unless ALLOW_PATTERNS_RE.matches?(code)

      each_superglobal_read(code, lexer, offset) do |source, name|
        apply_param_reference(source, name, params_query, params_body, methods)
      end
    end

    private def apply_param_reference(method : String,
                                      param_name : String,
                                      params_query : Array(Param),
                                      params_body : Array(Param),
                                      methods : Array(String))
      if method == "GET"
        params_query << Param.new(param_name, "", "query")
      elsif method == "POST"
        params_body << Param.new(param_name, "", "form")
        methods << "POST"
      elsif method == "REQUEST"
        params_query << Param.new(param_name, "", "query")
        params_body << Param.new(param_name, "", "form")
        methods << "POST"
      elsif method == "SERVER"
        if param_name.includes? "HTTP_"
          header_name = param_name.sub("HTTP_", "").gsub("_", "-")
          params_query << Param.new(header_name, "", "header")
          params_body << Param.new(header_name, "", "header")
        end
      elsif method == "COOKIE"
        params_query << Param.new(param_name, "", "cookie")
        params_body << Param.new(param_name, "", "cookie")
      elsif method == "FILES"
        params_body << Param.new(param_name, "", "file")
        methods << "POST"
      end
    end

    # Keys read from a JSON body decoded off `php://input`, in first-seen
    # order, or nil when the file does not read the request body at all.
    #
    #   $data = json_decode(file_get_contents('php://input'), true);
    #   $data['orderId']            # array style
    #
    #   $raw  = file_get_contents('php://input');
    #   $json = json_decode($raw);
    #   $json->orderId              # object style
    #
    # Only the first level is reported: `$data['customer']['email']` is the
    # `customer` key. A method call (`$json->toArray()`) is not a key.
    private def php_input_json_keys(code : String, lexer : Noir::PhpLexer, offset : Int32 = 0) : Array(String)?
      json_vars = php_input_json_vars(code, lexer, offset)
      json_vars && php_json_keys(code, json_vars, lexer, offset)
    end

    # Variables holding the decoded JSON body, or nil when `code` does not
    # read the request body at all.
    private def php_input_json_vars(code : String, lexer : Noir::PhpLexer, offset : Int32 = 0) : Array(String)?
      body_read = code.scan(PHP_INPUT_READ_RE).any? { |match| lexer.in_code?(offset + match.begin(0)) }
      return unless body_read

      raw_vars = code.scan(PHP_INPUT_VAR_RE).compact_map do |match|
        match[1] if lexer.in_code?(offset + match.begin(0))
      end
      json_vars = code.scan(PHP_INPUT_JSON_VAR_RE).compact_map do |match|
        match[1] if lexer.in_code?(offset + match.begin(0))
      end

      raw_vars.uniq.each do |raw|
        code.scan(/\$(\w+)\s*=\s*json_decode\s*\(\s*\$#{Regex.escape(raw)}\b/) do |match|
          json_vars << match[1] if lexer.in_code?(offset + match.begin(0))
        end
      end
      json_vars.uniq
    end

    # Order-preserving dedup of params by (name, param_type).
    # The pure-PHP analyzer accumulates every superglobal reference it sees.
    # For files with repeated references the lists can contain many
    # duplicates. The final endpoint(s) for a pseudo-path must expose the
    # unique set (as params_to_hash and the optimizer's merge logic do).
    # We dedup here in first-seen order so that we construct far fewer
    # Endpoint objects while still producing identical observable param
    # sets for every (method, url) pair.
    private def unique_params_preserve_order(params : Array(Param)) : Array(Param)
      seen = Set(Tuple(String, String)).new
      result = [] of Param
      params.each do |p|
        key = {p.name, p.param_type}
        unless seen.includes?(key)
          seen.add(key)
          result << p
        end
      end
      result
    end

    private def attach_file_callees(endpoints : Array(Endpoint), content : String, path : String)
      callees = Noir::PhpCalleeExtractor.callees_for_body(executable_file_content(content), path, 1, php_mode: false)
      endpoints.each do |endpoint|
        attach_php_callees(endpoint, callees)
      end
    end

    private def executable_file_content(content : String) : String
      declaration_ranges = [] of Tuple(Int32, Int32)
      declaration_regex = /\b(?:abstract\s+|final\s+)?(?:class|interface|trait|enum)\s+[A-Za-z_]\w*[^{]*\{|\bfunction\s+&?\s*[A-Za-z_]\w*[^{]*\{/m
      offset = 0

      while offset < content.size
        match = declaration_regex.match(content, offset)
        break unless match

        brace_pos = match.end(0) - 1
        close_pos = find_matching_php_close_brace(content, brace_pos)
        unless close_pos
          offset = match.end(0)
          next
        end

        declaration_ranges << {match.begin(0), close_pos + 1}
        offset = close_pos + 1
      end

      return content if declaration_ranges.empty?

      blank_ranges(content, declaration_ranges)
    end

    private def blank_ranges(content : String, ranges : Array(Tuple(Int32, Int32))) : String
      String.build do |io|
        offset = 0
        ranges.each do |range_start, range_end|
          io << content[offset...range_start]
          io << blank_preserving_newlines(content[range_start...range_end])
          offset = range_end
        end
        io << content[offset..]
      end
    end

    private def blank_preserving_newlines(content : String) : String
      String.build do |io|
        content.each_char do |char|
          io << (char == '\n' ? '\n' : ' ')
        end
      end
    end
  end
end
