require "./file_role"
require "./tagger"
require "./endpoint"
require "./code_locator"
require "./file_helper"
require "../utils/text_file"
require "../utils/media_filter"
require "../utils/path_scope"
require "../utils/c_comments"
require "../miniparsers/import_graph"

struct SourceContext
  property path : String
  property line : Int32?
  property full_content : String

  # The file as lines. Every consumer of `read_source_context` immediately
  # splits `full_content` to walk backwards from the endpoint's line, and a
  # controller declares many handlers — so splitting per endpoint re-did the
  # same work once per endpoint per tagger. `read_source_context` passes the
  # tagger's cached (shared, read-only) array instead.
  getter lines : Array(String)

  def initialize(@path : String, @line : Int32?, @full_content : String, lines : Array(String)? = nil)
    @lines = lines || @full_content.split("\n")
  end
end

class FrameworkTagger < Tagger
  include Noir::FileRole::Scoped
  include FileHelper

  @base_path : String
  @base_paths : Array(String)
  @file_cache : Hash(String, String)
  @lines_cache : Hash(String, Array(String))
  @c_code_lines_cache = Hash(String, Array(String)).new
  @project_roots = Hash({String, String}, String?).new

  def initialize(options : Hash(String, YAML::Any))
    super
    @base_paths = resolve_base_paths(options)
    @base_path = @base_paths.first
    @file_cache = Hash(String, String).new
    @lines_cache = Hash(String, Array(String)).new
  end

  # `base` is built as a flat Array(YAML::Any) and `-b PATH` / positional
  # args are repeatable (`noir scan ./a ./b`), so every other consumer
  # reads ALL of them. Collapsing to the first path made framework-tagger
  # pre-scans miss auth config/middleware living under any later base —
  # a silent false negative for multi-root scans. Resolve every base path
  # (and keep `@base_path` as the first for callers that still want one).
  #
  # An empty/nil `base` falls back to `[""]`: `get_files_by_prefix_and_extension`
  # treats `""` as "match every path", preserving the prior no-filter
  # behaviour. Bare-String `base` (used by specs) is handled too.
  private def resolve_base_paths(options : Hash(String, YAML::Any)) : Array(String)
    raw = options["base"]?
    return [""] if raw.nil?

    if arr = raw.as_a?
      paths = arr.map(&.to_s).reject(&.empty?)
      paths.empty? ? [""] : paths
    else
      [raw.to_s]
    end
  end

  # Convention filters ("is this a test file?", "is this vendored?") must
  # match on this, never on the absolute path — see
  # `Noir::PathScope.base_relative`.
  def base_relative_path(path : String) : String
    Noir::PathScope.base_relative(path, @base_paths)
  end

  # Collect files with the given extension across every configured base
  # path, so a multi-root scan sees auth config under all of them.
  def collect_files_by_extension(extension : String) : Array(String)
    files = [] of String
    @base_paths.each do |base|
      files.concat(get_files_by_prefix_and_extension(base, extension))
    end
    files.uniq!
    files
  end

  # Directory of the nearest project manifest (`*.csproj`, `package.json`)
  # holding `path`, walking up no further than the scan base; nil when there
  # is none. App-wide auth switches (an ASP.NET `FallbackPolicy`, a Nest
  # `APP_GUARD`) belong to one app: scoping them by this root keeps one app
  # of a monorepo from tagging its siblings.
  def nearest_project_root(path : String, manifest : Regex) : String?
    dir = Noir::PathScope.expand(File.dirname(path))
    key = {dir, manifest.source}
    return @project_roots[key] if @project_roots.has_key?(key)

    bases = @base_paths.map { |base| Noir::PathScope.normalize_root(base) }
    root = nil
    current = dir
    loop do
      locator = CodeLocator.instance
      names = if locator.scan_files_active?
                locator.source_files_in(current).map { |file| File.basename(file) }
              else
                Dir.children(current) rescue [] of String
              end
      if names.any?(&.matches?(manifest))
        root = current
        break
      end
      parent = File.dirname(current)
      break if bases.includes?(current) || parent == current
      current = parent
    end
    @project_roots[key] = root
  end

  def self.target_techs : Array(String)
    [] of String
  end

  # What each import in Python file `path` binds, `{declaring file, original
  # name}`. An absolute import anchors at the package root, which the tagger
  # does not know, so each ancestor directory inside the scan base is tried
  # and the nearest one that resolves a name wins.
  @python_imports = Hash(String, Hash(String, Tuple(String, String))).new

  def python_imported_symbols(path : String) : Hash(String, Tuple(String, String))
    @python_imports[path] ||= python_symbols_in(path, read_file(path) || "")
  end

  private def python_symbols_in(path : String, content : String) : Hash(String, Tuple(String, String))
    symbols = Hash(String, Tuple(String, String)).new
    dir = File.dirname(path)
    # `under_root?`, not `starts_with?`: `-b ./app` reports paths as `app/...`.
    while @base_paths.any? { |base| Noir::PathScope.under_root?(dir, base) }
      Noir::ImportGraph::Python.find_imported_symbols(dir, path, content).each do |local, target|
        symbols[local] ||= target
      end
      parent = File.dirname(dir)
      break if parent == dir
      dir = parent
    end
    symbols
  end

  PYTHON_STAR_IMPORT = /^from\s+([\w.]+)\s+import\s+\*/m
  @python_definitions = Hash({String, String}, {String, String}?).new

  # `{file, name}` of the top-level `class` / `def` / assignment that `name`,
  # as used in Python file `path`, refers to: `path` itself, else the module
  # it is imported from, following package re-exports (`from .mod import
  # name`, `from .mod import *` in an `__init__.py`). Nil when no definition
  # is found within a few hops or `name` binds a module.
  def python_definition_site(path : String, name : String, depth : Int32 = 0) : {String, String}?
    key = {path, name}
    return @python_definitions[key] if @python_definitions.has_key?(key)
    return if depth > 6
    content = read_file(path) || return
    escaped = Regex.escape(name)
    site = if content.matches?(/^(?:class|(?:async\s+)?def)\s+#{escaped}\b|^#{escaped}\s*(?::[^=\n]+)?=/m)
             {path, name}
           elsif target = python_imported_symbols(path)[name]?
             python_definition_site(target[0], target[1], depth + 1) unless target[1].empty? || target[0] == path
           else
             star = nil
             content.scan(PYTHON_STAR_IMPORT) do |m|
               next if star
               if (target = python_symbols_in(path, "from #{m[1]} import #{name}")[name]?) && !target[1].empty? && target[0] != path
                 star = python_definition_site(target[0], target[1], depth + 1)
               end
             end
             star
           end
    @python_definitions[key] = site
  end

  # The handler source behind each of `endpoint`'s code paths. A path to a
  # specification document (an `openapi.json` the endpoint was merged with)
  # is skipped: it is never handler source, and the taggers' backward walks
  # found no `class`/`def` boundary in it, so each endpoint walked the whole
  # document, making `-T` cost endpoints x spec lines.
  def read_source_context(endpoint : Endpoint) : Array(SourceContext)
    results = [] of SourceContext

    endpoint.details.code_paths.each do |path_info|
      next if MediaFilter.spec_document?(path_info.path)
      content = read_file(path_info.path)
      next if content.nil?

      results << SourceContext.new(
        path: path_info.path,
        line: path_info.line,
        full_content: content,
        lines: read_file_lines(path_info.path)
      )
    end

    results
  end

  def read_file(path : String) : String?
    if cached = @file_cache[path]?
      return cached
    end

    content = CodeLocator.instance.read_source(path) || return
    @file_cache[path] = content
    content
  rescue ex
    @logger.debug "FrameworkTagger: Failed to read file #{path}: #{ex.message}"
    nil
  end

  # `read_file` split on newlines, cached alongside it.
  #
  # Taggers walk backwards from an endpoint's line looking for decorators,
  # middleware and guard blocks, so they need the file as lines. They ask
  # once per endpoint (really once per code path per endpoint), which meant
  # re-splitting the same controller for every action it defines: on a
  # Rails app that was the single most expensive thing the `-T` pass did.
  #
  # The returned array is shared, so treat it as read-only.
  def read_file_lines(path : String) : Array(String)?
    if cached = @lines_cache[path]?
      return cached
    end

    content = read_file(path)
    return if content.nil?

    lines = content.split("\n")
    @lines_cache[path] = lines
    lines
  end

  protected def c_code_lines(path : String, content : String) : Array(String)
    @c_code_lines_cache[path] ||= Noir::CComments.strip(content, raw_quotes: path.ends_with?(".kt") ? "`" : "").split('\n')
  end

  # For each index of `items`, the closest index at or before it whose item
  # satisfies the block (-1 if none), built once per file and kept in
  # `cache` under `path`. For the "find the enclosing declaration" walks
  # that otherwise rescan from every endpoint back to the class line —
  # O(N²) for a class with N handlers. The caller owns `cache`, one per
  # predicate, since a hit does not run the block.
  def nearest_match_above(cache : Hash(String, Array(Int32)), path : String, items : Array(T), & : T -> Bool) : Array(Int32) forall T
    cache[path] ||= begin
      last = -1
      items.map_with_index do |item, idx|
        last = idx if yield item
        last
      end
    end
  end

  # The annotation lines stacked *below* the route marker at `route_idx`,
  # down to the declaration they decorate. An endpoint's line is its route
  # marker (`@GetMapping`, `@app.route`, `#[Route]`, `@Get()`), and auth
  # markers sit on either side of it — `@GetMapping` then `@PreAuthorize` is
  # as common as the reverse — so a walk that only goes up misses half of
  # them. `marker` is what starts an annotation line (`"@"`, `"#["`); a line
  # inside an annotation's still-open brackets belongs to it, comment lines
  # are skipped, and anything else — the declaration, a blank line — ends
  # the stack.
  def annotation_lines_below(lines : Array(String), route_idx : Int32, marker : String, limit : Int32 = 15,
                             *, code_lines : Array(String) = lines) : Array(String)
    below = [] of String
    return below unless 0 <= route_idx < lines.size
    # Below a method declaration is its body, not more annotations.
    return below unless code_lines[route_idx].strip.starts_with?(marker)

    depth, declared = scan_annotations(code_lines[route_idx], marker)
    # `@GetMapping("/x") fun x() = ...` declares the handler on the route
    # line itself, so the annotations below it belong to the next handler.
    return below if declared

    idx = route_idx + 1
    last = {route_idx + limit, lines.size - 1}.min
    while idx <= last
      current = code_lines[idx].strip
      if depth > 0
        below << current
        depth += bracket_balance(current)
      elsif current.starts_with?(marker)
        below << current
        depth, declared = scan_annotations(current, marker)
        break if declared
      else
        original = lines[idx].strip
        masked_comment = current.empty? && !original.empty?
        break unless masked_comment || annotation_comment?(original)
      end
      idx += 1
    end
    below
  end

  # Reads the annotations a line opens with. Returns the bracket depth still
  # open at the end of the line (a multi-line annotation), and whether code
  # other than annotations and a comment follows them — a declaration
  # sharing the line.
  private def scan_annotations(line : String, marker : String) : {Int32, Bool}
    chars = line.chars
    i = 0
    loop do
      while i < chars.size && chars[i].whitespace?
        i += 1
      end
      break unless marker_at?(chars, i, marker)
      i += marker.size
      depth = 0
      if marker == "#["
        depth = 1
      else
        while i < chars.size && (chars[i].alphanumeric? || chars[i].in?('_', '.', ':'))
          i += 1
        end
        if i < chars.size && chars[i] == '('
          depth = 1
          i += 1
        end
      end
      while depth > 0 && i < chars.size
        char = chars[i]
        if char.in?('"', '\'')
          i = skip_quoted(chars, i)
          next
        end
        depth += 1 if char.in?('(', '[')
        depth -= 1 if char.in?(')', ']')
        i += 1
      end
      return {depth, false} if depth > 0
    end
    rest = chars[i..].join.strip
    {0, !(rest.empty? || annotation_comment?(rest))}
  end

  private def marker_at?(chars : Array(Char), i : Int32, marker : String) : Bool
    return false if i + marker.size > chars.size
    marker.chars.each_with_index.all? { |char, offset| chars[i + offset] == char }
  end

  # Index just past the string literal opening at `start`.
  private def skip_quoted(chars : Array(Char), start : Int32) : Int32
    quote = chars[start]
    i = start + 1
    while i < chars.size
      return i + 1 if chars[i] == quote
      i += chars[i] == '\\' ? 2 : 1
    end
    i
  end

  # Opening minus closing brackets outside string literals.
  private def bracket_balance(line : String) : Int32
    chars = line.chars
    balance = 0
    i = 0
    while i < chars.size
      char = chars[i]
      if char.in?('"', '\'')
        i = skip_quoted(chars, i)
        next
      end
      balance += 1 if char.in?('(', '[')
      balance -= 1 if char.in?(')', ']')
      i += 1
    end
    balance
  end

  private def annotation_comment?(line : String) : Bool
    line.starts_with?("//") || (line.starts_with?('#') && !line.starts_with?("#["))
  end

  # Find an annotation (`@PreAuthorize`, `@CrossOrigin`, `@Validated`, …) that
  # decorates the *class* declaration: it must be immediately followed —
  # skipping other annotations and blank lines — by a `class` line. Returns the
  # annotation line text.
  #
  # Shared by the JVM taggers: a class-level annotation applies to every
  # handler the class declares, and the per-endpoint backward walks stop at the
  # `public`/`class` boundary, so they can never see it on their own.
  #
  # The answer is a property of the file, not of the endpoint, but every
  # endpoint in a controller asks it — so memoize per (file, annotation) rather
  # than re-scanning the controller once per handler per annotation.
  @class_annotation_cache = Hash(Tuple(String, String), String?).new

  def class_level_annotation(path : String, lines : Array(String), annotation_name : String) : String?
    key = {path, annotation_name}
    if @class_annotation_cache.has_key?(key)
      return @class_annotation_cache[key]
    end
    @class_annotation_cache[key] = scan_class_level_annotation(lines, annotation_name)
  end

  private def scan_class_level_annotation(lines : Array(String), annotation_name : String) : String?
    lines.each_with_index do |raw, i|
      stripped = raw.strip
      next unless stripped.starts_with?(annotation_name)
      paren_depth = stripped.count('(') - stripped.count(')')
      j = i + 1
      while j < lines.size
        nxt = lines[j].strip
        if nxt.empty? || nxt.starts_with?("//") || nxt.starts_with?("/*") || nxt.starts_with?("*")
          j += 1
          next
        end
        if paren_depth > 0
          paren_depth += nxt.count('(') - nxt.count(')')
          j += 1
          next
        end
        if nxt.starts_with?("@")
          paren_depth = nxt.count('(') - nxt.count(')')
          j += 1
          next
        end
        return stripped if nxt.matches?(/(?:^|\s)class\s+\w/)
        break
      end
    end
    nil
  end

  STRING_LITERAL = /"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.)*'|`(?:[^`\\]|\\.)*`/

  # `text` as code alone: C-style comments blanked and every string literal
  # emptied to `""`. Auth markers are identifiers, so matching them against
  # raw route text read a path (`'/oauth/authorize'`) or a `// TODO add
  # requireAuth` note as middleware.
  def code_only(text : String) : String
    Noir::CComments.strip(text, quotes: %("'`)).gsub(STRING_LITERAL, %(""))
  end

  # Static-asset file extensions. A route ending in one of these serves a
  # static file off the web server, not a guarded API route.
  STATIC_ASSET_EXTENSIONS = %w[
    .html .htm .js .mjs .cjs .css .map .ico .png .jpg .jpeg .gif .svg .webp
    .avif .bmp .woff .woff2 .ttf .otf .eot .wasm
  ]

  # Well-known public files served at the web root.
  STATIC_PUBLIC_FILES = Set{
    "favicon.ico", "robots.txt", "manifest.json", "asset-manifest.json",
    "sitemap.xml", "service-worker.js", "sw.js", "browserconfig.xml",
  }

  # A static-file / SPA-shell route, recognized conservatively: the SPA
  # root, a catch-all wildcard mount (`/static/*filepath`, `/*any`), a
  # well-known public file, or a static-asset extension. Taggers use this to
  # exempt such routes from broad root/global middleware scopes, where the
  # signal is noise (or a false positive for assets registered outside the
  # middleware chain) rather than a meaningful per-endpoint review target.
  def static_asset_route?(url : String) : Bool
    path = url.split("?", 2)[0].split("#", 2)[0].downcase
    return true if path == "/" || path.empty?

    segments = path.split("/").reject(&.empty?)
    # Catch-all wildcard — the shape of a static-file server / SPA fallback
    # (`r.Static`, `r.StaticFS`, a NoRoute SPA handler), not a REST route.
    return true if segments.any?(&.starts_with?("*"))

    last = segments[-1]? || ""
    return true if STATIC_PUBLIC_FILES.includes?(last)
    STATIC_ASSET_EXTENSIONS.any? { |ext| last.ends_with?(ext) }
  end
end
