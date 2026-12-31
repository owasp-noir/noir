require "../../models/analyzer"
require "../../models/skipped_files"
require "./file_scan_engine"
require "../../miniparsers/crystal_callee_extractor"
require "../../miniparsers/crystal_source_index"
require "../../miniparsers/crystal_request_extractor"
require "../../miniparsers/crystal_definition_index"
require "../../utils/top_level_split"

module Analyzer::Crystal
  abstract class CrystalEngine < FileScanEngine
    # The shard that identifies this analyzer's framework. An analyzer that
    # declares one is only shown files inside a project whose `shard.yml`
    # depends on it. Without that, every Crystal analyzer sees every `.cr`
    # file in the scan — and `get "/path"` is the same line in Kemal, Grip
    # and Amber, so in a repo holding two of them each read the other's
    # routes. Default is empty, meaning no gate.
    protected def shard_dependencies : Array(String)
      [] of String
    end

    # Directories holding a `shard.yml` that depends on one of
    # `shard_dependencies`. Empty when the analyzer declares none, and also
    # empty when the scan has no matching manifest at all — in which case
    # `path_under_shard_roots?` waves everything through, so a source tree
    # checked out without its manifest keeps working exactly as before.
    private def shard_roots : Array(String)
      @shard_roots ||= compute_shard_roots
    end

    @shard_roots : Array(String)?
    @crystal_manifest_roots = [] of String

    private def compute_shard_roots : Array(String)
      dependencies = shard_dependencies
      return [] of String if dependencies.empty?

      roots = [] of String
      get_files_by_basename("shard.yml").each do |file|
        root = Noir::PathScope.normalize_root(File.dirname(file))
        @crystal_manifest_roots << root unless @crystal_manifest_roots.includes?(root)
        begin
          manifest = YAML.parse(read_file_content(file)).as_h?
          next unless manifest
          matched = %w[dependencies development_dependencies].any? do |section|
            entries = manifest[YAML::Any.new(section)]?.try(&.as_h?)
            entries && dependencies.any? { |name| entries.has_key?(YAML::Any.new(name)) }
          end
          next unless matched
          roots << root unless roots.includes?(root)
        rescue
          next
        end
      end
      roots
    end

    @crystal_project_keys = {} of String => String
    @crystal_project_key_lock = Mutex.new

    protected def crystal_project_key_for(path : String) : String
      @crystal_project_key_lock.synchronize do
        @crystal_project_keys[path] ||= begin
          expanded = Noir::PathScope.expand(path)
          best = nil.as(String?)
          shard_roots.each do |root|
            if Noir::PathScope.under_normalized_root?(expanded, root) && (!best || root.bytesize > best.bytesize)
              best = root
            end
          end
          best || configured_base_for(path)
        end
      end
    end

    private def path_under_shard_roots?(path : String, roots : Array(String)) : Bool
      return true if roots.empty?

      expanded = Noir::PathScope.expand(path)
      nearest = nearest_crystal_manifest_root(expanded)
      nearest ? roots.includes?(nearest) : false
    end

    private def nearest_crystal_manifest_root(expanded : String) : String?
      best = nil.as(String?)
      @crystal_manifest_roots.each do |root|
        if Noir::PathScope.under_normalized_root?(expanded, root) && (!best || root.bytesize > best.bytesize)
          best = root
        end
      end
      best
    end

    # `.cr` sources from the extension index; `lib/` exclusion (shards
    # puts dependencies there) and the spec filter live in
    # `scan_accepts?`.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".cr")
    end

    protected def scan_accepts?(path : String) : Bool
      return false if crystal_dependency_path?(path)
      return false unless path_under_shard_roots?(path, shard_roots)
      # Crystal's standard test directory is `spec/`, and test
      # files always end in `_spec.cr`. Crystal framework repos
      # (lucky, marten, amber, kemal) park hundreds of route
      # declarations there to exercise the framework. Production
      # code never adopts either convention. The `spec/` dir
      # is checked relative to the project root so nested
      # fixtures under noir's own `spec/functional_test/...`
      # tree don't accidentally trip the filter.
      !crystal_spec_path?(path)
    end

    # `*_spec.cr` is Crystal's official spec filename — unambiguous
    # at any depth. The `spec/` directory is only treated as test
    # when it sits at the project root (or the immediate child of
    # one of the configured `base_paths`); inside our fixture tree
    # the framework apps themselves live under a `spec/` ancestor.
    private def crystal_spec_path?(path : String) : Bool
      return true if File.basename(path).ends_with?("_spec.cr")
      expanded_path = Noir::PathScope.expand(path)
      if root = nearest_crystal_manifest_root(expanded_path)
        relative = expanded_path.byte_slice(root.bytesize).lchop('/')
        return true if relative.starts_with?("spec/")
      end

      base_paths.any? do |root|
        next false unless expanded_under_root?(expanded_path, root)

        expanded_root = expanded_root_for(root)
        expanded_root = expanded_root.rstrip('/') unless expanded_root == "/"
        relative = expanded_path[expanded_root.size..]?.try(&.lchop('/')) || ""
        relative.starts_with?("spec/")
      end
    end

    # Shards installs dependencies under a `lib/` directory; skip them.
    # Match the `lib/` path SEGMENT, not the bare substring "lib", so
    # application directories like `library/`, `glib/`, or a project
    # literally named `amber-library` aren't silently dropped (that bug
    # made a real Amber app surface 0 routes — only public files).
    #
    # Scan-base-relative, never absolute: `lib` is common enough as a
    # directory name that matching the absolute path let an ancestor of
    # the checkout (`/usr/lib/...`, `~/lib/work/...`) suppress every
    # source file in the project.
    protected def crystal_dependency_path?(path : String) : Bool
      base_relative_path(path).includes?("/lib/")
    end

    # Crystal `"…"` strings interpolate `#{expr}`. The Kemal/Lucky/
    # Amber/Marten/Grip route extractors capture the literal
    # characters between quotes, so `get "/api/#{VERSION}/items"`
    # came out as `/api/#{VERSION}/items` with the `#{VERSION}`
    # leaking into the URL. Rewrite it as `{name}` so the path-
    # parameter extractor picks it up and the URL template reads
    # cleanly. Mirrors the Python f-string, Ruby `#{}`, and PHP
    # `$var` fixes earlier this pass.
    #
    # Most route literals have no interpolation; skip the PCRE2
    # gsub when the `#\{` marker is absent.
    INTERPOLATION_RE = /\#\{([^}]+)\}/

    protected def normalize_crystal_interpolation(path : String) : String
      return path unless path.includes?("\#{")
      path.gsub(INTERPOLATION_RE) { |_| "{#{$~[1].strip}}" }
    end

    # Simple absolute route constants are common in Kemal apps (`PATH =
    # "/users"; get PATH do … end`). Keep ambiguous reassignments out of the
    # map so a same-named constant from another class cannot redirect a route.
    CRYSTAL_PATH_CONSTANT_RE  = /^\s*([A-Z][A-Z0-9_]*)\s*=\s*["']([^"']*)["']\s*$/
    CRYSTAL_ROUTE_CONSTANT_RE = /(?:^|[^.\w])(get|post|put|patch|delete|options|head|ws|query|trace)\s*(?:\(\s*)?([A-Z][A-Z0-9_]*)\b/

    protected def crystal_path_constants(lines : Array(String)) : Hash(String, String)
      constants = {} of String => String?
      lines.each do |line|
        content = line.lstrip
        next if content.empty? || !content[0].in?('A'..'Z') || !content.includes?('=')
        stripped = Noir::CrystalCalleeExtractor.strip_comment(line)
        next unless match = stripped.match(CONSTANT_ASSIGN_RE)
        name = match[1]
        assignment = Noir::CrystalSourceIndex.literal_assignment(stripped)
        constants[name] = constants.has_key?(name) ? nil : assignment.try(&.[1])
      end
      constants.compact_map { |name, value| value ? {name, value} : nil }.to_h
    end

    protected def expand_crystal_route_constant(line : String, constants : Hash(String, String)) : String
      return line if constants.empty?
      match = line.match(CRYSTAL_ROUTE_CONSTANT_RE)
      return line unless match && crystal_code_position?(line, match.byte_begin(1))
      path = constants[match[2]]?
      return line unless path

      "#{line[0...match.begin(2)]}#{path.inspect}#{line[match.end(2)..]}"
    end

    # `<collection>.each do |a|` / `do |key, value|`, where the collection is
    # a tuple, array, `%w()` or hash literal of plain strings, or a constant
    # the same file assigns one to. Kemal apps register a closed set of
    # routes this way: `{"/a", "/a.json"}.each do |path| get(path) …`.
    EACH_LOOP_RE       = /^(\s*)(.+?)\.each\s+do\s*\|\s*(\w+)(?:\s*,\s*(\w+))?\s*\|\s*$/
    CONSTANT_ASSIGN_RE = /^\s*([A-Z][A-Z0-9_]*)\s*=\s*(.+?)\s*$/
    PERCENT_WORDS_RE   = /\A%w[(\[{<](.*)[)\]}>]\z/
    STRING_LITERAL_RE  = /\A"((?:[^"\\#]|\\.|#(?!\{))*)"\z/
    HASH_ENTRY_RE      = /\A("(?:[^"\\]|\\.)*")\s*=>\s*(.+)\z/
    LOOP_SPLIT_RULES   = Noir::TopLevelSplit::Rules.new(quotes: "\"", empties: Noir::TopLevelSplit::Empties::DropAll)
    # Nested loops multiply the number of bindings per body line. A loop past the cap is scanned as
    # written.
    LOOP_MAX_BINDINGS = 64

    alias LoopBinding = Hash(String, String)

    # Each loop body line's index => one binding of the loop variables per
    # element. A variable whose element is not a plain string stays unbound.
    protected def crystal_loop_bindings(source : Noir::CrystalSourceIndex) : Hash(Int32, Array(LoopBinding))
      lines = source.lines
      bindings = {} of Int32 => Array(LoopBinding)
      return bindings unless lines.any?(&.includes?(".each"))

      # A name assigned twice (two classes' `ROUTES`) is ambiguous: dropped,
      # so its loops keep the as-written scan.
      constants = {} of String => String?
      lines.each do |line|
        next unless line.includes?('=') && (match = Noir::CrystalCalleeExtractor.strip_comment(line).match(CONSTANT_ASSIGN_RE))
        constants[match[1]] = constants.has_key?(match[1]) ? nil : match[2]
      end

      lines.each_with_index do |line, index|
        next unless line.includes?(".each") && (match = Noir::CrystalCalleeExtractor.strip_comment(line).match(EACH_LOOP_RE))
        collection = match[2].strip
        next if constants.has_key?(collection) && constants[collection].nil?
        entries = crystal_literal_entries(constants[collection]? || collection, match[4]? ? 2 : 1)
        next unless entries
        body_end = source.ends[index]?
        next unless body_end

        names = [match[3], match[4]?]
        (index + 1...body_end).each do |i|
          outer = bindings[i]? || [LoopBinding.new]
          next if outer.size * entries.size > LOOP_MAX_BINDINGS
          bindings[i] = outer.flat_map do |binding|
            entries.map do |entry|
              bound = binding.dup
              names.each_with_index { |name, n| (value = entry[n]?) && name && (bound[name] = value) }
              bound
            end
          end
        end
      end
      bindings
    end

    # A constant's value, joined onto one line when its literal opens on the
    # assignment line and closes on a later one (`NAMES = {` … `}`).
    private def crystal_literal_entries(text : String, arity : Int32) : Array(Array(String?))?
      if match = text.match(PERCENT_WORDS_RE)
        return if arity != 1
        words = match[1].split
        return if words.empty? || words.size > LOOP_MAX_BINDINGS
        return words.map { |word| [word.gsub('"', "\\\"").as(String?)] }
      end
      return unless (text.starts_with?('{') && text.ends_with?('}')) || (text.starts_with?('[') && text.ends_with?(']'))

      parts = Noir::TopLevelSplit.split(text[1...-1], ',', LOOP_SPLIT_RULES)
      return if parts.empty? || parts.size > LOOP_MAX_BINDINGS
      parts.map do |part|
        if arity == 1
          literal = part.match(STRING_LITERAL_RE)
          return unless literal
          [literal[1].as(String?)]
        else
          entry = part.match(HASH_ENTRY_RE)
          key = entry.try(&.[1].match(STRING_LITERAL_RE))
          return unless entry && key
          [key[1].as(String?), entry[2].strip.match(STRING_LITERAL_RE).try(&.[1])]
        end
      end
    end

    # `line` with every loop variable in `binding` replaced by its value:
    # `#{var}` inside a string, and a bare `var` read as an argument
    # (`get(path)`, `add_route(method, …)`) becomes a string literal. A
    # `var.call`, `var[…]`, `var = …`, `@var` or `:var` is left alone.
    protected def substitute_loop_vars(line : String, binding : LoopBinding) : String
      return line if binding.empty?
      chars = line.chars
      String.build do |io|
        i = 0
        in_string = false
        while i < chars.size
          char = chars[i]
          if in_string
            if char == '\\' && i + 1 < chars.size
              io << char << chars[i + 1]
              i += 2
              next
            end
            if char == '#' && chars[i + 1]? == '{' && (close = chars.index('}', i)) &&
               (value = binding[chars[(i + 2)...close].join.strip]?)
              io << value
              i = close + 1
              next
            end
            in_string = false if char == '"'
            io << char
            i += 1
          elsif char == '"'
            in_string = true
            io << char
            i += 1
          elsif char == '#'
            chars[i..].each { |rest| io << rest }
            break
          elsif char.letter? || char == '_'
            j = i
            while j < chars.size && (chars[j].alphanumeric? || chars[j] == '_')
              j += 1
            end
            word = chars[i...j].join
            if (value = binding[word]?) && !(i > 0 && chars[i - 1].in?('.', '@', ':', '$')) &&
               !loop_var_not_argument?(chars, j)
              io << '"' << value << '"'
            else
              io << word
            end
            i = j
          else
            io << char
            i += 1
          end
        end
      end
    end

    # A variable isn't a plain argument when its next non-space character
    # marks a receiver, index, keyword, or assignment. Inspect it in place so
    # a long route loop line stays linear instead of rebuilding every suffix.
    private def loop_var_not_argument?(chars : Array(Char), index : Int32) : Bool
      while (char = chars[index]?) && char.whitespace?
        index += 1
      end

      char = chars[index]?
      return false unless char
      return true if char.in?('?', '!', ':', '(', '.', '[')
      return false unless char == '='

      following = chars[index + 1]?
      return false unless following

      !following.in?('=', '~', '>')
    end

    # A genuine Kemal/Lucky/Amber route path always begins with `/`
    # (root, nested, or a glob like `/*`), a normalized interpolation
    # `{…}` (see `normalize_crystal_interpolation`), or a bare glob `*`.
    #
    # The verb regexes (`get "…"`, `post "…"`, …) are deliberately loose
    # so they catch every routing style, but that also lets them fire on
    # the verb appearing inside a string or sentence rather than as a
    # routing call — `method: "get", template: "…"`, `nested_arrays("post")`,
    # the macro literal `{"get", "post"}`, or the word "post" in prose.
    # Those produce captures that start with `,`, `)`, `>`, whitespace, or
    # a letter, surfacing as junk endpoints like `/, template:` or `/)[`.
    # Real apps (invidious, lucky's guide site) hit this constantly, so
    # reject anything whose first character isn't a path lead-in.
    protected def valid_crystal_route_path?(path : String) : Bool
      return false if path.empty?
      first = path[0]
      first == '/' || first == '*' || first == '{'
    end

    # Every file under a `public/` directory, plus each extra `{base, folder}`
    # static directory, served as a GET endpoint. Bases in `disabled_bases`
    # (static serving switched off) contribute nothing.
    protected def collect_public_dir_endpoints(public_folders : Array(Tuple(String, String)) = [] of Tuple(String, String),
                                               disabled_bases : Set(String) = Set(String).new)
      # Process public folder files
      base_paths.each do |base|
        next if disabled_bases.includes?(base)
        get_public_files(base).each do |file|
          # Extract the path after "/public/" regardless of depth
          # Scan-base-relative, never absolute: the leftmost `/public/`
          # wins, so a `public/` directory above the scan base put the
          # whole intervening path into the served URL.
          if base_relative_path(file) =~ /\/public\/(.*)/
            relative_path = $1
            @result << Endpoint.new("/#{relative_path}", "GET")
          end
        end
      end

      # Process other public folders
      public_folders.each do |base, folder|
        next if disabled_bases.includes?(base)

        # `folder` is fixed for this outer iteration, but the interpolated
        # regex below used to be rebuilt (a full PCRE2 JIT compile) on every
        # file the folder contains. Precompute it once per folder instead of
        # once per file, and escape the discovered name since it comes from
        # arbitrary source text and may contain regex metacharacters.
        nested_folder = folder.includes?("/")
        folder_path = nested_folder ? (folder.ends_with?("/") ? folder : "#{folder}/") : ""
        folder_re = if nested_folder
                      /\/#{Regex.escape(folder.split("/").last)}\/(.*)/
                    else
                      /\/#{Regex.escape(folder)}\/(.*)/
                    end

        get_public_dir_files(base, folder).each do |file|
          # Extract relative path from the custom folder
          if nested_folder
            # For absolute paths or paths with directories
            if file.starts_with?(folder_path)
              relative_path = file.sub(folder_path, "")
              @result << Endpoint.new("/#{relative_path}", "GET")
            elsif file =~ folder_re
              # Try to find the folder component in the path
              relative_path = $1
              @result << Endpoint.new("/#{relative_path}", "GET")
            end
          elsif file =~ folder_re
            # For simple folder names (no slashes)
            relative_path = $1
            @result << Endpoint.new("/#{relative_path}", "GET")
          end
        end
      end
    rescue e
      logger.debug e
    end

    protected def attach_crystal_callees(endpoint : Endpoint, callees : Array(Noir::CrystalCalleeExtractor::Entry))
      Noir::CrystalCalleeExtractor.attach_to(endpoint, callees)
    end

    # method name => configured base_path => list of `{full_namespace,
    # callees}` definitions.
    alias ActionIndex = Hash(String, Hash(String, Array(Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry)))))

    # Cross-file controller/action index for the `verb "/path", Controller,
    # :action` routing style — invidious registers every Kemal route as
    # `get "/", Routes::Misc, :home` with the handler `def self.home(env)`
    # living in another file, and Amber's route table works the same way.
    # Without this, those apps surface routes with zero callees (no inline
    # `do` block to read). Built once per project and only when callee/
    # ai-context extraction is requested, so default scans pay nothing.
    protected def build_crystal_action_index(paths : Array(String)) : ActionIndex
      index = ActionIndex.new
      paths.each do |path|
        # Callers may pass a broader list (historically `all_files`); keep
        # the cheap extension gate so non-Crystal paths never hit the
        # lexer. Prefer `get_files_by_extension(".cr")` at the call site.
        next unless path.ends_with?(".cr")
        next unless scan_accepts?(path)
        begin
          # Cache-first: detector already warmed CodeLocator for most
          # .cr files. `read_file_content` prefers the cache and falls
          # back to File.read(utf-8, invalid: :skip); String#lines
          # chomps by default, matching File.read_lines for valid UTF-8.
          source_lines = Noir::CrystalSourceIndex.new(read_file_content(path))
          collect_actions_into(index, source_lines, path)
        rescue e
          logger.debug "crystal action index #{path}: #{e}"
          # A file missing from the action index costs the callees of every
          # route that dispatches into it, which is coverage lost as surely
          # as a route missed outright.
          Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
        end
      end
      index
    end

    # Resolve the callees of `Controller#action` against the index. The
    # route names the controller relatively (`Routes::Misc`), the index
    # keys it fully (`Invidious::Routes::Misc`), so match by suffix.
    protected def resolve_action_callees(index : ActionIndex,
                                         controller : String,
                                         action : String,
                                         base_path : String? = nil) : Array(Noir::CrystalCalleeExtractor::Entry)?
      if entries = index[action]?
        scoped_entries = entries[base_path || @base_path]? || [] of Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry))
        if match = scoped_entries.find { |ns, _| ns == controller || ns.ends_with?("::#{controller}") }
          return match[1]
        end
      end
      nil
    end

    # Declarations share the parsed block boundaries used for route bodies.
    NAMESPACE_DECL_RE = /^(?:abstract\s+)?(?:module|class|struct)\s+([A-Z]\w*(?:::[A-Z]\w*)*)/
    DEF_DECL_RE       = /^(?:(?:private|protected)\s+)?def\s+(?:self\.)?([A-Za-z_]\w*[!?=]?)/

    protected def collect_actions_into(index : ActionIndex, source : Noir::CrystalSourceIndex, path : String) : Nil
      base_path = configured_base_for(path)
      namespace_stack = [] of NamedTuple(name: String, finish: Int32)

      source.lines.each_with_index do |raw, i|
        line = Noir::CrystalCalleeExtractor.strip_comment(raw)
        content = line.lstrip
        next if content.empty?
        while !namespace_stack.empty? && namespace_stack.last[:finish] <= i
          namespace_stack.pop
        end

        # Cheap keyword gates before PCRE2: most body lines are neither
        # namespace decls nor method defs.
        if (content.starts_with?("module") || content.starts_with?("class") ||
           content.starts_with?("struct") || content.starts_with?("abstract")) &&
           (ns = content.match(NAMESPACE_DECL_RE))
          namespace_stack << {name: ns[1], finish: source.ends[i]? || source.lines.size}
          next
        end

        if (content.starts_with?("def") || content.starts_with?("private") ||
           content.starts_with?("protected")) &&
           (def_match = content.match(DEF_DECL_RE))
          next if namespace_stack.empty?
          if method_body = source.body(i)
            body, body_start_line = method_body
            callees = Noir::CrystalCalleeExtractor.callees_for_body(body, path, body_start_line)
            full_ns = namespace_stack.map(&.[:name]).join("::")
            scoped_entries = (index[def_match[1]] ||= Hash(String, Array(Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry)))).new)
            (scoped_entries[base_path] ||= Array(Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry))).new) << {full_ns, callees}
          end
        end
      end
    end

    protected def crystal_controller_params(source : Noir::CrystalSourceIndex,
                                            accessors : Hash(String, String)) : Hash(String, Array(Param))
      result = {} of String => Array(Param)
      Noir::CrystalDefinitionIndex.new(source).entries.each do |entry|
        next unless body = source.body(entry.index)
        result["#{entry.namespace}##{entry.name}"] = crystal_request_params(body[0], accessors)
      end
      result
    end

    protected def resolve_crystal_controller_params(inputs : Hash(String, Array(Param)),
                                                    controller : String, action : String) : Array(Param)
      key = "#{controller.lchop("::")}##{action}"
      return inputs[key] if inputs.has_key?(key)
      return [] of Param if controller.starts_with?("::")
      matches = inputs.keys.select(&.ends_with?("::#{key}"))
      matches.size == 1 ? inputs[matches.first] : [] of Param
    end

    protected def crystal_request_params(content : String, accessors : Hash(String, String)) : Array(Param)
      Noir::CrystalRequestExtractor.extract(content, accessors).map do |access|
        Param.new(access.name, "", access.kind)
      end
    end

    SIMPLE_METHODS = %w[get post put delete patch head options ws]

    # Route-looking text inside a quoted string is documentation or data, not
    # executable DSL. Callers pass a regex match's byte offset; scan only to
    # that point and track escaped quotes and Crystal's triple-quoted strings.
    protected def crystal_code_position?(content : String, byte_offset : Int32) : Bool
      Noir::CrystalCalleeExtractor.code_position?(content, byte_offset)
    end

    # Parameter readers use quoted keys, but the accessor itself must be
    # executable code rather than text inside a string literal.
    protected def crystal_code_marker?(content : String, marker : String) : Bool
      offset = 0
      while position = content.byte_index(marker, offset)
        return true if crystal_code_position?(content, position)
        offset = position + marker.bytesize
      end
      false
    end

    # Match the first `verb "/path"` / `verb("/path")` on a comment-stripped
    # line. Quote gate skips the PCRE2 scan on lines with no string
    # literal. Returns an empty endpoint when nothing matches.
    protected def match_crystal_simple_route(content : String,
                                             *,
                                             include_ws : Bool = true,
                                             extra : Array(Tuple(String, Regex)) = [] of Tuple(String, Regex)) : Endpoint
      return Endpoint.new("", "") unless content.includes?('"') || content.includes?("'")

      if call = Noir::CrystalSourceIndex.literal_call(content, SIMPLE_METHODS)
        verb, literal = call
        path = normalize_crystal_interpolation(literal)
        if verb == "ws"
          if include_ws
            endpoint = Endpoint.new(path, "GET")
            endpoint.protocol = "ws"
            return endpoint
          end
        else
          return Endpoint.new(path, verb.upcase)
        end
      end

      extra.each do |method, pattern|
        next unless content.includes?(method.downcase)
        content.scan(pattern) do |match|
          next unless crystal_code_position?(content, match.byte_begin(0))

          return Endpoint.new(normalize_crystal_interpolation(match[1]), method)
        end
      end

      Endpoint.new("", "")
    end
  end
end
