require "json"
require "uri"
require "yaml"

module Analyzer::Specification
  # How an OpenAPI-style `servers` list becomes the base path a document's
  # operations hang off. `SpecificationEngine` includes it for the document
  # analyzers; a code analyzer that reads the same document (Connexion's
  # handlers) includes it too, so both report an operation at one URL.
  #
  # The including class supplies `@url`, the user's `--url`.
  module ServerPaths
    # `scheme://` prefix of an absolute URL. `//host/path` is deliberately not
    # matched here — it is protocol-relative and handled separately.
    ABSOLUTE_SERVER_URL = /\A[A-Za-z][A-Za-z0-9+.\-]*:\/\//

    # Parse an absolute URL only when it has a usable authority. Crystal's
    # URI parser accepts malformed URLs such as `https:///users` and
    # `https://:443/users`, returning a path with an empty host. Specification
    # analyzers must not turn those paths into endpoints or server base paths.
    protected def parse_absolute_url(raw_url : String) : URI?
      return unless raw_url.matches?(ABSOLUTE_SERVER_URL)

      uri = URI.parse(raw_url)
      host = uri.host
      return if host.nil? || host.empty?

      uri
    rescue
      nil
    end

    # Turns an OpenAPI-style `servers[].url` list into the base path every
    # endpoint in the document hangs off. Shared by OAS3 and OpenRPC, which
    # use the same `servers` object.
    #
    # The first entry that yields a usable path wins, mirroring how OAS2's
    # single `basePath` and RAML's single `baseUri` behave.
    protected def server_base_path(server_urls : Array(String)) : String
      server_urls.each do |server_url|
        path = server_url_path(server_url)
        next if path.nil?
        return combine_base_url(path)
      rescue
        next
      end

      @url
    end

    # A JSON `servers[]` entry's `url` with each `variables.*.default`
    # substituted. Shared by OAS3 and OpenRPC, which use the same object.
    protected def server_url_json(server_obj : JSON::Any) : String
      url = server_obj["url"]?.try(&.as_s?) || ""
      if variables = server_obj["variables"]?.try(&.as_h?)
        variables.each do |name, variable_obj|
          default = variable_obj.as_h?.try(&.["default"]?).try(&.as_s?)
          url = url.gsub("{#{name}}", default) if default
        end
      end
      url
    end

    # The path a single `servers[].url` contributes, or nil when the entry
    # contributes nothing (unusable, or a host the user did not ask about).
    protected def server_url_path(server_url : String) : String?
      return if server_url.empty?

      # Absolute (`https://host/v1`) and protocol-relative (`//host/v1`) URLs
      # both carry an authority; only the path part belongs in the endpoint
      # URL. Treating the whole thing as a path is what produced base paths
      # like `/api.openapi-generator.tech`.
      absolute = server_url.matches?(ABSOLUTE_SERVER_URL)
      if absolute || server_url.starts_with?("//")
        uri = parse_absolute_url(absolute ? server_url : "http:#{server_url}")
        return unless uri
        # With `--url` supplied, a multi-host document should only contribute
        # the server the user actually pointed at.
        unless @url.empty?
          return unless URI.parse(@url).host == uri.host
        end
        return uri.path
      end

      return server_url if server_url.starts_with?('/')

      # An unrooted relative reference such as `api/v1` is a legal server URL,
      # but a bare host (`api.example.com/v1`) or an unresolved placeholder
      # (`<local-terminal-IP-address>`) is not a path — rooting either invents
      # a leading segment no request ever carries.
      return unless relative_server_path?(server_url)
      "/#{server_url}"
    end

    # True when an unrooted `servers[].url` reads as a path rather than as a
    # host or a placeholder. `.` and `:` in the first segment mean a hostname
    # or a `host:port`; anything outside the unreserved URL characters (plus
    # the `{}` of a server variable) means the document left a placeholder in.
    # A variable left unsubstituted at the very start (`{endpoint}`) stands in
    # for the host or the whole base URL, not for a path segment.
    private def relative_server_path?(server_url : String) : Bool
      first = server_url.split('/', 2).first
      return false if first.empty? || first.starts_with?('{')
      return false if first.includes?('.') || first.includes?(':')
      first.each_char.all? do |char|
        char.ascii_alphanumeric? || "-_~%{}".includes?(char)
      end
    end

    # Joins the user-supplied `--url` with a document-declared base path
    # without doubling or dropping the separator.
    protected def combine_base_url(path : String) : String
      return @url if path.empty?
      return path if @url.empty?
      if @url.ends_with?("/") && path.starts_with?("/")
        @url + path[1..]
      elsif !@url.ends_with?("/") && !path.starts_with?("/")
        "#{@url}/#{path}"
      else
        @url + path
      end
    end

    # A spec path appended to its base with one `/` at the seam. The base is
    # `-u` itself when a document has no usable `servers` entry, so plain
    # concatenation turned `-u http://h/` + `/x` into `http://h//x`, an
    # absolute URL the optimizer passes through untouched.
    protected def join_base_path(base : String, path : String) : String
      base.ends_with?('/') && path.starts_with?('/') ? base + path[1..] : base + path
    end

    # A path item's or operation's own `servers`, which replace the
    # enclosing ones, or `fallback` when it declares none usable.
    protected def scoped_base_path(servers : (JSON::Any | YAML::Any)?, fallback : String) : String
      return fallback unless list = servers.try(&.as_a?)
      urls = list.compact_map do |server_obj|
        server_obj.is_a?(JSON::Any) ? (server_url_json(server_obj) if server_obj.as_h?) : (server_url_yaml(server_obj) if server_obj.as_h?)
      end
      urls.any? { |url| (server_url_path(url) rescue nil) } ? server_base_path(urls) : fallback
    end

    # A YAML `servers[]` entry's `url` with each `variables.*.default`
    # substituted.
    protected def server_url_yaml(server_obj : YAML::Any) : String
      url = server_obj[YAML::Any.new("url")]?.try(&.as_s?) || ""
      if variables_node = server_obj[YAML::Any.new("variables")]?
        if variables = variables_node.as_h?
          variables.each do |name, variable_obj|
            default = variable_obj.as_h?.try(&.[YAML::Any.new("default")]?).try(&.as_s?)
            url = url.gsub("{#{name}}", default) if default
          end
        end
      end
      url
    end
  end
end
