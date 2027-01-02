require "../models/code_locator"
require "../models/code_ownership"
require "../models/endpoint"
require "./path_scope"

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
      def match(relative_path : String) : CodeOwnership?
        normalized = normalize_relative_path(relative_path)
        return nil if normalized.empty?

        matched : Rule? = nil
        @rules.each do |rule|
          matched = rule if rule.matches?(normalized)
        end

        return nil unless matched
        return nil if matched.owners.empty?

        CodeOwnership.new(
          path: normalized,
          owners: matched.owners.dup,
          pattern: matched.pattern,
          source: @source,
        )
      end

      private def normalize_relative_path(path : String) : String
        normalized = path.gsub('\\', '/')
        normalized = normalized.lstrip('/')
        normalized.rstrip('/')
      end
    end

    # Parses CODEOWNERS text into a Ruleset. Lines with invalid syntax (such as
    # `!` negations, `\#` escaped leading hashes, `[...]` character ranges or
    # malformed owner tokens) are skipped, matching GitHub's behavior.
    def parse(content : String, source : String = "CODEOWNERS") : Ruleset
      rules = [] of Rule
      content.each_line(chomp: true) do |raw_line|
        if rule = parse_line(raw_line)
          rules << rule
        end
      end
      Ruleset.new(source, rules)
    end

    # Discovers and loads the winning CODEOWNERS file under `repo_root` using
    # GitHub's precedence order. Returns nil when the repository has no
    # CODEOWNERS file (or when the winning file exceeds GitHub's size limit or
    # cannot be read).
    def load_for_root(repo_root : String) : Ruleset?
      normalized_root = Noir::PathScope.normalize_root(repo_root)
      FILE_PATHS.each do |relative|
        candidate = File.join(normalized_root, relative)
        info = File.info?(candidate)
        next unless info && info.file?

        # First existing CODEOWNERS file wins precedence even if oversized or
        # unreadable, so we never silently fall back to a lower-precedence file.
        return nil if info.size >= MAX_FILE_SIZE

        content = begin
          CodeLocator.instance.read_source(candidate, allow_unregistered: true)
        rescue File::Error | IO::Error
          nil
        end
        return nil unless content
        return parse(content, relative)
      end
      nil
    end

    # Finds the repository root for a scan base path:
    # 1. Uses `root_override` when supplied (e.g. a `--diff-ref` snapshot tree).
    # 2. Walks upward from the scan base directory to the nearest `.git` marker.
    # 3. Falls back to the scan base directory itself outside a git repository.
    def resolve_repository_root(base_path : String, root_override : String? = nil) : String
      if override = root_override
        return Noir::PathScope.normalize_root(override)
      end

      expanded = Noir::PathScope.normalize_root(base_path)
      start_dir = File.directory?(expanded) ? expanded : File.dirname(expanded)
      find_git_root(start_dir) || start_dir
    end

    # Populates `endpoint.ownership` for each endpoint whose source locations
    # match a rule in the owning repository's CODEOWNERS file.
    def apply(endpoints : Array(Endpoint), base_paths : Array(String), *, root_override : String? = nil) : Array(Endpoint)
      return endpoints if endpoints.empty?

      roots_by_base = {} of String => String
      rulesets_by_root = {} of String => Ruleset?

      if override = root_override
        normalized_override = Noir::PathScope.normalize_root(override)
        rulesets_by_root[normalized_override] = load_for_root(normalized_override)
      else
        base_paths.each do |base|
          root = resolve_repository_root(base)
          roots_by_base[base] = root
          rulesets_by_root[root] = load_for_root(root) unless rulesets_by_root.has_key?(root)
        end
      end

      return endpoints if rulesets_by_root.values.all?(&.nil?)

      endpoints.map! do |endpoint|
        matches = resolve_endpoint(endpoint, base_paths, roots_by_base, rulesets_by_root, root_override)
        endpoint.ownership = matches.empty? ? nil : matches
        endpoint
      end
    end

    private def resolve_endpoint(
      endpoint : Endpoint,
      base_paths : Array(String),
      roots_by_base : Hash(String, String),
      rulesets_by_root : Hash(String, Ruleset?),
      root_override : String?,
    ) : Array(CodeOwnership)
      matches = [] of CodeOwnership
      seen_keys = Set({String, String}).new

      source_paths_for(endpoint).each do |raw_path|
        resolved = repository_relative_path(raw_path, base_paths, roots_by_base, root_override)
        next unless resolved
        repo_root, rel_path = resolved
        next unless seen_keys.add?({repo_root, rel_path})

        ruleset = rulesets_by_root[repo_root]?
        next unless ruleset

        if ownership = ruleset.match(rel_path)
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
      root_override : String?,
    ) : {String, String}?
      expanded = Noir::PathScope.expand(raw_path)

      if override = root_override
        root = Noir::PathScope.normalize_root(override)
        rel = relative_under_root(expanded, root)
        return {root, rel} if rel
        return nil
      end

      owning_base = if base_paths.size <= 1
                      base_paths.first?
                    else
                      Noir::PathScope.longest_base(expanded, base_paths)
                    end

      if owning_base && (root = roots_by_base[owning_base]?)
        if rel = relative_under_root(expanded, root)
          return {root, rel}
        end
      end

      # Fall back across known repository roots (longest first) when a resolved
      # handler lives outside the narrow scan base but inside the same repo.
      roots_by_base.values.uniq.sort_by! { |root| -root.bytesize }.each do |root|
        if rel = relative_under_root(expanded, root)
          return {root, rel}
        end
      end

      nil
    end

    private def relative_under_root(expanded_path : String, normalized_root : String) : String?
      return nil unless Noir::PathScope.under_normalized_root?(expanded_path, normalized_root)
      return nil if expanded_path == normalized_root

      relative = if normalized_root == "/"
                   expanded_path.lchop('/')
                 else
                   expanded_path[(normalized_root.bytesize + 1)..]
                 end
      {% if flag?(:windows) %}
        relative = relative.gsub('\\', '/')
      {% end %}
      relative.empty? ? nil : relative
    end

    private def find_git_root(start_dir : String) : String?
      current = start_dir
      loop do
        return current if File.exists?(File.join(current, ".git"))
        parent = File.dirname(current)
        return nil if parent == current
        current = parent
      end
    end

    private def parse_line(raw_line : String) : Rule?
      line = raw_line.rchop('\r')
      stripped = line.lstrip(" \t")
      return nil if stripped.empty? || stripped.starts_with?('#')

      pattern_builder = String::Builder.new
      i = 0
      bytesize = line.bytesize

      while i < bytesize
        byte = line.byte_at(i)
        if byte == '\\'.ord
          # GitHub CODEOWNERS does not support escaping a leading `#`.
          return nil if i == 0 && i + 1 < bytesize && line.byte_at(i + 1) == '#'.ord
          if i + 1 < bytesize && line.byte_at(i + 1) == ' '.ord
            pattern_builder.write_byte(' '.ord.to_u8)
            i += 2
            next
          end
          pattern_builder.write_byte(byte)
          i += 1
        elsif byte == ' '.ord || byte == '\t'.ord || byte == '#'.ord
          break
        else
          pattern_builder.write_byte(byte)
          i += 1
        end
      end

      pattern = pattern_builder.to_s
      return nil if pattern.empty?
      return nil if unsupported_pattern?(pattern)

      rest = line.byte_slice(i)
      if comment_idx = rest.index('#')
        rest = rest[0...comment_idx]
      end

      owners = [] of String
      rest.split do |token|
        next if token.empty?
        return nil unless valid_owner?(token)
        owners << token unless owners.includes?(token)
      end

      regex = compile_pattern(pattern)
      return nil unless regex

      Rule.new(pattern, owners, regex)
    end

    private def unsupported_pattern?(pattern : String) : Bool
      pattern.starts_with?('!') || pattern.includes?('[') || pattern.includes?(']')
    end

    private def valid_owner?(token : String) : Bool
      !OWNER_PATTERN.match(token).nil?
    end

    private def compile_pattern(pattern : String) : Regex?
      dir_only = pattern.ends_with?('/')
      trimmed = pattern.rstrip('/')
      return nil if trimmed.empty?

      anchored = trimmed.includes?('/')
      body = trimmed.lstrip('/')
      return nil if body.empty?

      raw_segments = body.split('/')
      return nil if raw_segments.any?(&.empty?)

      # Collapse consecutive `**` segments to avoid redundant backtracking.
      segments = [] of String
      raw_segments.each do |segment|
        next if segment == "**" && segments.last? == "**"
        segments << segment
      end

      last = segments.last
      ends_with_doublestar = (last == "**")
      last_has_wildcard = !ends_with_doublestar && (last.includes?('*') || last.includes?('?'))

      regex_str = String.build do |io|
        io << "\\A"
        io << "(?:.+/)?" if !anchored && segments.first != "**"

        segments.each_with_index do |segment, idx|
          is_last = idx == segments.size - 1
          if segment == "**"
            io << (is_last ? ".+" : "(?:.+/)?")
          else
            io << compile_segment(segment)
            io << "/" unless is_last
          end
        end

        if ends_with_doublestar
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
      String.build do |io|
        segment.each_char do |ch|
          case ch
          when '*'
            io << "[^/]*"
          when '?'
            io << "[^/]"
          else
            io << Regex.escape(ch.to_s)
          end
        end
      end
    end
  end
end
