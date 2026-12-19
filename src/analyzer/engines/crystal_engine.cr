require "../../models/analyzer"
require "../../models/skipped_files"
require "./file_scan_engine"
require "../../miniparsers/crystal_callee_extractor"
require "../../utils/call_fold"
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

    private def compute_shard_roots : Array(String)
      dependencies = shard_dependencies
      return [] of String if dependencies.empty?

      patterns = dependencies.map { |name| shard_dependency_re(name) }
      roots = [] of String
      all_files.each do |file|
        next unless File.basename(file) == "shard.yml"
        begin
          content = read_file_content(file)
        rescue
          next
        end
        next unless patterns.any? { |pattern| content.matches?(pattern) }
        root = Noir::PathScope.normalize_root(File.dirname(file))
        roots << root unless roots.includes?(root)
      end
      roots
    end

    # A shard entry is a two-space-indented mapping key under `dependencies:`
    # / `development_dependencies:`. Anchoring on the key keeps `kemal` from
    # matching a `kemal_json_serializer` line, and keeps the shard's own
    # `name: kemal` out of it.
    private def shard_dependency_re(name : String) : Regex
      Regex.new("^\\s{2}#{Regex.escape(name)}\\s*:\\s*$", Regex::Options::MULTILINE)
    end

    private def path_under_shard_roots?(path : String, roots : Array(String)) : Bool
      return true if roots.empty?

      expanded = Noir::PathScope.expand(path)
      roots.any? { |root| Noir::PathScope.under_normalized_root?(expanded, root) }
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

      base_paths.any? do |root|
        next false unless path_under_root?(expanded_path, root)

        expanded_root = Noir::PathScope.expand(root)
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
    protected def crystal_loop_bindings(lines : Array(String)) : Hash(Int32, Array(LoopBinding))
      bindings = {} of Int32 => Array(LoopBinding)
      return bindings unless lines.any?(&.includes?(".each"))

      # A name assigned twice (two classes' `ROUTES`) is ambiguous: dropped,
      # so its loops keep the as-written scan.
      constants = {} of String => String?
      lines.each_with_index do |line, index|
        next unless line.includes?('=') && (match = Noir::CrystalCalleeExtractor.strip_comment(line).match(CONSTANT_ASSIGN_RE))
        constants[match[1]] = constants.has_key?(match[1]) ? nil : crystal_constant_value(lines, index, match[2])
      end

      lines.each_with_index do |line, index|
        next unless line.includes?(".each") && (match = Noir::CrystalCalleeExtractor.strip_comment(line).match(EACH_LOOP_RE))
        collection = match[2].strip
        next if constants.has_key?(collection) && constants[collection].nil?
        entries = crystal_literal_entries(constants[collection]? || collection, match[4]? ? 2 : 1)
        next unless entries
        indent = match[1].size
        body_end = (index + 1...lines.size).find do |i|
          (end_match = lines[i].match(/^(\s*)end\b/)) && end_match[1].size == indent
        end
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
    private def crystal_constant_value(lines : Array(String), index : Int32, value : String) : String
      depth = crystal_bracket_depth(value)
      return value unless depth > 0
      parts = [value]
      (index + 1...Math.min(index + 1 + LOOP_MAX_BINDINGS * 4, lines.size)).each do |i|
        part = Noir::CrystalCalleeExtractor.strip_comment(lines[i]).strip
        parts << part
        depth += crystal_bracket_depth(part)
        return parts.join(' ') if depth <= 0
      end
      value
    end

    # Opening minus closing brackets outside `"…"` strings.
    private def crystal_bracket_depth(text : String) : Int32
      depth = 0
      quoted = false
      escaped = false
      text.each_char do |char|
        if quoted
          if escaped
            escaped = false
          elsif char == '\\'
            escaped = true
          elsif char == '"'
            quoted = false
          end
        elsif char == '"'
          quoted = true
        elsif char.in?('{', '[', '(')
          depth += 1
        elsif char.in?('}', ']', ')')
          depth -= 1
        end
      end
      depth
    end

    # The elements of a literal collection, each as the values its block
    # variables bind (`arity` 2 only for a hash's key and value). nil when the
    # text is anything else, or an element is not a plain string literal.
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

    # Comment-cut `lines` for the per-line param scan, with an accessor read
    # wrapped over lines (`env.params.query[` / `"q"` / `]`) folded onto its
    # first line (see `Noir::CallFold`). Same size as `lines`.
    protected def crystal_param_lines(lines : Array(String)) : Array(String)
      Noir::CallFold.fold(lines) { |line| Noir::CrystalCalleeExtractor.strip_comment(line) }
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

    # Opening token of a Crystal heredoc: `<<-DELIM`, optionally quoted
    # (`<<-'SQL'`). Crystal accepts lowercase delimiters too, so keep the
    # identifier gate broad enough for names such as `<<-routes`.
    # which keeps the matcher from firing on `arr << -value`. The negative
    # lookbehind rejects a `<<-` that sits inside a string literal
    # (`"<<-MD"`), so a stray quoted token can't open a phantom heredoc and
    # blank the rest of the file.
    HEREDOC_OPEN = /(?<!['"])<<-['"]?([A-Za-z_]\w*)/

    # Crystal heredocs (`<<-DELIM … DELIM`) hold string data, never
    # executable routing DSL. Real apps embed example code inside them —
    # Lucky's own guide site documents routing with `get "/me" do … end`
    # snippets inside `<<-MD … MD` markdown blocks, and noir was emitting
    # every one of those as a live endpoint (70 of 90 endpoints on the
    # Lucky website were heredoc examples). Blank out heredoc bodies before
    # the per-line route/param scan, preserving line count so line numbers
    # and the indentation-based namespace tracking stay accurate.
    #
    # A line that opens several heredocs at once (`foo(<<-A, <<-B)`) is
    # handled with a FIFO of pending delimiters: A's body comes first, then
    # B's, each closed by its own terminator.
    protected def mask_crystal_heredocs(lines : Array(String)) : Array(String)
      return lines unless lines.any?(&.includes?("<<-"))

      pending = [] of String
      lines.map do |line|
        if pending.empty?
          if line.includes?("<<-")
            Noir::CrystalCalleeExtractor.strip_comment(line).scan(HEREDOC_OPEN) do |match|
              next unless crystal_code_position?(line, match.begin(0))

              pending << match[1]
            end
          end
          line
        elsif heredoc_terminator?(line.lstrip, pending.first)
          pending.shift
          line
        else
          ""
        end
      end
    end

    # A heredoc terminator is the delimiter alone on its (optionally
    # indented) line, allowed a trailing method/operator chain
    # (`MD.strip`, `SQL)`). Requiring the next char to be a non-identifier
    # avoids closing on a body line that merely starts with the delimiter
    # word (`ENDPOINT` does not terminate `<<-END`).
    private def heredoc_terminator?(stripped : String, delim : String) : Bool
      return false unless stripped.starts_with?(delim)
      rest = stripped[delim.size..]
      rest.empty? || !(rest[0].alphanumeric? || rest[0] == '_')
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
        next if crystal_dependency_path?(path)
        begin
          # Cache-first: detector already warmed CodeLocator for most
          # .cr files. `read_file_content` prefers the cache and falls
          # back to File.read(utf-8, invalid: :skip); String#lines
          # chomps by default, matching File.read_lines for valid UTF-8.
          collect_actions_into(index, read_file_content(path).lines, path)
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

    # Track the enclosing module/class by indentation rather than by
    # counting `do`/`end`. Method bodies in real controllers are full of
    # heredocs, `{% … %}` macros, and `XML.build do … end` blocks that
    # throw off keyword-based depth counting and prematurely "close" the
    # module, dropping every method defined after them. Indentation is the
    # one signal those constructs can't corrupt: a namespace stays open
    # until a line dedents to or past the column where it was declared.
    #
    # Precompiled: this loop runs once per line of every .cr file when
    # building the cross-file action index (`--include-callee` /
    # `--ai-context`). The shapes never change, so hoist the two PCRE2
    # patterns to class constants.
    NAMESPACE_DECL_RE = /^(?:abstract\s+)?(?:module|class|struct)\s+([A-Z]\w*(?:::[A-Z]\w*)*)/
    DEF_DECL_RE       = /^(?:(?:private|protected)\s+)?def\s+(?:self\.)?([A-Za-z_]\w*[!?=]?)/

    protected def collect_actions_into(index : ActionIndex, lines : Array(String), path : String) : Nil
      base_path = configured_base_for(path)
      namespace_stack = [] of NamedTuple(name: String, indent: Int32)

      lines.each_with_index do |raw, i|
        line = Noir::CrystalCalleeExtractor.strip_comment(raw)
        content = line.lstrip
        next if content.empty?
        indent = line.size - content.size

        # Anything at this column or shallower has closed the namespaces
        # opened deeper than it.
        while !namespace_stack.empty? && namespace_stack.last[:indent] >= indent
          namespace_stack.pop
        end

        # Cheap keyword gates before PCRE2: most body lines are neither
        # namespace decls nor method defs.
        if (content.starts_with?("module") || content.starts_with?("class") ||
           content.starts_with?("struct") || content.starts_with?("abstract")) &&
           (ns = content.match(NAMESPACE_DECL_RE))
          namespace_stack << {name: ns[1], indent: indent}
          next
        end

        if (content.starts_with?("def") || content.starts_with?("private") ||
           content.starts_with?("protected")) &&
           (def_match = content.match(DEF_DECL_RE))
          next if namespace_stack.empty?
          if method_body = extract_crystal_def_block(lines, i)
            body, body_start_line = method_body
            callees = Noir::CrystalCalleeExtractor.callees_for_body(body, path, body_start_line)
            full_ns = namespace_stack.map(&.[:name]).join("::")
            scoped_entries = (index[def_match[1]] ||= Hash(String, Array(Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry)))).new)
            (scoped_entries[base_path] ||= Array(Tuple(String, Array(Noir::CrystalCalleeExtractor::Entry))).new) << {full_ns, callees}
          end
        end
      end
    end

    protected def extract_crystal_do_block(lines : Array(String), start_index : Int32) : Tuple(String, Int32)?
      return if start_index >= lines.size

      start_line = Noir::CrystalCalleeExtractor.strip_comment(lines[start_index]).strip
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
        depth += crystal_do_block_open_delta(tail)
      end

      index = start_index + 1
      while index < lines.size
        raw_body_line = lines[index]
        body_line = Noir::CrystalCalleeExtractor.strip_comment(raw_body_line).strip

        if crystal_closes_block?(body_line)
          depth -= 1
          break if depth == 0
          body_lines << raw_body_line
          index += 1
          next
        end

        body_lines << raw_body_line
        depth += crystal_do_block_open_delta(body_line)
        index += 1
      end

      {body_lines.join("\n"), body_start_line}
    end

    protected def extract_crystal_def_block(lines : Array(String), start_index : Int32) : Tuple(String, Int32)?
      return if start_index >= lines.size

      def_line = Noir::CrystalCalleeExtractor.strip_comment(lines[start_index]).strip
      if semicolon_index = def_line.index(';')
        tail = def_line[(semicolon_index + 1)..].strip
        if m = tail.match(/^(.*?)(?:;\s*)?end\b/)
          return {m[1].strip, start_index + 1}
        end
      end

      body_lines = [] of String
      body_start_line = start_index + 2
      depth = 1
      index = start_index + 1

      while index < lines.size
        raw_body_line = lines[index]
        body_line = Noir::CrystalCalleeExtractor.strip_comment(raw_body_line).strip

        if crystal_closes_block?(body_line)
          depth -= 1
          break if depth == 0
          body_lines << raw_body_line
          index += 1
          next
        end

        body_lines << raw_body_line
        depth += crystal_do_block_open_delta(body_line)
        index += 1
      end

      {body_lines.join("\n"), body_start_line}
    end

    # Precompiled block-structure probes used by extract_crystal_do_block /
    # extract_crystal_def_block on every body line. Constant shapes — load
    # once, match many times. Cheap `includes?` gates reject the common
    # non-structural body lines before any PCRE2 scan.
    DO_WORD_RE      = /\bdo\b/
    END_WORD_RE     = /\bend\b/
    STRUCT_OPEN_RE  = /(?:^|=[^=>])\s*(?:if|unless|case|begin|while|until|for|class|module|def|macro)\b/
    CLOSES_BLOCK_RE = /^end\b/

    protected def crystal_do_block_open_delta(line : String) : Int32
      return 0 if line.empty?

      has_end = line.includes?("end")
      if line.includes?("do") && line.matches?(DO_WORD_RE) && !(has_end && line.matches?(END_WORD_RE))
        return 1
      end

      # Structural keyword open — only scan when a candidate keyword is present.
      if (line.includes?("if") || line.includes?("unless") || line.includes?("case") ||
         line.includes?("begin") || line.includes?("while") || line.includes?("until") ||
         line.includes?("for") || line.includes?("class") || line.includes?("module") ||
         line.includes?("def") || line.includes?("macro")) &&
         line.matches?(STRUCT_OPEN_RE) &&
         !(has_end && line.matches?(END_WORD_RE))
        return 1
      end

      0
    end

    private def crystal_closes_block?(line : String) : Bool
      line.starts_with?("end") && line.matches?(CLOSES_BLOCK_RE)
    end

    # Group 1 = verb (or `ws`), group 2 = path. `ws` is folded in so a
    # single scan covers WebSocket routes too; the caller maps `ws` →
    # GET + protocol=ws.
    SIMPLE_ROUTE_RE = /(?:^|[^.\w])(get|post|put|delete|patch|head|options|ws)\s*(?:\(\s*)?['"](.+?)['"]/

    # Route-looking text inside a quoted string is documentation or data, not
    # executable DSL. Callers pass a regex match's byte offset; scan only to
    # that point and track escaped quotes and Crystal's triple-quoted strings.
    protected def crystal_code_position?(content : String, byte_offset : Int32) : Bool
      quote = nil.as(UInt8?)
      triple_quoted = false
      escaped = false
      offset = 0

      while offset < byte_offset
        byte = content.byte_at(offset)

        if quote
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif triple_quoted && byte == '"'.ord && content.byte_slice(offset, 3) == "\"\"\""
            quote = nil
            triple_quoted = false
            offset += 3
            next
          elsif !triple_quoted && byte == quote
            quote = nil
          end
        elsif byte == '"'.ord && content.byte_slice(offset, 3) == "\"\"\""
          quote = byte
          triple_quoted = true
          offset += 3
          next
        elsif byte == '"'.ord || byte == '\''.ord
          quote = byte
        end

        offset += 1
      end

      quote.nil?
    end

    # Match the first `verb "/path"` / `verb("/path")` on a comment-stripped
    # line. Quote gate skips the PCRE2 scan on lines with no string
    # literal. Returns an empty endpoint when nothing matches.
    protected def match_crystal_simple_route(content : String,
                                             *,
                                             include_ws : Bool = true,
                                             extra : Array(Tuple(String, Regex)) = [] of Tuple(String, Regex)) : Endpoint
      return Endpoint.new("", "") unless content.includes?('"') || content.includes?("'")

      content.scan(SIMPLE_ROUTE_RE) do |match|
        next unless crystal_code_position?(content, match.begin(1))

        verb = match[1]
        path = normalize_crystal_interpolation(match[2])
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
          next unless crystal_code_position?(content, match.begin(0))

          return Endpoint.new(normalize_crystal_interpolation(match[1]), method)
        end
      end

      Endpoint.new("", "")
    end
  end
end
