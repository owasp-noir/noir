require "../../../utils/top_level_split"
require "../../engines/ruby_engine"
require "../../../utils/ruby_inflector"

module Analyzer::Ruby
  class Grape < RubyEngine
    GRAPE_ARGS = Noir::TopLevelSplit::Rules.new(empties: Noir::TopLevelSplit::Empties::DropAll)

    analyzer_for "ruby_grape"

    GRAPE_VERBS = ["get", "post", "put", "delete", "patch", "head", "options"]

    # `build_grape_index`'s whole-tree pre-pass gate OR-ed two
    # String#includes? scans over every file's content as a standalone
    # boolean gate. Folded into one precompiled union so it costs a single
    # PCRE2 match instead of up to two naive substring scans per file.
    GRAPE_OR_MOUNT_MARKER_RE = Regex.union("Grape", "mount ", "ActiveSupport::Concern")

    # Crystal recompiles an interpolated regex literal (`/^#{verb}.../`)
    # on every evaluation — ~11000x slower than a precompiled one — so
    # matching the verb DSL inside the per-line loop used to recompile
    # 14 regexes for every line of every Grape file. Build the per-verb
    # patterns once at load time instead. `_WITH_PATH` matches
    # `get '/users' do` (capturing the path literal/symbol) and the
    # path-less `get urgency: :low do` (options only); `_BARE_DO` matches
    # the path-less `get do` form.
    GRAPE_VERB_WITH_PATH = GRAPE_VERBS.to_h do |verb|
      {verb, /^#{verb}\b(?:\s+('[^']*'|"[^"]*"|:[^\s,]+))?(?:\s*,[^#]*?|\s+\w+:\s[^#]*?)?\s*do\b/}
    end

    # A route or prefix statement whose options continue on the next line
    # (`namespace 'conans/:name',` / `requirements: {...} do`).
    GRAPE_CONTINUED_DSL = /^(?:resource|resources|namespace|group|segment|route_param|route|#{GRAPE_VERBS.join('|')})\b/
    MAX_CONTINUATION    = 8

    GRAPE_PREFIX_LITERAL = /^(?:resource|resources|namespace|group|segment)\s+['":]([\w\/\-:]+)[\'""]?(?:\s*,[^#]*?)?\s*do\b/
    # `resource source_type.pluralize do` outside a static loop: the name is
    # only known at runtime, so the segment becomes a `{source_type}`
    # placeholder instead of vanishing from the path.
    GRAPE_PREFIX_EXPR   = /^(?:resource|resources|namespace|group|segment)\s+([a-z_]\w*)(?:\.\w+[!?]?)*(?:\s*,[^#]*?)?\s*do\b/
    GRAPE_INCLUDE       = /^include\s+((?:::)?[A-Z][\w:]*)\s*$/
    GRAPE_CONCERN_EXT   = /^\s*extend\s+(?:::)?ActiveSupport::Concern\b/
    GRAPE_CONCERN_ROUTE = /^\s*(?:resources?|namespace|group|segment|route_param|route|#{GRAPE_VERBS.join('|')})\b[^\n]*\bdo\b/m
    GRAPE_MODULE_DEF    = /^\s*module\s+([A-Z][\w:]*)/

    # `%w[a b].each do |x|`, `[:a, :b].each do |x|` and
    # `{ "a" => 1, "b" => 2 }.each do |x, y|` over a literal receiver.
    GRAPE_LOOP_OPENER           = /^\s*(%[wi][\[\(\{][^\]\)\}]*[\]\)\}]|\[[^\]]*\]|\{.*\})\s*\.each(?:_with_index)?\s+do\s*\|\s*([a-z_]\w*)[^|]*\|\s*$/
    GRAPE_LOOP_INTERPOLATION_RE = /\#\{\s*([a-z_]\w*)(?:\.(pluralize|to_s|to_sym))?\s*\}/
    GRAPE_LOOP_PREFIX_RE        = /^(\s*(?:resource|resources|namespace|group|segment)\s+)([a-z_]\w*)(?:\.(pluralize|to_s|to_sym))?\b/
    # Unrolling is multiplicative and noir scans untrusted repos, so it is
    # bounded (real Grape loops are a handful of literals, one level deep).
    MAX_LOOP_DEPTH     =      2
    MAX_LOOP_VALUES    =     50
    MAX_LOOP_OUTPUT    = 20_000
    GRAPE_VERB_BARE_DO = GRAPE_VERBS.to_h do |verb|
      {verb, /^#{verb}\s+do\b/}
    end

    @grape_concerns = {} of String => String
    @used_concerns = Set(String).new
    @used_concerns_mutex = Mutex.new

    def analyze
      include_callee = callees_needed?

      # Real Grape apps almost always share config/helpers through a custom
      # base class (`class Base < Grape::API`, then `class Users < API::Base`)
      # and aggregate sub-APIs with `mount`, declaring the global `prefix`
      # and path `version` only on the root aggregator. Gating each file on a
      # literal `Grape::API` mention therefore skipped the vast majority of
      # route files (GitLab: 148 of 157 `lib/api/*.rb` inherit from
      # `::API::Base` and never name `Grape::API`), and the recovered routes
      # would lack their `/api/v4` mount prefix. Build a cross-file index of
      # Grape classes + the prefix each one inherits through the mount graph.
      index = build_grape_index
      @grape_concerns = index.concerns
      concern_paths = index.concerns.values.to_set

      parallel_file_scan do |path|
        next unless path.ends_with?(".rb")
        next if ruby_non_production_path?(path)
        # Concern routes are drawn where they are `include`d; see below.
        next if concern_paths.includes?(path)
        content = ruby_source(path)
        next unless grape_api_file?(content, index.classes)
        mount_prefix = grape_file_mount_prefix(content, index)
        process_file(path, content, include_callee, mount_prefix)
      end

      # A concern no Grape file includes keeps the standalone read. Concerns
      # another concern includes go last, so the outer one draws them under
      # its prefix first.
      nested = concern_paths.flat_map do |path|
        ruby_source(path).each_line.compact_map { |line| line.strip.match(GRAPE_INCLUDE).try { |m| resolve_grape_concern(m[1]) } }.to_a
      end.to_set
      concern_paths.to_a.sort_by! { |path| nested.includes?(path) ? 1 : 0 }.each do |path|
        next if @used_concerns_mutex.synchronize { @used_concerns.includes?(path) }
        content = ruby_source(path)
        next unless grape_api_file?(content, index.classes)
        isolating_file_errors(path) { process_file(path, content, include_callee, grape_file_mount_prefix(content, index)) }
      end

      @result
    end

    # Cross-file Grape index: the set of classes that are (transitively) a
    # `Grape::API`, plus the prefix each class's routes inherit from the
    # aggregator(s) that `mount` it.
    record GrapeIndex,
      classes : Set(String),
      inherited : Hash(String, String),
      concerns : Hash(String, String)

    # `class <Child> < <Super>` declaration matcher (single capture: Super).
    GRAPE_CLASS_DEF = /^\s*class\s+[A-Z][\w:]*\s*<\s*([:\w][\w:]*)/
    # Full form capturing both Child and Super for the inheritance graph.
    GRAPE_CLASS_EDGE   = /^\s*class\s+([A-Z][\w:]*)\s*<\s*([:\w][\w:]*)/
    GRAPE_PREFIX_DECL  = /^\s*prefix\s+['":]([\w\/]+)['"]?/
    GRAPE_VERSION_DECL = /^\s*version\s+(['":\[%].*)$/
    # `mount Child` / `mount Child => "/path"` (capture 2: the mount path).
    GRAPE_MOUNT_DECL = /^\s*mount\s+([:\w][\w:]*)(?:\s*=>\s*['"]([^'"]*)['"])?/
    # A Rails routes file's `mount API::Base, at: "/api"` / `=> "/api"`.
    RAILS_MOUNT_DECL = /^\s*mount\s*\(?\s*(?:::)?([A-Z][\w:]*)\s*(?:,\s*at:\s*|=>\s*)['"]([^'"]*)['"]/
    # `version 'v1'` is path versioning unless `using:` names another
    # strategy. The argument must be a literal, so `version = x` is not one.
    GRAPE_VERSION_NOT_PATH = /\busing(?::|\s*=>)\s*['":]?(?!path\b)\w/

    # Build the transitive closure of Grape classes and the mount-inherited
    # prefix per class. Names are reduced to their final `::` segment so
    # `::API::Base`, `API::Base` and `Base` all match `class Base < Grape::API`.
    private def build_grape_index : GrapeIndex
      edges = {} of String => String                   # child class -> super class
      grape = Set(String).new                          # classes that ARE a Grape::API
      own_base = {} of String => String                # class -> its own prefix+version
      mounts = {} of String => Array({String, String}) # mounter class -> {mounted class, mount path}
      mounted = Set(String).new                        # classes mounted by someone
      concerns = {} of String => String                # concern module -> its file
      rails_mounts = {} of String => String            # full constant -> Rails mount path
      full_names = {} of String => Set(String)         # class -> full constants it is defined as

      get_files_by_extension(".rb").each do |path|
        next if ruby_non_production_path?(path)
        content = ruby_source(path)
        # Only base-class definitions (`Grape::API`) and aggregators
        # (`mount`) feed the index; plain route files inherit from a custom
        # base and are recognised by `grape_api_file?` re-checking their
        # `< Base` against the resolved class set. Restricting the whole-tree
        # pre-pass to these two markers keeps it off the thousands of
        # unrelated `.rb` files in a large repo.
        next unless content.matches?(GRAPE_OR_MOUNT_MARKER_RE)
        # Only concerns that draw routes: Rails model/controller concerns
        # stay out of the index.
        if content.includes?("ActiveSupport::Concern") && content.includes?("included do") && content.matches?(GRAPE_CONCERN_ROUTE)
          grape_concern_name(content).try { |name| concerns.put_if_absent(name) { path } }
        end
        if rails_router_source?(content)
          content.each_line do |raw_line|
            next unless raw_line.includes?("mount") && (m = raw_line.match(RAILS_MOUNT_DECL))
            rails_mounts.put_if_absent(m[1]) { m[2] }
          end
          next
        end
        next unless content.includes?("class ") && content.includes?("<")

        # Edges are collected for every `class X < Y`, but the
        # prefix/version/mount declarations are attributed to the file's
        # PRIMARY (first) Grape class. Aggregators routinely nest unrelated
        # helper classes (GitLab's `class MovedPermanentlyError <
        # StandardError` inside `class API`), and those nested defs must not
        # steal the `prefix :api` / `version 'v4'` / `mount` that belong to
        # the enclosing API class.
        primary : String? = nil
        prefix = ""
        version = ""
        modules = [] of {Int32, String}
        content.each_line do |raw_line|
          if raw_line.includes?("module ") && (mm = raw_line.match(GRAPE_MODULE_DEF))
            indent = raw_line.size - raw_line.lstrip.size
            while (top = modules.last?) && top[0] >= indent
              modules.pop
            end
            modules << {indent, mm[1].lchop("::")}
            next
          end
          # Cheap substring gates keep the per-line regex work off the
          # (vast) majority of lines in non-trivial repos — without them the
          # whole-tree pre-pass dominated Grape scan time on GitLab-scale
          # codebases.
          if raw_line.includes?("class ")
            next unless m = raw_line.match(GRAPE_CLASS_EDGE)
            child = grape_simple_class_name(m[1])
            indent = raw_line.size - raw_line.lstrip.size
            while (top = modules.last?) && top[0] >= indent
              modules.pop
            end
            (full_names[child] ||= Set(String).new) << (modules.map(&.[1]) << m[1].lchop("::")).join("::")
            super_full = m[2]
            if super_full.includes?("Grape::API")
              grape << child
            else
              edges[child] = grape_simple_class_name(super_full)
            end
            primary = child if primary.nil?
          elsif cls = primary
            if raw_line.includes?("prefix") && (m = raw_line.match(GRAPE_PREFIX_DECL))
              prefix = m[1]
              own_base[cls] = grape_join_segments(prefix, version)
            elsif raw_line.includes?("version") && (v = grape_path_version(raw_line))
              version = v
              own_base[cls] = grape_join_segments(prefix, version)
            elsif raw_line.includes?("mount") && (m = raw_line.match(GRAPE_MOUNT_DECL))
              mounted_child = grape_simple_class_name(m[1])
              (mounts[cls] ||= [] of {String, String}) << {mounted_child, m[2]? || ""}
              mounted << mounted_child
              # A class reached only through `mount` (its own definition file
              # may not be in the pre-pass set) is still a Grape API — record
              # it so `grape_api_file?`/`grape_file_mount_prefix` recognise it.
              grape << mounted_child
            end
          end
        end
      end

      # Transitive Grape-ness through the inheritance chain.
      loop do
        changed = false
        edges.each do |child, parent|
          next if grape.includes?(child)
          if grape.includes?(parent)
            grape << child
            changed = true
          end
        end
        break unless changed
      end

      # Propagate prefixes down the mount graph from each root aggregator
      # (a Grape class nobody mounts). A child mounted by P inherits P's
      # prefix/version on top of P's own, and the `=> "/path"` mount paths
      # along the way. Grape puts every mount path ahead of the inherited
      # prefix (`Grape::Path#parts`: mount_path, root_prefix, version), so
      # the two are carried apart and joined in that order.
      inherited = Hash(String, String).new("")
      roots = grape.select { |c| !mounted.includes?(c) }
      visited = Set(String).new
      # A root mounted from Rails routes starts under that mount path; the
      # full constant must match, since the index keys on the last segment.
      queue = roots.map do |r|
        at = full_names[r]?.try { |fulls| rails_mounts[fulls.first]? if fulls.size == 1 }
        {r, at || "", ""}
      end
      until queue.empty?
        cls, mount_path, prefix = queue.shift
        next unless visited.add?(cls)
        inherited[cls] = grape_join_segments(mount_path, prefix)
        child_prefix = grape_join_segments(prefix, own_base[cls]? || "")
        (mounts[cls]? || [] of {String, String}).each do |child, at|
          queue << {child, grape_join_segments(mount_path, at), child_prefix}
        end
      end

      GrapeIndex.new(grape, inherited, concerns)
    end

    # The full constant of the module that `extend ActiveSupport::Concern`s
    # (`API::Concerns::Shared`), from the `module` lines enclosing it by
    # indentation.
    private def grape_concern_name(content : String) : String?
      stack = [] of {Int32, String}
      content.each_line do |line|
        indent = line.size - line.lstrip.size
        if m = line.match(GRAPE_MODULE_DEF)
          while (top = stack.last?) && top[0] >= indent
            stack.pop
          end
          stack << {indent, m[1].lchop("::")}
        elsif line.matches?(GRAPE_CONCERN_EXT)
          return stack.empty? ? nil : stack.map(&.[1]).join("::")
        end
      end
      nil
    end

    # The concern file an `include Name` names: the exact constant, else the
    # one concern whose constant ends in `::Name` (a relative include).
    # Nil when ambiguous, so the concern keeps its standalone read.
    private def resolve_grape_concern(name : String) : String?
      name = name.lchop("::")
      return @grape_concerns[name] if @grape_concerns.has_key?(name)
      found = @grape_concerns.select { |constant, _| constant.ends_with?("::#{name}") }
      found.size == 1 ? found.first_value : nil
    end

    # `Grape::API` is absent from almost every `.rb` file in a large repo,
    # so `String#includes?` scanned each one end to end. One precompiled
    # matcher via `content_matches?` is the same test in a single pass.
    GRAPE_API_MARKER_RE = Regex.union("Grape::API")

    private def grape_api_file?(content : String, grape_classes : Set(String)) : Bool
      if content_matches?(content, GRAPE_API_MARKER_RE)
        code = content.each_line.map do |raw_line|
          Noir::RubyCalleeExtractor.strip_comment(raw_line, preserve_strings: true)
        end.join('\n')
        return true if ruby_code_matches?(code, GRAPE_API_MARKER_RE)
      end
      # With no Grape classes anywhere in the project, the per-line membership
      # loop below can only ever miss, so skip it. This is the common case when
      # the whole-tree scan runs over a non-Grape repo (e.g. a Rails app, where
      # every controller is a `class X < ApplicationController`).
      return false if grape_classes.empty?
      return false unless content.includes?("class ") && content.includes?("<")
      content.each_line do |raw_line|
        next unless m = raw_line.match(GRAPE_CLASS_DEF)
        return true if grape_classes.includes?(grape_simple_class_name(m[1]))
      end
      false
    end

    private def grape_simple_class_name(name : String) : String
      name.lstrip(':').split("::").last
    end

    # The mount-inherited prefix for the Grape class(es) defined in this
    # file — i.e. the path under which an aggregator `mount`s them. Empty
    # when the file's class is a root aggregator or not mounted anywhere.
    private def grape_file_mount_prefix(content : String, index : GrapeIndex) : String
      content.each_line do |raw_line|
        next unless m = raw_line.match(GRAPE_CLASS_EDGE)
        cls = grape_simple_class_name(m[1])
        if index.classes.includes?(cls) && (prefix = index.inherited[cls]?) && !prefix.empty?
          return prefix
        end
      end
      ""
    end

    private def grape_join_segments(*segments : String) : String
      segments.flat_map { |segment| Noir::URLPath.trimmed_segments(segment) }.join("/")
    end

    # A concern's routes are drawn under the includer's prefix, so an
    # `include` re-enters here with that context. `include_sites` (the
    # `include` lines that led here) become extra code paths, so the guard
    # tagger also reads the includer's `before` filters; they stop cycles.
    private def process_file(path : String, content : String, include_callee : Bool, mount_prefix : String = "",
                             class_prefix : String = "", version_prefix : String = "",
                             outer_segments : Array(String) = [] of String, include_sites : Array(PathInfo) = [] of PathInfo) : Nil
      prefix_segments = outer_segments.dup
      block_kinds = [] of Symbol
      pending_params = [] of String
      params_block_depth = 0
      last_endpoints = [] of Endpoint
      lines = content.lines
      # Statements as {text, source line index}; loop unrolling repeats lines.
      stmts = expand_grape_loops(lines.map_with_index { |text, i| {text, i} })
      skip_through = -1

      stmts.each_with_index do |(raw_line, index), pos|
        next if pos <= skip_through
        line = Noir::RubyCalleeExtractor.strip_comment(raw_line, preserve_strings: true)
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?('#')

        # Block structure is counted with string interiors blanked, so a
        # `do`/`end` in `desc 'what to do'` opens or closes nothing.
        structure = Noir::RubyCalleeExtractor.strip_comment(stripped, preserve_strings: false)
        if params_block_depth > 0
          # Grape allows nested validation blocks (`requires :x, type: Hash do
          # ... end`), so the params block closes only when depth returns to 0.
          # A plain boolean let the first inner `end` close it early, leaking the
          # remaining `end`(s) to the main parser, which then popped the
          # enclosing namespace/resource prefix frame.
          if grape_end?(structure)
            params_block_depth -= 1
            next if params_block_depth <= 0
          else
            params_block_depth += ruby_do_block_open_delta(structure)
            stripped.scan(/(?:requires|optional)\s+[:\'"]([\w]+)[\'"]?/) do |m|
              pending_params << m[1] if m.size > 1
            end
          end
          next
        end

        # Join a statement whose options continue on the following lines;
        # its `do` (where callees start) is on the last of them.
        do_index = index
        if stripped.ends_with?(',') && stripped.matches?(GRAPE_CONTINUED_DSL)
          last = pos
          while stripped.ends_with?(',') && last + 1 < stmts.size && last - pos < MAX_CONTINUATION
            last += 1
            piece = Noir::RubyCalleeExtractor.strip_comment(stmts[last][0], preserve_strings: true).strip
            stripped = "#{stripped} #{piece}" unless piece.empty?
          end
          skip_through = last
          do_index = stmts[last][1]
          structure = Noir::RubyCalleeExtractor.strip_comment(stripped, preserve_strings: false)
        end

        if stripped == "params do" || stripped.starts_with?("params do")
          params_block_depth = 1
          next
        end

        if m = stripped.match(/^(?:prefix|route_prefix)\s+['":]([\w\/]+)['"]?/)
          class_prefix = m[1].to_s
          next
        end

        if stripped.starts_with?("version") && (v = grape_path_version(stripped))
          version_prefix = v
          next
        end

        if m = stripped.match(GRAPE_PREFIX_LITERAL)
          prefix_segments << m[1].to_s
          block_kinds << :prefix
          next
        end

        if m = stripped.match(GRAPE_PREFIX_EXPR)
          prefix_segments << "{#{m[1]}}"
          block_kinds << :prefix
          next
        end

        if (m = stripped.match(GRAPE_INCLUDE)) && (concern = resolve_grape_concern(m[1])) &&
           concern != path && include_sites.none?(&.path.==(concern)) && include_sites.size < 4
          @used_concerns_mutex.synchronize { @used_concerns << concern }
          sites = include_sites + [PathInfo.new(path, index + 1)]
          process_file(concern, ruby_source(concern), include_callee, mount_prefix, class_prefix, version_prefix, prefix_segments, sites)
          next
        end

        if m = stripped.match(/^route_param\s+(?::(\w+)|['"]([^'"]+)['"])(?:\s*,[^#]*?)?\s*do\b/)
          name = (m[1]? || m[2]?).to_s
          unless name.empty?
            prefix_segments << "{#{name}}"
            block_kinds << :prefix
            next
          end
        end

        verb_handled = false
        if route_spec = parse_grape_route_call(stripped)
          route_methods, route_paths = route_spec
          last_endpoints = emit_grape_endpoints(
            path, lines, index, do_index, include_callee,
            mount_prefix, class_prefix, version_prefix, prefix_segments,
            include_sites, pending_params, route_methods, route_paths
          )
          pending_params.clear
          block_kinds << :other unless structure.match(/\bend\b/)
          verb_handled = true
        end

        unless verb_handled
          GRAPE_VERBS.each do |verb|
            # Cheap prefix gate before the (precompiled) anchored regexes:
            # skips the regex work entirely for the vast majority of lines
            # that don't open with a verb keyword.
            next unless stripped.starts_with?(verb)
            next if stripped.size > verb.size && (stripped[verb.size].alphanumeric? || stripped[verb.size] == '_')

            if m = stripped.match(GRAPE_VERB_WITH_PATH[verb])
              raw_match = (m[1]? || "").to_s
              raw_path = grape_literal_or_param_path(raw_match)
              last_endpoints = emit_grape_endpoints(
                path, lines, index, do_index, include_callee,
                mount_prefix, class_prefix, version_prefix, prefix_segments,
                include_sites, pending_params, [verb.upcase], [raw_path]
              )
              pending_params.clear
              block_kinds << :other unless structure.match(/\bend\b/)
              verb_handled = true
              break
            end

            if m = stripped.match(GRAPE_VERB_BARE_DO[verb])
              last_endpoints = emit_grape_endpoints(
                path, lines, index, do_index, include_callee,
                mount_prefix, class_prefix, version_prefix, prefix_segments,
                include_sites, pending_params, [verb.upcase], [""]
              )
              pending_params.clear
              block_kinds << :other unless structure.match(/\bend\b/)
              verb_handled = true
              break
            end
          end
        end

        next if verb_handled

        unless last_endpoints.empty?
          # Require a symbol (`:name`) or string (`'name'`/`"name"`) key.
          # The old `['"]?:?` made both optional, so a bare-variable
          # subscript like `headers[key]` (where `key` is a local) was
          # mis-captured as a literal header named `key`.
          line.scan(/\bparams\[\s*(?::([\w-]+)|['"]([\w-]+)['"])\s*\]/) do |match|
            next unless ruby_code_position?(line, match.byte_begin(0))

            name = (match[1]? || match[2]?).to_s
            next if name.empty?
            last_endpoints.each { |le| push_grape_param(le, Param.new(name, "", "query")) }
          end
          line.scan(/\bheaders\[\s*(?::([\w-]+)|['"]([\w-]+)['"])\s*\]/) do |match|
            next unless ruby_code_position?(line, match.byte_begin(0))

            name = (match[1]? || match[2]?).to_s
            next if name.empty?
            last_endpoints.each { |le| push_grape_param(le, Param.new(name, "", "header")) }
          end
          line.scan(/\bcookies\[\s*(?::([\w-]+)|['"]([\w-]+)['"])\s*\]/) do |match|
            next unless ruby_code_position?(line, match.byte_begin(0))

            name = (match[1]? || match[2]?).to_s
            next if name.empty?
            last_endpoints.each { |le| push_grape_param(le, Param.new(name, "", "cookie")) }
          end
        end

        closes = grape_end?(structure)
        if closes
          popped = block_kinds.pop?
          if popped == :prefix && !prefix_segments.empty?
            prefix_segments.pop
          end
        end

        # `end.each do |x|` closes one block and opens the next.
        if ruby_do_block_open_delta(closes ? structure.sub(/\Aend\s*(?=\.)/, "") : structure) > 0
          block_kinds << :other
        end
      end
    end

    private def emit_grape_endpoints(path : String, lines : Array(String), index : Int32, do_index : Int32,
                                     include_callee : Bool, mount_prefix : String, class_prefix : String,
                                     version_prefix : String, prefix_segments : Array(String),
                                     include_sites : Array(PathInfo), pending_params : Array(String),
                                     methods : Array(String), raw_paths : Array(String)) : Array(Endpoint)
      emitted = [] of Endpoint
      raw_paths.each do |raw_path|
        ep_path = build_path(mount_prefix, class_prefix, version_prefix, prefix_segments, raw_path)
        path_params = extract_path_params(ep_path)

        methods.each do |http_method|
          details = Details.new(PathInfo.new(path, index + 1))
          include_sites.each { |site| details.add_path(site) }
          endpoint = Endpoint.new(ep_path, http_method, details)

          path_params.each do |param_name|
            endpoint.push_param(Param.new(param_name, "", "path"))
          end

          pending_params.each do |param_name|
            next if raw_path.includes?(":#{param_name}")
            endpoint.push_param(Param.new(param_name, "", declared_param_type(http_method.downcase)))
          end

          attach_do_block_callees(endpoint, lines, do_index, path) if include_callee
          @result << endpoint
          emitted << endpoint
        end
      end
      emitted
    end

    # Parse Grape's `route <methods>[, <path>][, opts...] do`: accepts `:any`,
    # a single verb symbol/string, `%w[...]`/`%i[...]`, or `["PUT", "PATCH"]`.
    private def parse_grape_route_call(stripped : String) : Tuple(Array(String), Array(String))?
      return unless m = stripped.match(/\Aroute(?:\s+|\s*\()(.+?)\s*\bdo\b/)
      args_text = m[1].strip
      args_text = args_text[0...-1].strip if stripped.starts_with?("route(") && args_text.ends_with?(')')
      args = Noir::TopLevelSplit.split(args_text, ',', GRAPE_ARGS)
      return if args.empty?

      methods = parse_grape_route_methods(args[0])
      return if methods.empty?

      raw_paths = [""]
      if path_arg = args[1]?
        unless path_arg.matches?(/\A(?:\w+:|['":]\w+['"]?\s*=>)/)
          parsed = parse_grape_route_paths(path_arg)
          if path_arg.strip.starts_with?('%')
            return if parsed.empty?
            raw_paths = parsed
          else
            raw_paths = parsed unless parsed.empty?
          end
        end
      end
      {methods, raw_paths}
    end

    private def parse_grape_route_methods(expr : String) : Array(String)
      token = expr.strip
      if token.starts_with?('%')
        values = grape_percent_array_values(token)
        return [] of String unless values
        return values.map { |method| normalize_grape_route_method(method) }.uniq!
      end
      if token.starts_with?('[') && token.ends_with?(']')
        return token[1...-1].split(',').compact_map do |item|
          item = item.strip
          next if item.empty?
          normalize_grape_route_method(item)
        end.uniq!
      end
      norm = normalize_grape_route_method(token)
      norm.empty? ? [] of String : [norm]
    end

    private def normalize_grape_route_method(raw : String) : String
      cleaned = raw.strip.gsub(/['"]/, "").lchop(':').upcase
      cleaned == "*" ? "ANY" : cleaned
    end

    private def parse_grape_route_paths(expr : String) : Array(String)
      token = expr.strip
      if token.starts_with?('%')
        values = grape_percent_array_values(token)
        return [] of String unless values
        return values.map { |path| grape_literal_or_param_path(path) }
      end
      if token.starts_with?('[') && token.ends_with?(']')
        return token[1...-1].split(',').compact_map do |item|
          item = item.strip
          next if item.empty?
          grape_literal_or_param_path(item)
        end
      end
      [grape_literal_or_param_path(token)]
    end

    # Grape's verb and path lists are Ruby `%w`/`%i` arrays. Don't reinterpret
    # another percent literal (especially `%r{...}`) as a list of route verbs
    # or paths, and require its closing delimiter to match the opener.
    private def grape_percent_array_values(token : String) : Array(String)?
      return if token.bytesize < 3
      kind = token.byte_at(1).unsafe_chr
      return unless kind.in?('i', 'w')
      literal = ruby_percent_literal_body(token, 0, kind)
      return unless literal && literal[1] == token.bytesize - 1
      literal[0].split(/\s+/).reject(&.empty?)
    end

    # Grape accepts the route path as a bare Ruby symbol (`get :status`,
    # `delete :test`) or a string (`get '/users/:id'`). A symbol is
    # stringified to a LITERAL segment — `/status`, `/test` — while a
    # `:name` token inside a string is a dynamic param. Quote-stripping
    # alone erased that distinction, so the common `delete :test` idiom
    # surfaced as the bogus param route `/{test}` instead of `/test`.
    # Drop the leading colon of the symbol form so `build_path` keeps it
    # literal; leave the string form (and any in-path `:params`) intact.
    private def grape_literal_or_param_path(raw_match : String) : String
      literal_symbol = raw_match.starts_with?(':')
      path = raw_match.gsub(/['"]/, "")
      literal_symbol ? path.lchop(':') : path
    end

    # `params do; requires :x; end` declares the request's params; Grape reads
    # them from the query string on a bodyless verb and the body otherwise.
    private def declared_param_type(verb : String) : String
      verb.in?("get", "head", "delete") ? "query" : "json"
    end

    private def push_grape_param(endpoint : Endpoint, param : Param)
      return if param.param_type == "query" && endpoint.params.any? { |existing| existing.name == param.name && existing.param_type == "path" }
      # A `params do; requires :x; end` block already declared `:x` as a json
      # body param; a later `params[:x]` read in the handler body must not
      # re-add it as a separate `query` param. The declared type wins.
      return if param.param_type == "query" && endpoint.params.any? { |existing| existing.name == param.name && existing.param_type == "json" }
      endpoint.push_param(param)
    end

    private def grape_path_version(line : String) : String?
      return unless m = line.match(GRAPE_VERSION_DECL)
      return if m[1].matches?(GRAPE_VERSION_NOT_PATH)
      parse_first_grape_version(m[1])
    end

    private def parse_first_grape_version(args : String) : String
      if m = args.match(/['"]([^'"]+)['"]/)
        return m[1]
      end
      if m = args.match(/:(\w+)/)
        return m[1]
      end
      ""
    end

    private def build_path(mount_prefix : String, class_prefix : String, version_prefix : String, prefix_segments : Array(String), raw : String) : String
      parts = [] of String
      parts << mount_prefix unless mount_prefix.empty?
      parts << class_prefix unless class_prefix.empty?
      parts << version_prefix unless version_prefix.empty?
      prefix_segments.each { |s| parts << s }
      unless raw.empty?
        cleaned = raw.starts_with?('/') ? raw[1..] : raw
        parts << cleaned unless cleaned.empty?
      end
      joined = parts.reject(&.empty?).join("/")
      path = joined.empty? ? "/" : "/#{joined}"
      # A `#{var}` no static loop resolved never matches a request as
      # written; it is a runtime segment, like `:var`.
      path.gsub(/#\{\s*([a-zA-Z_]\w*)[^}]*\}/) { "{#{$~[1]}}" }.gsub(/:([a-zA-Z_][\w]*)/) { "{#{$~[1]}}" }
    end

    # `end`, and chained closers such as `end.compact` or `end)`.
    private def grape_end?(stripped : String) : Bool
      stripped.matches?(/\Aend(?![\w?!:])/)
    end

    # Unrolls `.each do |var|` over a literal list into one copy of its body
    # per value, substituting `#{var}` and a bare `resource var` (Rails'
    # `expand_static_loops` does the same for routes.rb). Copies keep the
    # source line they came from.
    private def expand_grape_loops(stmts : Array({String, Int32}), depth : Int32 = 0) : Array({String, Int32})
      return stmts if depth > MAX_LOOP_DEPTH
      return stmts unless stmts.any? { |(text, _)| text.includes?(".each") && text.matches?(GRAPE_LOOP_OPENER) }

      result = [] of {String, Int32}
      pos = 0
      while pos < stmts.size
        text = stmts[pos][0]
        m = text.includes?(".each") ? text.match(GRAPE_LOOP_OPENER) : nil
        values = m.try { |md| grape_loop_values(md[1]) }
        if m.nil? || values.nil? || values.size > MAX_LOOP_VALUES || result.size > MAX_LOOP_OUTPUT
          result << stmts[pos]
          pos += 1
          next
        end

        open = 1
        cursor = pos + 1
        body = [] of {String, Int32}
        while cursor < stmts.size
          inner = Noir::RubyCalleeExtractor.strip_comment(stmts[cursor][0]).strip
          if grape_end?(inner)
            open -= 1
            break if open == 0
          else
            open += ruby_do_block_open_delta(inner)
          end
          body << stmts[cursor]
          cursor += 1
        end

        expanded = expand_grape_loops(body, depth + 1)
        loop_var = m[2]
        values.each do |value|
          break if result.size > MAX_LOOP_OUTPUT
          plural = Noir::RubyInflector.pluralize(value)
          expanded.each do |(line, origin)|
            line = line.gsub(GRAPE_LOOP_INTERPOLATION_RE) do |original, md|
              next original unless md[1] == loop_var
              md[2]? == "pluralize" ? plural : value
            end
            line = line.sub(GRAPE_LOOP_PREFIX_RE) do |original, md|
              next original unless md[2] == loop_var
              "#{md[1]}'#{md[3]? == "pluralize" ? plural : value}'"
            end
            result << {line, origin}
          end
        end
        pos = cursor + 1 # past the loop's `end`
      end
      result
    end

    # The literal values a loop receiver yields to its first block variable:
    # `%w[a b]`/`%i[a b]` words, a `[:a, "b"]` array of literals, or a hash
    # literal's keys. Nil when any element is not a literal.
    private def grape_loop_values(receiver : String) : Array(String)?
      return receiver[3...-1].split(/\s+/).reject(&.empty?) if receiver.starts_with?('%')
      if receiver.starts_with?('{')
        keys = receiver.scan(/(?:\{|,)\s*(?:['"]([\w-]+)['"]\s*=>|:(\w+)\s*=>|(\w+):\s)/).map { |k| (k[1]? || k[2]? || k[3]?).to_s }
        return keys.empty? ? nil : keys
      end
      values = [] of String
      receiver[1...-1].split(',').each do |item|
        item = item.strip
        next if item.empty?
        md = item.match(/\A(?::(\w+)|'([\w\/-]*)'|"([\w\/-]*)")\z/)
        return unless md
        values << (md[1]? || md[2]? || md[3]?).to_s
      end
      values.empty? ? nil : values
    end

    private def extract_path_params(raw : String) : Array(String)
      names = Noir::URLPath.names(raw, Noir::URLPath::COLON_IDENT)
      Noir::URLPath.each_name(raw, Noir::URLPath::BRACE_IDENT, /\*([A-Za-z_]\w*)/) do |name|
        names << name unless names.includes?(name)
      end
      names
    end
  end
end
