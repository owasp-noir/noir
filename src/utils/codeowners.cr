require "../models/code_locator"
require "../models/code_ownership"
require "../models/endpoint"
require "./dir_listing"
require "./path_scope"
require "./text_file"

module Noir
  # Resolves endpoint owners locally from a repository's GitHub CODEOWNERS file.
  #
  # Follows GitHub's file location precedence (`.github/CODEOWNERS`,
  # `CODEOWNERS`, `docs/CODEOWNERS`), 3 MB file size limit, case-sensitive
  # path matching and last-matching-rule-wins semantics (including rules with
  # no owners that clear ownership).
  module CodeOwners
    extend self

    # GitHub CODEOWNERS search order, relative to the repository root.
    FILE_PATHS = [
      ".github/CODEOWNERS",
      "CODEOWNERS",
      "docs/CODEOWNERS",
    ]

    # GitHub ignores CODEOWNERS files of 3 MB or more.
    MAX_FILE_SIZE = 3_i64 * 1024 * 1024

    # GitHub username (`@user`), team (`@org/team`), or email (`user@example.com`).
    private OWNER_PATTERN = /\A(?:@[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?(?:\/[A-Za-z0-9](?:[A-Za-z0-9._-]*[A-Za-z0-9])?)?|[^\s@]+@[^\s@]+\.[^\s@]+)\z/

    struct Rule
      getter pattern : String
      getter owners : Array(String)
      getter regex : Regex

      def initialize(@pattern : String, @owners : Array(String), @regex : Regex)
      end

      def matches?(relative_path : String) : Bool
        !@regex.match(relative_path).nil?
      end
    end

    class Ruleset
      getter source : String
      getter rules : Array(Rule)

      def initialize(@source : String, @rules : Array(Rule))
      end

      # Returns the last matching rule's ownership for a repository-relative
      # POSIX path, or nil when no rule matches or the winning rule clears
      # ownership (has no owners).
      def match_path(relative_path : String) : CodeOwnership?
        normalized = normalize_relative_path(relative_path)
        return if normalized.empty?

        matched : Rule? = nil
        @rules.each do |rule|
          matched = rule if rule.matches?(normalized)
        end

        return unless matched
        return if matched.owners.empty?

        CodeOwnership.new(
          path: normalized,
          owners: matched.owners.dup,
          pattern: matched.pattern,
          source: @source,
        )
      end

      private def normalize_relative_path(path : String) : String
        normalized = {% if flag?(:windows) %}
                       path.gsub('\\', '/')
                     {% else %}
                       path
                     {% end %}
        normalized = normalized.lstrip('/')
        normalized.rstrip('/')
      end
    end

    # Parses CODEOWNERS text into a Ruleset. Lines with invalid syntax (such as
    # `!` negations, `\#` escaped leading hashes, `[...]` character ranges or
    # malformed owner tokens) are skipped, matching GitHub's behavior.
    def parse(content : String, source : String = "CODEOWNERS") : Ruleset
      rules = [] of Rule
      Noir::TextFile.strip_utf8_bom(content).each_line(chomp: true) do |raw_line|
        if rule = parse_line(raw_line)
          rules << rule
        end
      end
      Ruleset.new(source, rules)
    end

    # Discovers and loads the winning CODEOWNERS file under `repo_root` using
    # GitHub's precedence order. Returns nil when the repository has no
    # CODEOWNERS file (or when the winning file is a symlink, exceeds GitHub's
    # size limit, or cannot be read).
    def load_for_root(repo_root : String) : Ruleset?
      normalized_root = Noir::PathScope.normalize_root(repo_root)
      listings = {} of String => {Hash(String, Noir::DirListing::Entry), Bool}

      FILE_PATHS.each do |relative|
        status, info = resolve_candidate_entry(normalized_root, relative, listings)
        case status
        when :missing, :non_file
          next
        when :symlink, :unreadable
          # First exact-named CODEOWNERS file wins precedence even if symlinked
          # or unreadable, so we never silently fall back to a lower-precedence file.
          return
        when :file
          return unless info
          return if info.size >= MAX_FILE_SIZE

          candidate = File.join(normalized_root, relative)
          content = begin
            CodeLocator.instance.read_source(candidate, allow_unregistered: true)
          rescue File::Error | IO::Error
            nil
          end
          return unless content
          return parse(content, relative)
        end
      end
      nil
    end

    # Walks each path component of a CODEOWNERS candidate under `normalized_root`:
    # - Requires exact on-disk spelling on every component so case-insensitive
    #   filesystems (macOS/Windows) do not match `.github/codeowners` or `.GitHub/`.
    # - Skips candidates beneath symlinked parent directories (`.github -> config`,
    #   `docs -> other`) to match Git tree semantics.
    # - Stops precedence when the exact-named final entry is itself a symlink.
    private def resolve_candidate_entry(
      normalized_root : String,
      relative : String,
      listings : Hash(String, {Hash(String, Noir::DirListing::Entry), Bool}),
    ) : {Symbol, File::Info?}
      parts = relative.split('/')
      current = normalized_root

      parts.each_with_index do |segment, idx|
        candidate = File.join(current, segment)
        raw_info = File.info?(candidate, follow_symlinks: false)
        return {:missing, nil} unless raw_info

        entries, list_failed = listings[current] ||= begin
          listing = Noir::DirListing.list(current)
          map = {} of String => Noir::DirListing::Entry
          listing.entries.each { |entry| map[entry.name] = entry }
          {map, !listing.error.nil?}
        end

        info = if list_failed
                 unless raw_info.symlink?
                   real = safe_realpath(candidate)
                   return {:missing, nil} unless real && File.basename(real) == segment
                 end
                 raw_info
               else
                 entry = entries[segment]?
                 return {:missing, nil} unless entry
                 entry.info
               end

        if idx == parts.size - 1
          return {:unreadable, nil} unless info
          return {:symlink, info} if info.symlink?
          return {:non_file, info} unless info.file?
          return {:file, info}
        else
          return {:missing, nil} if info.nil? || info.symlink? || !info.directory?
          current = candidate
        end
      end

      {:missing, nil}
    end

    # Finds the repository root for a scan base path:
    # 1. Uses `root_override` when supplied (e.g. a `--diff-ref` snapshot tree).
    # 2. Resolves symlinks on the scan base first (matching `git -C <dir> rev-parse`)
    #    and walks upward to the nearest `.git` marker.
    # 3. Falls back to the resolved scan base directory outside a git repository.
    def resolve_repository_root(base_path : String, root_override : String? = nil) : String
      if override = root_override
        return Noir::PathScope.normalize_root(override)
      end

      expanded = Noir::PathScope.normalize_root(base_path)
      start_dir = File.directory?(expanded) ? expanded : File.dirname(expanded)
      resolved_dir = safe_realpath(start_dir) || start_dir
      find_git_root(resolved_dir) || resolved_dir
    end

    # Populates `endpoint.ownership` for each endpoint whose source locations
    # match a rule in the owning repository's CODEOWNERS file.
    def apply(endpoints : Array(Endpoint), base_paths : Array(String), *, root_override : String? = nil) : Array(Endpoint)
      return endpoints if endpoints.empty?

      roots_by_base = {} of String => String
      rulesets_by_root = {} of String => Ruleset?
      normalized_override = root_override.try { |override| Noir::PathScope.normalize_root(override) }

      if override = normalized_override
        rulesets_by_root[override] = load_for_root(override)
      else
        base_paths.each do |base|
          root = resolve_repository_root(base)
          roots_by_base[base] = root
          rulesets_by_root[root] = load_for_root(root) unless rulesets_by_root.has_key?(root)
        end
      end

      if rulesets_by_root.values.all?(Nil)
        return endpoints.map! do |endpoint|
          endpoint.ownership = nil
          endpoint
        end
      end

      real_roots = {} of String => String
      rulesets_by_root.each_key do |root|
        real_roots[root] = safe_realpath(root) || root
      end

      fallback_roots = roots_by_base.values.uniq!.sort_by! { |candidate| -candidate.bytesize }

      endpoints.map! do |endpoint|
        matches = resolve_endpoint(endpoint, base_paths, roots_by_base, fallback_roots, real_roots, rulesets_by_root, normalized_override)
        endpoint.ownership = matches.empty? ? nil : matches
        endpoint
      end
    end

    private def resolve_endpoint(
      endpoint : Endpoint,
      base_paths : Array(String),
      roots_by_base : Hash(String, String),
      fallback_roots : Array(String),
      real_roots : Hash(String, String),
      rulesets_by_root : Hash(String, Ruleset?),
      normalized_override : String?,
    ) : Array(CodeOwnership)
      matches = [] of CodeOwnership
      seen_keys = Set({String, String}).new

      source_paths_for(endpoint).each do |raw_path|
        resolved = repository_relative_path(raw_path, base_paths, roots_by_base, fallback_roots, real_roots, normalized_override)
        next unless resolved
        repo_root, rel_path = resolved
        next unless seen_keys.add?({repo_root, rel_path})

        ruleset = rulesets_by_root[repo_root]?
        next unless ruleset

        if ownership = ruleset.match_path(rel_path)
          matches << ownership
        end
      end

      matches
    end

    # Collects candidate source file paths for an endpoint in deterministic order:
    # route declarations first, then resolved handler definition/dispatch files.
    private def source_paths_for(endpoint : Endpoint) : Array(String)
      paths = [] of String
      endpoint.details.code_paths.each do |info|
        paths << info.path unless info.path.empty?
      end
      if handler = endpoint.handler
        if path = handler.path
          paths << path unless path.empty?
        end
        if dispatch = handler.dispatch_path
          paths << dispatch unless dispatch.empty?
        end
        if others = handler.other_locations
          others.each do |location|
            if path = location.path
              paths << path unless path.empty?
            end
            if dispatch = location.dispatch_path
              paths << dispatch unless dispatch.empty?
            end
          end
        end
      end
      paths
    end

    private def repository_relative_path(
      raw_path : String,
      base_paths : Array(String),
      roots_by_base : Hash(String, String),
      fallback_roots : Array(String),
      real_roots : Hash(String, String),
      normalized_override : String?,
    ) : {String, String}?
      expanded = Noir::PathScope.expand(raw_path)

      if override = normalized_override
        rel = relative_under_root(expanded, override, real_roots[override]? || override)
        return {override, rel} if rel
        return
      end

      owning_base = if base_paths.size <= 1
                      base_paths.first?
                    else
                      Noir::PathScope.longest_base(expanded, base_paths)
                    end

      if owning_base && (owning_root = roots_by_base[owning_base]?)
        if rel = relative_under_root(expanded, owning_root, real_roots[owning_root]? || owning_root)
          return {owning_root, rel}
        end
      end

      # Fall back across known repository roots (longest first) when a resolved
      # handler lives outside the narrow scan base or behind a symlinked base.
      fallback_roots.each do |candidate|
        if rel = relative_under_root(expanded, candidate, real_roots[candidate]? || candidate)
          return {candidate, rel}
        end
      end

      nil
    end

    private def relative_under_root(expanded_path : String, normalized_root : String, real_root : String) : String?
      if real_path = resolve_realpath_or_ancestor(expanded_path)
        return lexical_relative(real_path, real_root)
      end

      lexical_relative(expanded_path, normalized_root)
    end

    private def resolve_realpath_or_ancestor(expanded_path : String) : String?
      if real = safe_realpath(expanded_path)
        return real
      end

      suffix = [] of String
      current = expanded_path
      loop do
        parent = File.dirname(current)
        return if parent == current
        suffix << File.basename(current)
        current = parent
        if real = safe_realpath(current)
          return suffix.reverse.reduce(real) { |acc, part| File.join(acc, part) }
        end
      end
    end

    private def lexical_relative(expanded_path : String, normalized_root : String) : String?
      return unless Noir::PathScope.under_normalized_root?(expanded_path, normalized_root)
      return if expanded_path == normalized_root

      # `under_normalized_root?` verifies `expanded_path` begins with
      # `normalized_root` at a byte boundary, so `byte_slice` stays exact even
      # when repository checkout paths contain multi-byte UTF-8 characters.
      relative = expanded_path.byte_slice(normalized_root.bytesize).lchop('/')
      {% if flag?(:windows) %}
        relative = relative.gsub('\\', '/')
      {% end %}
      relative.empty? ? nil : relative
    end

    private def safe_realpath(path : String) : String?
      Noir::PathScope.normalize_root(File.realpath(path))
    rescue File::Error | IO::Error
      nil
    end

    private def find_git_root(start_dir : String) : String?
      current = start_dir
      loop do
        return current if File.exists?(File.join(current, ".git"))
        parent = File.dirname(current)
        return if parent == current
        current = parent
      end
    end

    private def parse_line(raw_line : String) : Rule?
      line = raw_line.rchop('\r').lstrip(" \t")
      return if line.empty? || line.starts_with?('#')

      raw_pattern_builder = String::Builder.new
      match_pattern_builder = String::Builder.new
      i = 0
      bytesize = line.bytesize

      while i < bytesize
        byte = line.byte_at(i)
        if byte == '\\'.ord
          # GitHub CODEOWNERS does not support escaping a leading `#`.
          return if i == 0 && i + 1 < bytesize && line.byte_at(i + 1) == '#'.ord
          if i + 1 < bytesize && line.byte_at(i + 1) == '\\'.ord
            raw_pattern_builder.write_byte('\\'.ord.to_u8)
            raw_pattern_builder.write_byte('\\'.ord.to_u8)
            match_pattern_builder.write_byte('\\'.ord.to_u8)
            match_pattern_builder.write_byte('\\'.ord.to_u8)
            i += 2
            next
          end
          if i + 1 < bytesize && line.byte_at(i + 1) == ' '.ord
            raw_pattern_builder.write_byte('\\'.ord.to_u8)
            raw_pattern_builder.write_byte(' '.ord.to_u8)
            match_pattern_builder.write_byte(' '.ord.to_u8)
            i += 2
            next
          end
          raw_pattern_builder.write_byte(byte)
          match_pattern_builder.write_byte(byte)
          i += 1
        elsif byte == ' '.ord || byte == '\t'.ord || byte == '#'.ord
          break
        else
          raw_pattern_builder.write_byte(byte)
          match_pattern_builder.write_byte(byte)
          i += 1
        end
      end

      raw_pattern = raw_pattern_builder.to_s
      match_pattern = match_pattern_builder.to_s
      return if match_pattern.empty?
      return if unsupported_pattern?(match_pattern)

      rest = line.byte_slice(i)
      if comment_idx = rest.index('#')
        rest = rest[0...comment_idx]
      end

      owners = [] of String
      rest.split do |token|
        next if token.empty?
        return unless valid_owner?(token)
        owners << token unless owners.includes?(token)
      end

      regex = compile_pattern(match_pattern)
      return unless regex

      Rule.new(raw_pattern, owners, regex)
    end

    private def unsupported_pattern?(pattern : String) : Bool
      pattern.starts_with?('!') || pattern.includes?('[') || pattern.includes?(']')
    end

    private def valid_owner?(token : String) : Bool
      !OWNER_PATTERN.match(token).nil?
    end

    private def compile_pattern(pattern : String) : Regex?
      dir_only = pattern.ends_with?('/')
      trimmed = dir_only ? pattern.rchop('/') : pattern
      return if trimmed.empty?

      anchored = trimmed.includes?('/')
      body = trimmed.starts_with?('/') ? trimmed.lchop('/') : trimmed
      return if body.empty?

      raw_segments = body.split('/')
      return if raw_segments.any?(&.empty?)

      # Collapse consecutive `**` segments to avoid redundant backtracking.
      segments = [] of String
      raw_segments.each do |segment|
        next if segment == "**" && segments.last? == "**"
        segments << segment
      end

      last = segments.last
      ends_with_double_star = (last == "**")
      last_has_wildcard = !ends_with_double_star && (last.includes?('*') || last.includes?('?'))

      regex_str = String.build do |io|
        io << "\\A"
        io << "(?:.+/)?" if !anchored && segments.first != "**"

        segments.each_with_index do |segment, idx|
          is_last = idx == segments.size - 1
          if segment == "**"
            io << if is_last
              dir_only ? ".+/.+" : ".+"
            else
              "(?:.+/)?"
            end
          else
            io << compile_segment(segment)
            io << "/" unless is_last
          end
        end

        if ends_with_double_star
          # Already ends with `.+`.
        elsif dir_only
          io << "/.+"
        elsif last_has_wildcard
          # Wildcard in the final segment (e.g. `docs/*`, `/*`, `*.js`)
          # matches only files at that level, not nested subdirectories.
        else
          # Literal path without trailing slash (e.g. `/apps/github`, `**/logs`)
          # matches both the exact file and everything under that directory.
          io << "(?:/.*)?"
        end

        io << "\\z"
      end

      Regex.new(regex_str)
    rescue ArgumentError
      nil
    end

    private def compile_segment(segment : String) : String
      return "[^/]+" if segment == "*"

      prev_star = false
      String.build do |io|
        segment.each_char do |ch|
          case ch
          when '*'
            next if prev_star
            io << "[^/]*"
            prev_star = true
          when '?'
            io << "[^/]"
            prev_star = false
          else
            io << Regex.escape(ch.to_s)
            prev_star = false
          end
        end
      end
    end
  end
end
