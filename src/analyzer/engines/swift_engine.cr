require "../../models/analyzer"

require "./file_scan_engine"
require "../../miniparsers/swift_callee_extractor"
require "../../minilexers/swift_lexer"
require "../../utils/top_level_split"
require "../../utils/c_comments"

module Analyzer::Swift
  abstract class SwiftEngine < FileScanEngine
    @package_manifest_dirs : Set(String)?
    @package_manifest_dirs_mutex = Mutex.new

    # Maximum number of lines to look ahead for function parameters
    LOOKAHEAD_LIMIT = 20

    FUNCTION_SIGNATURE_PATTERN = /\bfunc\s+([A-Za-z_]\w*)\s*\(/
    HANDLER_TYPE_PATTERN       = /\b(?:class|struct|enum|extension)\s+([A-Za-z_]\w*)/

    SWIFT_ARGUMENTS = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren | Noir::TopLevelSplit::Nest::Bracket |
            Noir::TopLevelSplit::Nest::Brace | Noir::TopLevelSplit::Nest::Angle,
      quotes: "\"",
      escape: Noir::TopLevelSplit::Escape::InQuotes,
      strip: true,
      empties: Noir::TopLevelSplit::Empties::DropTrailing,
      per_kind: true,
      clamp: true,
    )

    # `Tests/...` directory + `*Tests.swift` filename: the rigid Swift
    # Package Manager / XCTest conventions for test sources. The
    # package-benchmark plugin's `Benchmarks/` directory is skipped alike
    # when it sits at the scan base (see `package_benchmark_path?` for the
    # nested-package case).
    #
    # Both take the scan-base-relative path (`Analyzer#base_relative_path`),
    # never the absolute one — SwiftPM's layout is relative to the package,
    # and matching the absolute path made the scan's answer depend on where
    # the package happened to be checked out.
    SWIFTPM_TEST = Noir::FileRole::Convention.new(:test, path: %r{/Tests/|\A/Benchmarks/}, name: /Tests\.swift\z/)

    def self.swift_test_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, SWIFTPM_TEST).test?
    end

    # A `Benchmarks/` directory directly beside a `Package.swift` below the
    # scan base: a nested package's own package-benchmark targets. Build the
    # manifest directory index once because `scan_accepts?` runs concurrently
    # and can be called again by Hummingbird's project-wide pre-pass.
    private def package_benchmark_path?(path : String, relative : String) : Bool
      index = relative.byte_index("/Benchmarks/")
      return false unless index

      package_dir = path.byte_slice(0, path.bytesize - relative.bytesize + index)
      package_manifest_dirs.includes?(package_dir)
    end

    private def package_manifest_dirs : Set(String)
      @package_manifest_dirs_mutex.synchronize do
        @package_manifest_dirs ||= get_files_by_basename("Package.swift").map { |manifest| File.dirname(manifest) }.to_set
      end
    end

    # SwiftPM parks resolved dependency sources under `.build/` (and Xcode
    # under `.swiftpm/`). Scanning them pulls every transitive package's
    # routes into the report — pure noise against the project under test.
    SWIFTPM_DEPENDENCIES = Noir::FileRole::Convention.new(:vendored, path: Regex.union("/.build/", "/.swiftpm/"))

    def self.swift_vendor_path?(relative_path : String) : Bool
      Noir::FileRole.classify(relative_path, SWIFTPM_DEPENDENCIES).vendored?
    end

    # `.swift` sources from the extension index. Subclasses that need a
    # custom scan shape can override `analyze` and call this helper
    # directly. Paths are detector-registered regular files — no per-path
    # `File.exists?` / `File.directory?`.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".swift")
    end

    # Source lines with comments blanked and strings kept, column-aligned
    # with the raw lines. Read argument text from these: a comment inside
    # `router.group(/* x */ "api")` must not swallow the literal.
    protected def swift_code_lines(content : String) : Array(String)
      Noir::SwiftLexer.for(content).code_lines
    end

    # Route-path composition shared by the Vapor and Hummingbird
    # analyzers (which carried byte-identical copies): prefix and path
    # join with exactly one `/`, a bare or root side yields the other
    # side normalized, and repeated slashes collapse.
    protected def normalized_route_join(prefix : String, path : String) : String
      return normalize_path(path) if prefix.empty? || prefix == "/"
      return normalize_path(prefix) if path.empty? || path == "/"

      "#{normalize_path(prefix).rstrip("/")}/#{path.lstrip("/")}"
    end

    protected def normalize_path(path : String) : String
      Noir::URLPath.normalize(path, collapse: true)
    end

    # Split an argument list without treating commas in Swift strings,
    # comments, nested expressions or generic arguments as route separators.
    # The lexer preserves character positions, so spans found in its masked
    # view map directly back to the original source.
    protected def swift_top_level_arguments(source : String) : Array(String)
      masked = Noir::SwiftLexer.for(source).masked_source
      spans = Noir::TopLevelSplit.split_spans(masked, ',', SWIFT_ARGUMENTS)
      chars = source.chars
      spans.map do |masked_part, start|
        chars[start, masked_part.size].join
      end
    end

    protected def scan_accepts?(path : String) : Bool
      # Swift Package Manager convention parks tests under
      # `Tests/<TargetName>Tests/`. Real route handlers never
      # live there, but vapor's own repo accounts for ~58
      # phantom endpoints from `Tests/VaporTests/*Tests.swift`
      # files that register routes against an inline test app.
      # XCTest-style `*Tests.swift` filenames carry the same
      # signal — pick them both up.
      relative = base_relative_path(path)
      Noir::FileRole.classify(relative, SWIFTPM_TEST, SWIFTPM_DEPENDENCIES).production? && !package_benchmark_path?(path, relative)
    end

    # Extract path parameters from the route pattern (e.g., :id, :userID)
    def extract_path_params(route : String, endpoint : Endpoint)
      Noir::URLPath.add_params(endpoint, route, Noir::URLPath::COLON_WORD)
    end

    # Params read inside a route's trailing closure. `route_index` is the
    # route line itself, so the closure's own `{` is counted and the scan
    # ends where that closure closes (on the route line for a one-liner).
    # Braces are counted on `code_lines` (`strip_code_lines(lines)`, built
    # once per file: stripping here per route was O(line) per route).
    def extract_function_params(lines : Array(String), code_lines : Array(String), route_index : Int32, endpoint : Endpoint)
      brace_count = 0
      seen_opening_brace = false

      existing_path_params = Set(String).new
      endpoint.params.each do |p|
        existing_path_params.add(p.name) if p.param_type == "path"
      end

      # Stop at the matched closure's closing brace or at the next route /
      # function boundary. A fixed line cap silently lost params from longer
      # handlers and is unnecessary once these structural stops are used.
      (route_index...lines.size).each do |i|
        line = lines[i]
        code = code_lines[i]

        # Outside the closure a `func` or another route starts unrelated
        # code; inside it, `req.parameters.get(` is a param read.
        if i > route_index && brace_count <= 0
          break if code.matches?(FUNCTION_SIGNATURE_PATTERN) || route_definition?(code)
        end

        brace_count += code.count('{')
        seen_opening_brace = true if brace_count > 0
        brace_count -= code.count('}')

        extract_params_from_line(line, code, endpoint, existing_path_params)

        break if seen_opening_brace && brace_count <= 0
      end
    end

    # Keep matches anchored to executable Swift code while parameter keys are
    # read from the original line. The lexer keeps both views column-aligned.
    protected def swift_call_in_code?(line : String,
                                      masked_line : String,
                                      match : Regex::MatchData,
                                      receiver : String) : Bool
      start = match.begin(0) || 0
      finish = start + receiver.size
      line[start...finish] == masked_line[start...finish]
    end

    private def call_arguments(line : String, args_start : Int32, masked_line : String? = nil) : Tuple(String, Int32)?
      # `chars` avoids per-index `String#[]`: on non-ASCII lines each direct
      # `line[index]` re-walks from byte 0 to locate the char offset, making
      # this scan O(n^2). Materializing the char array once keeps indexed
      # access O(1) and the whole scan O(n); the single closing slice below
      # (`line[args_start...index]`) is unchanged and still O(n) once.
      subject = masked_line || line
      chars = subject.chars
      depth = 1
      in_string = false
      escaped = false
      quote = '"'
      index = args_start

      while index < chars.size
        char = chars[index]

        if in_string
          if escaped
            escaped = false
          elsif char == '\\'
            escaped = true
          elsif char == quote
            in_string = false
          end
        elsif char == '"' || char == '\''
          in_string = true
          quote = char
        elsif char == '('
          depth += 1
        elsif char == ')'
          depth -= 1
          if depth == 0
            return {line[args_start...index], index}
          end
        end

        index += 1
      end

      nil
    end

    private def prefix_for_receiver(receiver : String, prefix_by_receiver : Hash(String, String)) : String
      receiver.split('.').reverse_each do |part|
        if prefix = prefix_by_receiver[part]?
          return prefix
        end
      end

      ""
    end

    private def named_handler_bodies(lines : Array(String), masked_lines : Array(String)? = nil) : Hash(String, Tuple(String, Int32))
      bodies = {} of String => Tuple(String, Int32)
      mlines = masked_lines || strip_code_lines(lines, keep_strings: false)
      type_scopes = [] of Tuple(String, Int32)
      brace_depth = 0
      pending_type : String? = nil

      lines.each_with_index do |_, index|
        stripped = mlines[index]
        while !type_scopes.empty? && brace_depth < type_scopes.last[1]
          type_scopes.pop
        end

        type_match = stripped.match(HANDLER_TYPE_PATTERN)
        function_match = stripped.match(FUNCTION_SIGNATURE_PATTERN)
        if function_match
          handler_name = function_match[1]
          scope_names = type_scopes.map(&.[0])
          if type_match && (type_open = stripped.index('{')) &&
             (function_start = function_match.begin(0)) && type_open < function_start
            scope_names << type_match[1]
          end

          keys = [handler_name]
          qualified_name = (scope_names + [handler_name]).join('.')
          keys << qualified_name unless qualified_name == handler_name

          if keys.any? { |key| !bodies.has_key?(key) }
            body = if opening = stripped.index('{')
                     body_after_opening_brace(lines, mlines, index, opening)
                   elsif location = next_opening_brace(lines, mlines, index + 1)
                     opening_index, opening_brace = location
                     body_after_opening_brace(lines, mlines, opening_index, opening_brace)
                   end
            if body
              keys.each { |key| bodies[key] ||= body }
            end
          end
        end

        depth_before = brace_depth
        brace_depth += stripped.count('{') - stripped.count('}')
        if type_match
          if stripped.includes?("{")
            type_scopes << {type_match[1], brace_depth} if brace_depth > depth_before
          else
            pending_type = type_match[1]
          end
        elsif pending = pending_type
          if stripped.includes?("{")
            type_scopes << {pending, brace_depth} if brace_depth > depth_before
            pending_type = nil
          end
        end
      end

      bodies
    end

    protected def swift_handler_body(handler_name : String,
                                     handler_bodies : Hash(String, Tuple(String, Int32))) : Tuple(String, Int32)?
      handler_bodies[handler_name]? || handler_bodies[handler_name.split('.').last]?
    end

    private def next_opening_brace(lines : Array(String),
                                   mlines : Array(String),
                                   start_index : Int32) : Tuple(Int32, Int32)?
      (start_index...[start_index + LOOKAHEAD_LIMIT, lines.size].min).each do |index|
        stripped = mlines[index]
        if opening = stripped.index('{')
          return {index, opening}
        end

        break if stripped.match(FUNCTION_SIGNATURE_PATTERN)
      end

      nil
    end

    private def body_after_opening_brace(lines : Array(String), opening_index : Int32, opening_brace : Int32) : Tuple(String, Int32)
      mlines = strip_code_lines(lines, keep_strings: false)
      body_after_opening_brace(lines, mlines, opening_index, opening_brace)
    end

    private def body_after_opening_brace(lines : Array(String), mlines : Array(String), opening_index : Int32, opening_brace : Int32) : Tuple(String, Int32)
      route_line = lines[opening_index]
      first_fragment = route_line[(opening_brace + 1)..]? || ""
      first_masked = mlines[opening_index][(opening_brace + 1)..]? || ""
      body_lines = [] of String
      brace_count = 1 + first_masked.count('{') - first_masked.count('}')

      if brace_count <= 0
        closing_brace = first_masked.rindex('}')
        first_fragment = first_fragment[0...closing_brace] if closing_brace
        return {first_fragment, opening_index + 1}
      end

      body_lines << first_fragment
      index = opening_index + 1

      while index < lines.size && brace_count > 0
        line = lines[index]
        stripped = mlines[index]
        next_brace_count = brace_count + stripped.count('{') - stripped.count('}')

        if next_brace_count <= 0
          if stripped.strip != "}"
            closing_brace = stripped.rindex('}')
            body_lines << (closing_brace ? line[0...closing_brace] : line)
          end
          break
        end

        body_lines << line
        brace_count = next_brace_count
        index += 1
      end

      {body_lines.join("\n"), opening_index + 1}
    end

    # `lines` with comments and string contents masked via SwiftLexer.
    # `keep_strings` keeps string literals intact via `SwiftLexer#code_lines`.
    protected def strip_code_lines(lines : Array(String), keep_strings : Bool = false) : Array(String)
      strip_code_lines(lines.join('\n'), keep_strings)
    end

    protected def strip_code_lines(content : String, keep_strings : Bool = false) : Array(String)
      lexer = Noir::SwiftLexer.for(content)
      keep_strings ? lexer.code_lines : lexer.masked_lines
    end
  end
end
