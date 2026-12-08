require "../../../models/detector"
require "../../../models/code_locator"

module Detector::Specification
  class Nginx < Detector
    # Registers each Nginx config path in `CodeLocator`.
    #
    # `.conf` is by far the most common extension for Nginx fragments;
    # `.tmpl`/`.template` files are common in docker-gen and deployment
    # repositories that render Nginx configs from templates, `.j2` in Ansible
    # roles. Debian's `sites-available/<name>` vhosts carry no extension.
    detector_for "nginx", idempotent: false, extensions: %w[.conf .tmpl .template .j2],
      path_segments: %w[/sites-available/ /sites-enabled/]

    # Nginx permits a modifier glued to its argument, such as `location =/health`.
    LOCATION_RE = /^location\s+(?:(=|~\*|~|\^~)\s*)?(\S+)/
    # A `server` block whose locations all sit in `include`d files.
    SERVER_RE  = /^\s*server\s*(?:\{|$)/
    INCLUDE_RE = /^\s*include\s+\S+\s*;/
    # Whole-content necessary-condition guard for `nginx_shape?`: a line can
    # only match LOCATION_RE if "location" appears in the raw content — or
    # if a template action is spliced out of the middle of the word
    # (`loc{{x}}ation`), which the `\{\{` disjunct keeps on the slow path.
    # Comment stripping only truncates lines, so it can never assemble the
    # keyword (nor `include`, for INCLUDE_RE). Skips the per-line walk for
    # the vast majority of `.conf` / `.tmpl` files that carry no location
    # block.
    SHAPE_GUARD = /location|include|\{\{/

    JINJA_COMMENT_RE = /\{#.*?#\}/
    NGINX_EXTENSIONS = {".conf", ".tmpl", ".template", ".j2"}

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless nginx_file_in_scope?(filename)
      return false unless nginx_shape?(file_contents)

      CodeLocator.instance.push(Noir::LocatorKeys::NGINX_SPEC, filename)
      true
    end

    private def nginx_file_in_scope?(filename : String) : Bool
      ext = File.extname(filename).downcase
      return true if NGINX_EXTENSIONS.includes?(ext)
      rel = base_relative_path(filename)
      rel.includes?("/sites-available/") || rel.includes?("/sites-enabled/")
    end

    private def nginx_shape?(content : String) : Bool
      return false unless content_matches?(content, SHAPE_GUARD)

      # Include fragments often contain only `location` blocks, so scan
      # executable directives instead of requiring a top-level server/http block.
      server = includes = pending_location = false
      content.each_line do |raw|
        line = Nginx.strip_template_actions(Nginx.strip_comment(raw))
        stripped = line.strip
        next if stripped.empty?

        return true if pending_location && stripped.starts_with?('{')
        pending_location = false

        if (location = LOCATION_RE.match(stripped)) && !location[2].in?("=", "~", "~*", "^~", "{")
          target = location[2]
          tail = stripped[location.end(0)..].lstrip
          return true if target.ends_with?('{') || tail.starts_with?('{')
          pending_location = tail.empty? && !target.ends_with?(';')
        end
        server ||= line.matches?(SERVER_RE)
        includes ||= line.matches?(INCLUDE_RE)
      end
      server && includes
    end

    # Shared with `Analyzer::Specification::Nginx`.
    def self.strip_comment(line : String) : String
      # A Jinja `{# ... #}` comment goes whole: cutting at its `#` would leave
      # an unmatched `{`.
      line = line.gsub(JINJA_COMMENT_RE, "") if line.includes?("{#")
      previous = '\0'
      line.each_char_with_index do |ch, idx|
        if ch == '#' && (idx == 0 || previous.whitespace? || previous.in?(';', '{', '}'))
          return line[0...idx]
        end
        previous = ch
      end
      line
    end

    def self.strip_template_actions(line : String) : String
      line.gsub(/\{\{.*?\}\}/, "")
    end
  end
end
