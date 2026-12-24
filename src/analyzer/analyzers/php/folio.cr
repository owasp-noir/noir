require "../../../miniparsers/php_calls"
require "../../engines/php_engine"

module Analyzer::Php
  # Laravel Folio maps Blade views under a mounted directory to GET routes:
  #
  #     Folio::path(resource_path('views/pages'))->uri('/')->middleware([
  #         'admin/*' => ['auth'],
  #     ]);
  #
  #     pages/users/index.blade.php   → GET /users
  #     pages/users/[User].blade.php  → GET /users/{user}
  #     pages/docs/[...slug].blade.php → GET /docs/{slug}
  #
  # Mounts come from `Folio::path(...)` chains in service providers; with
  # none found the installer default (`resources/views/pages` at `/`) is
  # used. Middleware from the mount's pattern map and from the page's own
  # `middleware([...])` call is reported as a tag.
  class Folio < PhpEngine
    analyzer_for "php_folio"

    TAGGER = "folio_analyzer"

    # `root` is the project (`composer.json` directory) the mount belongs
    # to, so one app's mount cannot claim another app's views; empty when the
    # scan has no `composer.json` to anchor on.
    record Mount, root : String, dir : String, uri : String, middleware : Array(Tuple(Regex, Array(String)))

    DEFAULT_DIR          = "resources/views/pages"
    DYNAMIC_SEGMENT_RE   = /\A\[(?:\.\.\.)?([^\]:]+)(?::[^\]]*)?\]\z/
    PATH_HELPER_PREFIXES = {"resource_path" => "resources", "base_path" => "", "app_path" => "app"}

    @mounts = [] of Mount

    # The result pass maps only Blade pages. Route mount declarations are
    # collected separately from PHP source files in `analyze` below.
    protected def scan_target_files : Array(String)
      get_files_by_extension(".php").select(&.ends_with?(".blade.php"))
    end

    def analyze
      sources = get_files_by_extension(".php").reject(&.ends_with?(".blade.php"))
      found = ordered_scan_files(sources) do |path|
        next if path.ends_with?(".blade.php")
        content = read_file_content(path)
        mounts_in(path, content) if content.includes?("Folio::")
      end.flatten
      # An explicit mount suppresses the installer default only in its own project.
      roots = get_files_by_basename("composer.json").select { |f| read_file_content(f).includes?(%("laravel/folio")) }.map { |f| Noir::PathScope.normalize_root(File.dirname(f)) }
      mounted_roots = found.map(&.root).to_set
      roots.each do |root|
        found << Mount.new(root, DEFAULT_DIR, "/", [] of Tuple(Regex, Array(String))) unless mounted_roots.includes?(root)
      end
      found << Mount.new("", DEFAULT_DIR, "/", [] of Tuple(Regex, Array(String))) if found.empty?
      @mounts = found.sort_by { |mount| -(mount.root.size + mount.dir.size) }
      super
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".blade.php")

      rel = "/" + base_relative_path(path)
      @mounts.each do |mount|
        if mount.root.empty?
          idx = rel.index("/#{mount.dir}/") || next
          view = rel[(idx + mount.dir.size + 2)..]
        else
          expanded = Noir::PathScope.expand(path)
          prefix = "#{mount.root}/#{mount.dir}/"
          next unless expanded.starts_with?(prefix)
          view = expanded[prefix.size..]
        end

        page = view.rchop(".blade.php")
        url = page_url(mount.uri, page)
        middleware = mount_middleware(mount, view, page)
        middleware.concat(page_middleware(read_file_content(path)))
        middleware.uniq!

        endpoint = Endpoint.new(url, "GET", extract_brace_path_params(url), Details.new(PathInfo.new(path, 1)))
        unless middleware.empty?
          endpoint.add_tag(Tag.new("middleware", middleware.join(", "), TAGGER))
          if guard = middleware.find(&.starts_with?("auth"))
            endpoint.add_tag(Tag.new("auth", "Protected by Folio middleware #{guard}", TAGGER))
          end
        end
        endpoints << endpoint
        break
      end
      endpoints
    rescue e
      logger.debug "Error analyzing Folio page #{path}: #{e}"
      Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      [] of Endpoint
    end

    private def mounts_in(path : String, content : String) : Array(Mount)
      parser = Noir::PhpBlockParser.new(content)
      mounts = [] of Mount
      parser.calls.each do |first|
        next unless first.receiver.split('\\').last == "Folio" && first.operator == "::"
        chain = parser.chain(first)
        call = chain.find(&.name.==("path")) || next
        helper = parser.call_at(call.argument(0, "path")) || next
        prefix = PATH_HELPER_PREFIXES[helper.name]? || next
        subdir = parser.literal(helper.argument(0, "path")) || next
        dir = File.join(prefix, subdir).strip('/')
        uri = chain.find(&.name.==("uri")).try { |link| parser.literal(link.argument(0, "uri")) } || "/"
        patterns = [] of Tuple(Regex, Array(String))
        if mw = chain.find(&.name.==("middleware"))
          parser.entries(mw.argument(0, "middleware")).each do |entry|
            key = parser.literal(entry.key) || next
            pattern = Regex.new("\\A#{Regex.escape(key.strip('/')).gsub("\\*", ".*")}\\z")
            patterns << {pattern, parser.strings(entry.value)}
          end
        end
        mounts << Mount.new(composer_project_root(path), dir, uri, patterns)
      end
      mounts
    end

    # Folio matches the patterns (`Str::is`) against the view path inside
    # the mount (`admin/index.blade.php`).
    private def mount_middleware(mount : Mount, view : String, page : String) : Array(String)
      mount.middleware.select { |(pattern, _)| view.matches?(pattern) || page.matches?(pattern) }.flat_map(&.[1])
    end

    # `middleware(['auth', 'verified'])` inside the page's PHP block.
    private def page_middleware(content : String) : Array(String)
      return [] of String unless content.includes?("middleware")
      parser = Noir::PhpBlockParser.new(content)
      found = [] of String
      parser.calls.each do |call|
        next unless call.operator.empty? && call.name == "middleware"
        found.concat(parser.strings(call.argument(0, "middleware")))
      end
      found
    end

    # `users/[User]` → `/users/{user}`; a trailing `index` is the directory.
    private def page_url(mount_uri : String, page : String) : String
      segments = page.split('/')
      segments.pop if segments.last == "index"
      segments = segments.map do |segment|
        if m = segment.match(DYNAMIC_SEGMENT_RE)
          # `[.App.Models.User]` / `[User:slug]` bind `$user`.
          name = m[1].split(/[.\\]/).reject(&.empty?).last? || m[1]
          "{#{name[0].downcase}#{name[1..]}}"
        else
          segment
        end
      end
      "/" + ([mount_uri.strip('/')] + segments).reject(&.empty?).join('/')
    end
  end
end
