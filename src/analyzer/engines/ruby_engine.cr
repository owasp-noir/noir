require "../../miniparsers/ruby_source_index"
require "../../models/analyzer"
require "../../miniparsers/ruby_callee_extractor"
require "../../miniparsers/extraction_result_cache"
require "../../utils/jvm_delimiter"
require "../../utils/top_level_split"
require "../../utils/text_file"

module Analyzer::Ruby
  # Request body variables tracked while a controller or route block is
  # scanned. Rails and Sinatra share the same JSON body access idioms.
  class RubyJsonBody
    getter raw = Set(String).new
    getter parsed = Set(String).new
  end

  abstract class RubyEngine < Analyzer
    HTTP_VERBS = ["get", "post", "put", "delete", "patch", "head", "options"]

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile). The verb set is fixed, so precompile the
    # `<verb> "<path>"` matchers once at load time.
    VERB_ROUTE_PATTERNS = HTTP_VERBS.map do |verb|
      {verb, /^#{verb}\s*\(?\s*['"](.+?)['"]/}
    end

    # Minitest's `*_test.rb` and RSpec's `*_spec.rb` conventions are
    # rigid in Ruby — `rake test` / `mri test` only run files matching
    # the first, and `rspec` discovers the second. Production Ruby
    # never adopts either filename, so the suffix check is safe for
    # every Ruby analyzer (sinatra, grape, roda, hanami). Promoted
    # from `Analyzer::Ruby::Sinatra` (#1571) so the rest of the
    # family stays in sync.
    #
    # Test::Unit / Minitest equally support the inverse `test_*.rb`
    # prefix (`rake test` globs `test/test_*.rb`). gollum, for
    # instance, exercises its modular Sinatra app exclusively through
    # `test/test_app.rb`-style files whose inline Rack::Test requests
    # (`get "/wiki/Home"`, `post "/gollum/upload_file"`) are
    # indistinguishable from real route registrations to a line-based
    # matcher — ~70 phantom endpoints per scan. Production route files
    # never carry the `test_` prefix, so it is as safe as the suffix
    # forms. We match on the basename only (never the full path) so a
    # legitimate app that merely lives under a `spec/`-suffixed
    # absolute path — e.g. noir's own fixtures — is untouched.
    def self.ruby_test_path?(path : String) : Bool
      base = File.basename(path)
      return true if base.ends_with?("_test.rb") || base.ends_with?("_spec.rb")
      return true if base.starts_with?("test_") && base.ends_with?(".rb")
      false
    end

    RUBY_NON_PRODUCTION_DIRS = Set{
      "spec", "test", "tests", "features",
      "benchmark", "benchmarks", "examples",
      "coverage", "tmp",
    }

    # Whole-tree Ruby analyzers (Sinatra/Grape/Roda/WEBrick) otherwise see
    # Rack test helpers, benchmark apps, and framework examples as live
    # services. Match these directories only relative to the configured scan
    # root so noir's own fixture tree under `spec/functional_test/fixtures`
    # is not accidentally skipped when the fixture directory itself is the
    # base path.
    # Exact translation of the three-way check this replaces:
    # `relative == dir` and `relative.starts_with?("#{dir}/")` collapse to
    # the leading branch, `relative.includes?("/#{dir}/")` to the second.
    # Deliberately NOT `(?:\A|\/)dir(?:\/|\z)`, which would also match a
    # trailing segment (`app/spec`) the old chain rejected.
    #
    # The chain built two interpolated Strings per directory per call —
    # 18 allocations on every Ruby file, for every whole-tree Ruby
    # analyzer — before scanning for each of them separately.
    RUBY_NON_PRODUCTION_PATH_RE = begin
      alternation = RUBY_NON_PRODUCTION_DIRS.join("|") { |dir| Regex.escape(dir) }
      Regex.new("\\A(?:#{alternation})(?:/|\\z)|/(?:#{alternation})/")
    end

    protected def ruby_non_production_path?(path : String) : Bool
      return true if RubyEngine.ruby_test_path?(path)

      relative = ruby_relative_path(path)
      relative = relative.gsub('\\', '/') if relative.includes?('\\')
      relative.matches?(RUBY_NON_PRODUCTION_PATH_RE)
    end

    private def ruby_relative_path(path : String) : String
      normalized = normalized_configured_base_for(path)
      return File.basename(path) unless normalized

      expanded = CodeLocator.instance.expanded_path_for(path)
      return File.basename(path) unless Noir::PathScope.under_normalized_root?(expanded, normalized)

      relative = expanded[normalized.size..].lchop('/')
      relative.empty? ? File.basename(path) : relative
    end

    private def normalized_configured_base_for(path : String) : String?
      return @normalized_base_paths.first?.try(&.[1]) if @normalized_base_paths.size <= 1

      base = configured_base_for(path)
      @normalized_base_paths.each do |candidate, normalized|
        return normalized if candidate == base
      end
      nil
    end

    # Match the `<verb> "<path>"` idiom on a single line and return the first
    # endpoint found, or an empty endpoint if none match. Shared by Hanami
    # and Sinatra (Rails uses a different per-line-multi-match shape).
    def line_to_endpoint(content : String, details : Details? = nil) : Endpoint
      # Anchor the verb to the start of the (stripped) line so a
      # string literal that happens to *contain* a DSL verb stays
      # out — `hint = "Try get '/from-string' do ... end"` was
      # picking up `/from-string` as a real route pre-fix. Anything
      # the Sinatra/Hanami DSL accepts is invoked at statement
      # start (possibly after a block opener), so this is a tight
      # constraint without false-negatives in the bundled fixtures.
      leading = content.lstrip
      VERB_ROUTE_PATTERNS.each do |verb, verb_pattern|
        next if !leading.starts_with?(verb)
        next if leading.size > verb.size && (leading[verb.size].alphanumeric? || leading[verb.size] == '_')

        if m = leading.match(verb_pattern)
          path = normalize_ruby_interpolation(m[1])
          # Sinatra/Hanami route patterns are always rooted at `/` (or an
          # interpolated `{prefix}` segment). The verb words double as
          # ordinary Ruby methods — ActiveRecord migrations run
          # `delete "DELETE FROM articles WHERE ..."`, HTTP clients call
          # `post "https://..."`, etc. — so a string argument that isn't a
          # rooted path is not a route. Without this guard the Sinatra
          # analyzer (which scans every `.rb` file) turned raw SQL into
          # phantom `DELETE /DELETE FROM ...` endpoints.
          next unless path.starts_with?('/') || path.starts_with?('{')
          if details
            return Endpoint.new(path, verb.upcase, details)
          else
            return Endpoint.new(path, verb.upcase)
          end
        end
      end
      Endpoint.new("", "")
    end

    # Rails, Hanami and Sinatra all spell a route `get "/books" …`, and every
    # Ruby analyzer is handed every `.rb` file in the scan, so each one could
    # parse the others' route table with its own DSL. These two predicates
    # identify a file as unmistakably belonging to Rails or to Hanami; an
    # analyzer that is neither uses them to step aside.
    #
    # `Rails.application.routes.draw` and `Hanami::Routes` are positive
    # markers — a router that carries one is that framework's and nobody
    # else's. There is deliberately no Sinatra equivalent: a Sinatra route
    # file can be a bare `get "/x" do … end` with no framework reference at
    # all, which is why the checks run in this direction only.
    protected def rails_router_source?(source : String) : Bool
      return false unless source.includes?("draw") || source.includes?("ActionDispatch")
      index = Noir::RubySourceIndex.parse(source)
      index.constants.includes?("ActionDispatch::Routing") ||
        index.calls.any? { |call| call.name == "draw" && call.receiver.ends_with?(".routes") }
    end

    protected def hanami_router_source?(source : String) : Bool
      return false unless source.includes?("Hanami")
      index = Noir::RubySourceIndex.parse(source)
      index.constants.any?(&.starts_with?("Hanami::Rout")) ||
        index.calls.any? { |call| call.receiver.lchop("::") == "Hanami" && call.name.in?("app", "routes") }
    end

    protected def rails_router_file?(path : String) : Bool
      rails_router_source?(read_file_content(path))
    rescue
      false
    end

    protected def hanami_router_file?(path : String) : Bool
      hanami_router_source?(read_file_content(path))
    rescue
      false
    end

    # `request.env["HTTP_USER_AGENT"]` is the `User-Agent` request header.
    # Other Rack env keys (`REMOTE_ADDR`, `omniauth.auth`, `rack.session`)
    # are server or middleware state, not anything the client sends.
    RACK_ENV_HEADER_RE = /request\.env\[\s*['"]HTTP_([^'"]+)['"]\s*\]/

    protected def each_rack_env_header(line : String, &)
      return unless line.includes?("request.env")

      source = Noir::RubyCalleeExtractor.strip_comment(line, preserve_strings: true)
      return unless source.includes?("request.env")

      source.scan(RACK_ENV_HEADER_RE) do |m|
        next unless ruby_code_position?(source, m.byte_begin(0))

        # `HTTP_VERSION` is the server's protocol variable, not a header.
        next if m[1] == "VERSION"
        yield m[1].split('_').map(&.capitalize).join('-')
      end
    end

    # Param extractors keep quoted keys intact (`params["id"]`), so matching
    # them against a string-preserving line also sees examples in messages.
    # Check only candidate matches and reject positions inside ordinary Ruby
    # strings. Double-quoted interpolation remains executable:
    # `"#{params[:id]}"` is still a real request read. Takes a byte offset,
    # including when the candidate comes from Regex::MatchData#byte_begin.
    protected def ruby_code_position?(source : String, offset : Int32) : Bool
      return false if offset >= source.bytesize

      quote = 0_u8
      interpolation_quote = 0_u8
      escaped = false
      interpolation_depth = -1
      interpolation_returns_to_percent = false
      interpolation_percent_close = 0_u8
      interpolation_percent_open = 0_u8
      interpolation_percent_depth = 0
      interpolation_percent_interpolates = false
      percent_close = 0_u8
      percent_open = 0_u8
      percent_depth = 0
      percent_interpolates = false
      index = 0

      while index < offset
        byte = source.byte_at(index)
        if percent_close != 0
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif percent_interpolates && byte == '#'.ord && index + 1 < offset && source.byte_at(index + 1) == '{'.ord
            interpolation_returns_to_percent = true
            interpolation_percent_close = percent_close
            interpolation_percent_open = percent_open
            interpolation_percent_depth = percent_depth
            interpolation_percent_interpolates = percent_interpolates
            percent_close = 0_u8
            percent_open = 0_u8
            percent_depth = 0
            percent_interpolates = false
            interpolation_depth = 0
            index += 1
          elsif percent_open != 0 && byte == percent_open
            percent_depth += 1
          elsif byte == percent_close
            if percent_open != 0 && percent_depth > 0
              percent_depth -= 1
            else
              percent_close = 0_u8
              percent_open = 0_u8
              percent_interpolates = false
            end
          end
        elsif quote != 0
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif (quote == '"'.ord || quote == '`'.ord) && interpolation_depth < 0 &&
                byte == '#'.ord && index + 1 < offset &&
                source.byte_at(index + 1) == '{'.ord
            interpolation_quote = quote
            quote = 0_u8
            interpolation_depth = 0
            index += 1
          elsif byte == quote
            quote = 0_u8
          end
        elsif interpolation_depth >= 0
          if byte == '"'.ord || byte == '\''.ord || byte == '`'.ord
            quote = byte
          elsif byte == '{'.ord
            interpolation_depth += 1
          elsif byte == '}'.ord
            if interpolation_depth == 0
              interpolation_depth = -1
              if interpolation_returns_to_percent
                quote = 0_u8
                percent_close = interpolation_percent_close
                percent_open = interpolation_percent_open
                percent_depth = interpolation_percent_depth
                percent_interpolates = interpolation_percent_interpolates
                interpolation_returns_to_percent = false
              else
                quote = interpolation_quote
              end
            else
              interpolation_depth -= 1
            end
          end
        elsif byte == '"'.ord || byte == '\''.ord || byte == '`'.ord
          quote = byte
        elsif byte == '%'.ord && (literal = ruby_percent_literal_at(source, index))
          percent_open, percent_close, percent_interpolates = literal
          percent_depth = 0
          index += 1
          index += 1 if index < offset && source.byte_at(index).in?('q'.ord, 'Q'.ord, 'w'.ord, 'W'.ord, 'i'.ord, 'I'.ord, 'x'.ord, 'r'.ord, 's'.ord)
        end
        index += 1
      end

      quote == 0 && percent_close == 0
    end

    private def ruby_percent_literal_at(source : String, index : Int32) : Tuple(UInt8, UInt8, Bool)?
      cursor = index + 1
      return unless cursor < source.bytesize

      kind = source.byte_at(cursor)
      typed = kind.in?('q'.ord, 'Q'.ord, 'w'.ord, 'W'.ord, 'i'.ord, 'I'.ord, 'x'.ord, 'r'.ord, 's'.ord)
      cursor += 1 if typed
      return unless cursor < source.bytesize

      opening = source.byte_at(cursor)
      opening_char = opening.unsafe_chr
      return if opening_char.ascii_whitespace? || opening_char.alphanumeric? || opening_char == '_'

      closing = case opening
                when '('.ord then ')'.ord
                when '['.ord then ']'.ord
                when '{'.ord then '}'.ord
                when '<'.ord then '>'.ord
                else              opening
                end
      interpolates = !typed || kind.in?('Q'.ord, 'W'.ord, 'I'.ord, 'x'.ord, 'r'.ord)
      {opening.to_u8, closing.to_u8, interpolates}
    end

    # Return the body and closing byte offset of a typed percent literal such
    # as `%r{...}` or `%i[...]`. Paired delimiters nest, escaped delimiters do
    # not close the literal, and delimiters inside a regexp character class
    # are ignored. Regexp lookbehind syntax inside `%r<...>` is not mistaken
    # for a nested angle delimiter. Reusing one balanced reader avoids each
    # Ruby DSL carrying a different (usually non-nesting) percent-literal regex.
    protected def ruby_percent_literal_body(source : String, index : Int32, kind : Char) : Tuple(String, Int32)?
      return if index < 0 || index + 2 >= source.bytesize
      return unless source.byte_at(index) == '%'.ord && source.byte_at(index + 1) == kind.ord

      opening = source.byte_at(index + 2)
      opening_char = opening.unsafe_chr
      return if opening_char.ascii_whitespace? || opening_char.ascii_alphanumeric? || opening_char == '_' || opening_char == '='

      closing = case opening
                when '('.ord then ')'.ord
                when '['.ord then ']'.ord
                when '{'.ord then '}'.ord
                when '<'.ord then '>'.ord
                else              opening
                end
      paired = opening != closing
      depth = 1
      escaped = false
      in_character_class = false
      body_start = index + 3
      cursor = body_start

      while cursor < source.bytesize
        byte = source.byte_at(cursor)
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif kind == 'r' && opening != '['.ord && byte == '['.ord
          in_character_class = true
        elsif in_character_class
          in_character_class = false if byte == ']'.ord
        elsif paired && byte == opening && !ruby_percent_lookbehind_open?(source, cursor, kind, opening)
          depth += 1
        elsif byte == closing
          depth -= 1
          return {source.byte_slice(body_start, cursor - body_start), cursor} if depth == 0
        end
        cursor += 1
      end

      nil
    end

    private def ruby_percent_lookbehind_open?(source : String, index : Int32, kind : Char, opening : UInt8) : Bool
      kind == 'r' && opening == '<'.ord && index > 0 && index + 1 < source.bytesize &&
        source.byte_at(index - 1) == '?'.ord && source.byte_at(index + 1).in?('='.ord, '!'.ord)
    end

    # Check a precompiled matcher against Ruby code, ignoring hits in string
    # literals. Callers that need comment handling should pass comment-stripped
    # source; scanning one line at a time also preserves line-anchored regexes.
    protected def ruby_code_matches?(source : String, matcher : Regex) : Bool
      return false unless content_matches?(source, matcher)

      source.each_line.any? do |line|
        line.scan(matcher).any? { |match| ruby_code_position?(line, match.byte_begin(0)) }
      end
    end

    # Ruby's `"#{expr}"` interpolation in a route literal — e.g.
    # `get "#{PREFIX}/items"` — used to leak the raw `#{PREFIX}`
    # text into the URL. Rewrite it as a `{expr}` placeholder so
    # downstream output formats see a sensible path template AND
    # the path-parameter extractor can register the placeholder
    # name. Same shape as the Python f-string fix.
    protected def normalize_ruby_interpolation(path : String) : String
      path = path.gsub(/\#\{([^}]+)\}/) { |_| "{#{$~[1].strip}}" }
      path.gsub(/\#[@$]([A-Za-z_]\w*)/) { |_| "{#{$~[1]}}" }
    end

    # Locate the directories that host a known framework anchor file
    # (e.g. `config/routes.rb`) anywhere under `base_paths`. Returns the
    # framework root for each match, i.e. the anchor's path with the
    # relative suffix stripped. Lets analyzers stop assuming the framework
    # root is `@base_path` and survive monorepos where it lives in a
    # subdirectory (`App/`, `backend/`, ...).
    protected def discover_framework_roots(anchor : String) : Array(String)
      suffix = anchor.starts_with?("/") ? anchor : "/#{anchor}"
      roots = [] of String
      seen = Set(String).new

      # Framework anchors are rare. Narrow the registered file list by its
      # basename index before checking suffix and scan-root membership; the
      # previous walk inspected every file for each Ruby framework analyzer.
      get_files_by_basename(File.basename(anchor)).each do |file|
        next unless file.ends_with?(suffix)
        next unless base_paths.any? { |base| path_under_root?(file, base) }

        root = file[0, file.size - suffix.size]
        roots << root if seen.add?(root)
      end

      roots
    end

    # String#lines omits line-feed bytes, while source-position helpers use
    # byte offsets into the original buffer. Keep offsets aligned across
    # LF and CRLF input, both of which String#lines removes from each entry.
    protected def ruby_line_offsets(source : String, lines : Array(String)) : Array(Int32)
      offsets = [] of Int32
      offset = 0
      lines.each do |line|
        offsets << offset
        offset += line.bytesize
        if offset < source.bytesize && source.byte_at(offset) == '\r'.ord
          offset += 1
          offset += 1 if offset < source.bytesize && source.byte_at(offset) == '\n'.ord
        elsif offset < source.bytesize && source.byte_at(offset) == '\n'.ord
          offset += 1
        end
      end
      offsets
    end

    # Sinatra and Padrino only emit routes from lines that begin with an HTTP
    # verb. Most Ruby files contain no such line, so check the whole buffer
    # once before allocating line arrays, folding calls or stripping comments.
    # Sinatra also accepts `route :get, ...`; Padrino's parser does not.
    RUBY_HTTP_ROUTE_CANDIDATE_RE    = /(?:\A|\n)[ \t]*(?:get|post|put|delete|patch|head|options)\b/
    RUBY_SINATRA_ROUTE_CANDIDATE_RE = Regex.union(
      RUBY_HTTP_ROUTE_CANDIDATE_RE,
      /(?:\A|\n)[ \t]*route\b/,
    )

    protected def ruby_http_route_candidate?(source : String) : Bool
      content_matches?(source, RUBY_HTTP_ROUTE_CANDIDATE_RE)
    end

    protected def ruby_sinatra_route_candidate?(source : String) : Bool
      content_matches?(source, RUBY_SINATRA_ROUTE_CANDIDATE_RE)
    end

    # Walk Ruby sources (`.rb` / `.ru`) in parallel. Used by analyzers
    # that scan the whole tree (Sinatra, Grape, Roda, WEBrick);
    # Rails/Hanami target specific config files directly. Candidates
    # come from the extension index so monorepo `file_map` entries in
    # other languages never enter the channel. Paths are detector-
    # registered regular files — no per-path `File.exists?` /
    # `File.directory?`.
    #
    # Name-consistent with the other engines' `parallel_file_scan` helpers.
    RUBY_SOURCE_EXTENSIONS = [".rb", ".ru"]

    protected def parallel_file_scan(&block : String -> Nil) : Nil
      scan_files(get_files_by_extensions(RUBY_SOURCE_EXTENSIONS), &block)
    end

    JSON_BODY_ASSIGN_RE     = /(?<![\w.@$])([a-z_]\w*)\s*(\|\|=|=(?![=~>]))/
    JSON_BODY_PARSED_VAR_RE = /(?<![\w.@$])([a-z_]\w*)\b/
    JSON_BODY_RAW_RE        = /\Arequest\.body\.read\b(?:\(\s*\))?/
    JSON_BODY_PARSE_RE      = /(?<![\w.:])(?:::)?JSON\.parse!?\s*(\()\s*(request\.body\.read\b(?:\(\s*\))?|[a-z_]\w*)\s*(?=[,)])/
    JSON_BODY_KEY_RE        = /\A\s*(?:\[\s*(?::(\w+)|['"]([^'"]+)['"])\s*\]|\.(?:fetch|dig)\s*\(\s*(?::(\w+)|['"]([^'"]+)['"])\s*(?=[,)]))/
    JSON_BODY_RHS_END_RE    = /\A\s*(?:\z|[})]|\b(?:end|if|unless)\b)/
    JSON_BODY_STATEMENTS    = Noir::TopLevelSplit::Rules.new

    protected def ruby_json_body_params(line : String, body : RubyJsonBody) : Array(Param)
      params = [] of Param
      return params if body.raw.empty? && body.parsed.empty? && !line.includes?("JSON") && !line.includes?("request.body")

      statements = line.includes?(';') ? Noir::TopLevelSplit.split(line, ';', JSON_BODY_STATEMENTS) : [line]
      statements.each do |statement|
        masked = Noir::RubyCalleeExtractor.strip_comment(statement)
        assignment = JSON_BODY_ASSIGN_RE.match(masked)
        parsed_rhs = false

        # Read existing parsed values before updating an assignment so
        # `data = data["customer"]` still reads the old data object.
        if body.parsed.any? { |var| statement.includes?(var) }
          references = Hash(String, Array(Int32)).new
          statement.scan(JSON_BODY_PARSED_VAR_RE) do |match|
            next unless ruby_code_position?(statement, match.byte_begin(0))

            name = match[1]
            next unless body.parsed.includes?(name)
            (references[name] ||= [] of Int32) << match.end(0)
          end
          body.parsed.each do |var|
            if offsets = references[var]?
              offsets.each { |offset| add_ruby_json_key(params, statement[offset..]) }
            end
          end
        end

        masked.scan(JSON_BODY_PARSE_RE) do |match|
          source = match[2]
          next unless source.starts_with?("request.body.read") || body.raw.includes?(source)
          next unless close = Noir::JvmDelimiter.find_matching_delimiter(masked, match.begin(1), '(', ')')
          add_ruby_json_key(params, statement[(close + 1)..])
          if assignment && match.begin(0) >= assignment.end(0) && masked[assignment.end(0)...match.begin(0)].blank?
            parsed_rhs = masked[(close + 1)..].matches?(JSON_BODY_RHS_END_RE)
          end
        end

        next unless assignment
        name = assignment[1]
        next if assignment[2] == "||=" && (body.raw.includes?(name) || body.parsed.includes?(name))

        rhs = masked[assignment.end(0)..].lstrip
        raw = JSON_BODY_RAW_RE.match(rhs)
        body.raw.delete(name)
        body.parsed.delete(name)
        body.raw << name if raw && rhs[raw.end(0)..].matches?(JSON_BODY_RHS_END_RE)
        body.parsed << name if parsed_rhs
      end
      params
    end

    private def add_ruby_json_key(params : Array(Param), suffix : String)
      if match = JSON_BODY_KEY_RE.match(suffix)
        name = (match[1]? || match[2]? || match[3]? || match[4]?).to_s
        params << Param.new(name, "", "json")
      end
    end

    # The file's text with the parts Ruby never runs blanked out: `=begin` …
    # `=end` block comments, heredoc bodies, and everything after `__END__`.
    # Every line keeps its place (blanked lines become empty), so line
    # numbers and per-line walks are unaffected. Ruby analyzers read sources
    # through this instead of `read_file_content`.
    protected def ruby_source(path : String) : String
      content = read_file_content(path)
      return content unless RubyEngine.non_code_hint?(path, content)

      cached = @@non_code_hints_mutex.synchronize { @@masked_sources[path]? }
      return cached if cached

      masked = RubyEngine.mask_hinted(content)
      @@non_code_hints_mutex.synchronize { @@masked_sources[path] ||= masked }
    end

    EVAL_CALL_RE          = /(?:\b|_)eval\b/
    RUBY_NON_CODE_HINT_RE = /^=begin|^__END__|<<[~-]?["'`]?[A-Za-z_]/m

    # Whether `path` can hold anything `mask_non_code` blanks out, decided
    # once per file for every Ruby analyzer. Each of them (Rails, Grape,
    # Sinatra, the CLI, ActionCable, GraphQL, …) used to run this
    # whole-file regex on every `.rb` file again; on gitlab it was the
    # largest single cost of the analysis phase. The hint cache stays a Bool
    # for every file; only files that need masking retain their masked source,
    # shared by the Ruby analyzers for the duration of the scan.
    @@non_code_hints = Hash(String, Bool).new
    @@masked_sources = Hash(String, String).new
    @@non_code_hints_mutex = Mutex.new

    Noir::ExtractionResultCache.register_clearer do
      @@non_code_hints_mutex.synchronize do
        @@non_code_hints.clear
        @@masked_sources.clear
      end
    end

    def self.non_code_hint?(path : String, content : String) : Bool
      cached = @@non_code_hints_mutex.synchronize { @@non_code_hints[path]? }
      return cached unless cached.nil?
      hint = content.matches?(RUBY_NON_CODE_HINT_RE, options: Noir::TextFile::MATCH_OPTIONS)
      @@non_code_hints_mutex.synchronize { @@non_code_hints[path] = hint }
      hint
    end

    def self.mask_non_code(content : String) : String
      return content unless content.matches?(RUBY_NON_CODE_HINT_RE)
      mask_hinted(content)
    end

    # `mask_non_code` for content already known to match
    # `RUBY_NON_CODE_HINT_RE`.
    def self.mask_hinted(content : String) : String
      lines = content.split('\n')
      index = HeredocTerminators.new(lines)
      in_block_comment = false
      changed = false
      i = 0
      while i < lines.size
        line = lines[i]
        if in_block_comment
          in_block_comment = false if ruby_directive?(line, "=end")
          lines[i] = ""
          changed = true
          i += 1
          next
        end

        if ruby_directive?(line, "=begin")
          in_block_comment = true
          lines[i] = ""
          changed = true
          i += 1
          next
        end

        if line.rstrip == "__END__"
          (i...lines.size).each { |j| lines[j] = "" }
          changed = true
          break
        end

        # A line can open several heredocs (`call(<<~A, <<~B)`); their bodies
        # follow one after another. An opener with no terminator below it was
        # a misread `<<` (a shift, an append), so it masks nothing.
        last = i
        evaluated = nil
        heredoc_openers(line) do |id, indented|
          terminator = index.after(id, last, indented)
          break unless terminator
          # A heredoc handed to `eval`/`class_eval`/`instance_eval`/
          # `module_eval` is Ruby that runs, whatever its id; `<<~RUBY` is
          # the convention for such code even when the eval is elsewhere.
          evaluated = line.matches?(EVAL_CALL_RE) if evaluated.nil?
          unless evaluated || id == "RUBY"
            (last + 1..terminator).each { |j| lines[j] = "" }
            changed = true
          end
          last = terminator
        end
        i = last + 1
      end

      changed ? lines.join('\n') : content
    end

    # `=begin`/`=end` must start the line and be the whole first word.
    private def self.ruby_directive?(line : String, word : String) : Bool
      line.starts_with?(word) && (line.bytesize == word.bytesize || line.byte_at(word.bytesize).unsafe_chr.ascii_whitespace?)
    end

    # Yields each heredoc opened on `line` as (identifier, terminator may be
    # indented). Strings and the trailing comment are skipped, and `<<` only
    # counts at the start of an operand, so `1<<FLAGS` stays a shift.
    private def self.heredoc_openers(line : String, &)
      return unless line.includes?("<<")

      size = line.bytesize
      # Inside a string-like literal: `quote` is the byte that closes it and,
      # for a bracketed `%w( … )`, `open` is the bracket that nests.
      quote = 0_u8
      open = 0_u8
      depth = 0
      j = 0
      while j < size
        byte = line.byte_at(j)
        if quote != 0
          if byte == '\\'.ord
            j += 1
          elsif open != 0 && byte == open
            depth += 1
          elsif byte == quote
            if depth > 0
              depth -= 1
            else
              quote = 0_u8
              open = 0_u8
            end
          end
        elsif byte == '"'.ord || byte == '\''.ord || byte == '`'.ord
          quote = byte
        elsif byte == '%'.ord && operand_start?(line, j) && (delimiter_at = percent_literal_delimiter(line, j))
          # `%w(…)`, `%(…)`, `%r{…}`, `%q[…]`: a string, whatever it holds.
          delimiter = line.byte_at(delimiter_at)
          quote = PERCENT_CLOSERS[delimiter]? || delimiter
          open = quote == delimiter ? 0_u8 : delimiter
          depth = 0
          j = delimiter_at
        elsif byte == '/'.ord && regex_literal_start?(line, j)
          quote = byte
        elsif byte == '#'.ord
          break
        elsif byte == '<'.ord && j + 1 < size && line.byte_at(j + 1) == '<'.ord && operand_start?(line, j)
          k = j + 2
          indented = k < size && (line.byte_at(k) == '~'.ord || line.byte_at(k) == '-'.ord)
          k += 1 if indented
          id = nil
          if k < size && (line.byte_at(k) == '"'.ord || line.byte_at(k) == '\''.ord || line.byte_at(k) == '`'.ord)
            close = line.byte_index(line.byte_at(k), k + 1)
            if close && close > k + 1
              id = line.byte_slice(k + 1, close - k - 1)
              k = close + 1
            end
          elsif k < size && (line.byte_at(k).unsafe_chr.ascii_letter? || line.byte_at(k) == '_'.ord)
            start = k
            while k < size && (line.byte_at(k).unsafe_chr.ascii_alphanumeric? || line.byte_at(k) == '_'.ord)
              k += 1
            end
            id = line.byte_slice(start, k - start)
          end
          if id
            yield id, indented
            j = k
            next
          end
          j += 1
        end
        j += 1
      end
    end

    PERCENT_CLOSERS = {'('.ord.to_u8 => ')'.ord.to_u8, '['.ord.to_u8 => ']'.ord.to_u8,
                       '{'.ord.to_u8 => '}'.ord.to_u8, '<'.ord.to_u8 => '>'.ord.to_u8}

    # `<<` / `%` start a literal only where an operand can begin: at line
    # start or right after whitespace or an opening/operator byte, so
    # `1<<FLAGS` and `a%b` stay operators.
    private def self.operand_start?(line : String, index : Int32) : Bool
      index == 0 || " \t(,=[{|&!".includes?(line.byte_at(index - 1).unsafe_chr)
    end

    # Offset of the delimiter of a `%` literal starting at `index`
    # (`%(`, `%w[`, `%r{`, `%q|` …), or nil when `%` is the modulo operator.
    private def self.percent_literal_delimiter(line : String, index : Int32) : Int32?
      k = index + 1
      return if k >= line.bytesize
      k += 1 if "qQwWiIrsx".includes?(line.byte_at(k).unsafe_chr) && k + 1 < line.bytesize
      char = line.byte_at(k).unsafe_chr
      return if char.ascii_alphanumeric? || char.ascii_whitespace? || char == '=' || char == '_' || line.byte_at(k) >= 0x80
      k
    end

    # A `/` opens a regex literal when the previous non-blank byte cannot end
    # an operand (`x = /re/`, `foo(/re/)`, `s =~ /re/`); after a name or `)`
    # it is division.
    private def self.regex_literal_start?(line : String, index : Int32) : Bool
      k = index - 1
      while k >= 0 && line.byte_at(k).unsafe_chr.ascii_whitespace?
        k -= 1
      end
      k < 0 || "(,=[{|&!~;".includes?(line.byte_at(k).unsafe_chr)
    end

    # Line indices of every possible heredoc terminator, so finding the one
    # that closes an opener is a binary search rather than a forward scan
    # (a file of unterminated `<<X` lines would otherwise be quadratic).
    private class HeredocTerminators
      @indented : Hash(String, Array(Int32))? = nil
      @flush : Hash(String, Array(Int32))? = nil

      def initialize(@lines : Array(String))
      end

      # First line after `from` that closes heredoc `id`: the identifier
      # alone on the line, at column 0 unless the opener was `<<~`/`<<-`.
      def after(id : String, from : Int32, indented : Bool) : Int32?
        build unless @indented
        table = indented ? @indented : @flush
        candidates = table.try(&.[id]?)
        return unless candidates
        pos = candidates.bsearch_index { |line_index| line_index > from }
        pos ? candidates[pos] : nil
      end

      private def build
        indented = Hash(String, Array(Int32)).new
        flush = Hash(String, Array(Int32)).new
        @lines.each_with_index do |line, line_index|
          key = line.strip
          next if key.empty? || key.bytesize > 128
          (indented[key] ||= [] of Int32) << line_index
          (flush[key] ||= [] of Int32) << line_index if line.rstrip == key
        end
        @indented = indented
        @flush = flush
      end
    end

    protected def attach_ruby_callees(endpoint : Endpoint, callees : Array(Noir::RubyCalleeExtractor::Entry))
      Noir::RubyCalleeExtractor.attach_to(endpoint, callees)
    end

    protected def attach_do_block_callees(endpoint : Endpoint, lines : Array(String), index : Int32, path : String)
      if block = extract_ruby_do_block(lines, index)
        body, body_start_line = block
        callees = Noir::RubyCalleeExtractor.callees_for_body(body, path, body_start_line)
        attach_ruby_callees(endpoint, callees)
      end
    end

    protected def extract_ruby_do_block(lines : Array(String), start_index : Int32) : Tuple(String, Int32)?
      return if start_index >= lines.size

      start_line = Noir::RubyCalleeExtractor.strip_comment(lines[start_index]).strip
      match = start_line.match(/\bdo\b(?:\s*\|[^|]*\|)?(.*)$/)
      return unless match

      body_lines = [] of String
      body_start_line = start_index + 2
      depth = 1
      tail = match[1].strip
      tail = tail[1, tail.size - 1].strip if tail.starts_with?(";")

      unless tail.empty?
        body_start_line = start_index + 1
        if m = tail.match(/^(.*?)(?:;\s*)?end\b/)
          return {m[1].strip, body_start_line}
        end

        body_lines << tail
        depth += ruby_do_block_open_delta(tail)
      end

      index = start_index + 1
      while index < lines.size
        raw_body_line = lines[index]
        body_line = Noir::RubyCalleeExtractor.strip_comment(raw_body_line).strip

        if ruby_closes_block?(body_line)
          depth -= 1
          break if depth == 0
          body_lines << raw_body_line
          index += 1
          next
        end

        body_lines << raw_body_line
        depth += ruby_do_block_open_delta(body_line)
        index += 1
      end

      {body_lines.join("\n"), body_start_line}
    end

    protected def ruby_do_block_open_delta(line : String) : Int32
      return 0 if line.empty?
      return 1 if line.match(/\bdo\b/) && !line.match(/\bend\b/)
      return 1 if line.match(/(?:^|=[^=>])\s*(if|unless|case|begin|while|until|for|class|module|def)\b/) && !line.match(/\bend\b/)
      0
    end

    private def ruby_closes_block?(line : String) : Bool
      !!line.match(/^end\b/)
    end
  end
end
