require "../../models/endpoint"
require "../../utils/http_symbols"

# Shared by the analyzers that report Model Context Protocol servers, so the
# Python and TypeScript SDK adapters build the same endpoint for the same
# tool. The contract is on `Endpoint#mcp?`: one endpoint per tool, resource or
# prompt, `method = "MCP"`, `protocol = "mcp"`, addressed as
# `mcp://<server>/<tools|resources|prompts>/<name>`.
#
# A mixin for the reason `CliEndpointSupport` is one: the adapters sit under
# different language engines and share no base below `Analyzer`.
module McpEndpointSupport
  MCP_PROTOCOL = "mcp"

  # The path segment each kind of capability is listed under. They mirror the
  # JSON-RPC namespaces a client calls (`tools/call`, `resources/read`,
  # `prompts/get`).
  MCP_KIND_SEGMENTS = {"tool" => "tools", "resource" => "resources", "prompt" => "prompts"}

  # Used when a server declares no readable name and has no binding to fall
  # back on.
  MCP_DEFAULT_SERVER = "server"

  # Anything outside letters, digits and `._~-` would split a URL (`/`, `?`,
  # `#`), a `trace "MCP <url>"` argument (a space) or a line of plain output.
  MCP_UNSAFE_SEGMENT_RE = /[^\p{L}\p{N}._~-]+/

  # An unread name is shown as the expression that produced it. An identifier
  # or a member chain is short; a call with arguments or a multi-line ternary
  # is not, and the URL only has to tell two unread names apart.
  MCP_UNREAD_NAME_MAX = 64

  # RFC 6570 operators that open a URI template expression. `?` and `&` make
  # the variables query parameters; the rest stay in the path.
  MCP_URI_QUERY_OPERATORS = {'?', '&'}
  MCP_URI_OPERATORS       = {'+', '#', '.', '/', ';', '?', '&'}

  # One URL segment for a server, tool, resource or prompt name. A run of
  # unsafe characters becomes one `-`, so `Demo Server` is `Demo-Server` and
  # `acme/fetch` is `acme-fetch`. nil when nothing usable is left.
  def mcp_segment(name : String?) : String?
    return unless name
    segment = name.strip.gsub(MCP_UNSAFE_SEGMENT_RE, "-").strip('-')
    segment unless segment.empty?
  end

  # The server part of the URL: the declared name, else `fallback` (the
  # variable the server is bound to), else `MCP_DEFAULT_SERVER`.
  def mcp_server_segment(name : String?, fallback : String? = nil) : String
    mcp_segment(name) || mcp_segment(fallback) || MCP_DEFAULT_SERVER
  end

  # The variables of a resource URI template as params: `users://{id}/posts`
  # has `id` (path), `search://{?q,page}` has `q` and `page` (query). A
  # modifier (`{path*}`, `{name:3}`) is not part of the name.
  def mcp_uri_params(uri : String) : Array(Param)
    params = [] of Param
    uri.scan(/\{([^{}]+)\}/) do |match|
      expression = match[1]
      operator = expression[0]
      expression = expression[1..] if MCP_URI_OPERATORS.includes?(operator)
      param_type = MCP_URI_QUERY_OPERATORS.includes?(operator) ? "query" : "path"
      expression.split(',') do |variable|
        name = variable.strip.rchop('*').split(':', 2)[0].strip
        next if name.empty? || params.any? { |param| param.name == name && param.param_type == param_type }
        params << Param.new(name, "", param_type)
      end
    end
    params
  end

  # Builds the endpoint for one capability.
  #
  # `kind` is a key of `MCP_KIND_SEGMENTS`. `name` is the registered name;
  # when the analyzer saw a name it could not read to a string (an imported
  # constant, a computed value), pass that expression with
  # `name_resolved: false`: the endpoint is still reported, as `{EXPR}`, and
  # carries `resolution: {name: unresolved}`. Dropping it would hide a tool.
  #
  # `server` is the name the server declares and `server_fallback` the
  # variable it is bound to. `uri` is a resource's URI or URI template; its
  # variables are added to `params`. The raw server name, and the raw
  # capability name when the URL had to alter it, are kept in `metadata`.
  def mcp_endpoint(kind : String, name : String, path : String, line : Int32?,
                   params : Array(Param) = [] of Param, server : String? = nil,
                   server_fallback : String? = nil, uri : String? = nil,
                   name_resolved : Bool = true) : Endpoint
    segment = mcp_segment(name) || "unnamed"
    segment = "{#{segment[0, MCP_UNREAD_NAME_MAX].rstrip('-')}}" unless name_resolved
    url = "mcp://#{mcp_server_segment(server, server_fallback)}/#{MCP_KIND_SEGMENTS[kind]}/#{segment}"

    all_params = params.dup
    if uri
      mcp_uri_params(uri).each do |param|
        all_params << param unless all_params.any? { |known| known.name == param.name && known.param_type == param.param_type }
      end
    end

    endpoint = Endpoint.new(url, MCP_ENDPOINT_METHOD, all_params, Details.new(PathInfo.new(path, line)))
    endpoint.protocol = MCP_PROTOCOL
    metadata = {"kind" => kind}
    metadata["server"] = server if server && !server.strip.empty?
    metadata["name"] = name if name_resolved && name != segment
    metadata["uri"] = uri if uri
    endpoint.metadata = metadata
    endpoint.mark_resolution("name") unless name_resolved
    endpoint
  end
end
