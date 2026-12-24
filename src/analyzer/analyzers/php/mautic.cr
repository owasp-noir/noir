require "../../../miniparsers/php_calls"
require "../../engines/php_engine"
require "../../../minilexers/php_lexer"

module Analyzer::Php
  # Mautic registers routes in per-bundle `Config/config.php` arrays instead of
  # Symfony attributes:
  #
  #     'routes' => [
  #         'main'   => [ 'name' => ['path' => '/themes', 'controller' => '…'] ],
  #         'public' => [ … ],
  #         'api'    => [ 'name' => ['path' => '/files/{dir}', 'controller' => '…', 'method' => 'POST'] ],
  #     ]
  #
  # The `api` group is mounted under `/api` by `CoreBundle/Loader/RouteLoader`
  # (`$apiCollection->addPrefix('/api')`); `main`/`public` sit at the root.
  # Verbs come from the optional `'method'` key (`'GET|POST'`, pipe-separated),
  # defaulting to GET. Path params are already `{brace}`-style.
  class Mautic < PhpEngine
    analyzer_for "php_mautic"

    GROUP_PREFIXES = {"main" => "", "public" => "", "api" => "/api"}

    # Mautic declares routes only in bundle `Config/config.php` files; avoid
    # dispatching every PHP file to this array parser.
    protected def scan_target_files : Array(String)
      get_files_by_basename("config.php")
        .select { |path| path.includes?("Config/config.php") && path.ends_with?(".php") }
        .sort!
    end

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.includes?("Config/config.php") && path.ends_with?(".php")

      begin
        content = read_file_content(path)
        return endpoints unless content.includes?("'routes'") || content.includes?("\"routes\"")
        parser = Noir::PhpBlockParser.new(content)
        parser.entries(parser.keyed_array("routes")).each do |group|
          name = parser.literal(group.key) || next
          prefix = GROUP_PREFIXES[name]? || next
          parser.entries(group.value).each do |entry|
            fields = parser.fields(entry.value)
            route_path = fields["path"]? || next
            methods = fields.fetch("method", "GET").split('|').map(&.strip.upcase).reject(&.empty?)
            methods << "GET" if methods.empty?
            full_path = build_full_path(prefix, route_path)
            params = extract_brace_path_params(full_path)
            methods.each do |method|
              endpoints << Endpoint.new(full_path, method, params, Details.new(PathInfo.new(path)))
            end
          end
        end
      rescue e
        logger.debug "Error analyzing Mautic config #{path}: #{e}"
        Noir::SkippedFiles.record(tech, path, e.message.presence || e.class.name)
      end

      endpoints
    end
  end
end
