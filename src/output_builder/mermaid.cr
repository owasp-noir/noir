require "../ai_context/service_graph"
require "../models/output_builder"
require "../models/endpoint"
require "../models/passive_scan"

@[Noir::OutputFormat(name: "mermaid", description: "Mermaid diagram", order: 220, structured: true)]
class OutputBuilderMermaid < OutputBuilder
  # CLI inputs get a plural label; the bucket key is the singular param type.
  CLI_PARAM_LABELS = {"flag" => "flags", "argument" => "arguments", "env" => "env"}

  # Buckets `output_tree` renders explicitly, under a label of their own.
  RENDERED_BUCKETS = Set{"header", "cookie", "query", "json", "form", "path"}

  # Deepest path-segment level the mindmap nests to (see `build_path_tree`).
  MAX_DEPTH = 64

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    if endpoints.any? { |endpoint| !endpoint.calls.empty? }
      build_service_graph(endpoints, passive_results)
    else
      build_mindmap(endpoints, passive_results)
    end
  end

  private def graph_label(text : String) : String
    text.gsub(/[^\p{L}\p{N} \/:._{}-]/, "_")
  end

  private def build_service_graph(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult))
    ob_puts "flowchart LR"
    ids = endpoints.map_with_index { |endpoint, index| {NoirAIContext::ServiceGraph.reference(endpoint), "e#{index}"} }.to_h
    endpoints.group_by(&.details.project).each_with_index do |(project, routes), index|
      ob_puts "  subgraph p#{index}[\"#{graph_label(project.empty? ? "unknown project" : project)}\"]"
      routes.each do |endpoint|
        ob_puts "    #{ids[NoirAIContext::ServiceGraph.reference(endpoint)]}[\"#{graph_label("#{endpoint.method} #{endpoint.url}")}\"]"
      end
      ob_puts "  end"
    end
    unresolved = 0
    endpoints.each do |endpoint|
      from = ids[NoirAIContext::ServiceGraph.reference(endpoint)]
      endpoint.calls.each do |call|
        if call.matches.empty?
          id = "u#{unresolved}"
          unresolved += 1
          label = "#{call.url ? "unmatched" : "unresolved"}: #{call.url || call.sink.name}"
          ob_puts "  #{id}[\"#{graph_label(label)}\"]"
          ob_puts "  #{from} -.-> #{id}"
        else
          call.matches.each do |edge|
            next unless to = ids[edge.endpoint]?
            ob_puts "  #{from} -. \"#{graph_label(edge.matched_by)}\" .-> #{to}"
          end
        end
      end
    end
    passive_results.each_with_index do |finding, index|
      ob_puts "  finding#{index}[\"#{graph_label("#{finding.id} #{finding.file_path}:#{finding.line_number}")}\"]"
    end
  end

  private def build_mindmap(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    ob_puts "mindmap"
    ob_puts "  root((API))"

    # Build hierarchical structure
    tree = build_path_tree(endpoints)

    # Output the tree with proper formatting
    output_tree(tree, 2)

    # Output passive scan findings as a separate branch
    output_passive_results(passive_results, 2)
  end

  private def output_passive_results(passive_results : Array(PassiveScanResult), indent : Int32)
    return if passive_results.empty?

    branch_indent = "  " * indent
    ob_puts "#{branch_indent}passive"
    passive_results.each do |result|
      finding_indent = "  " * (indent + 1)
      location = "#{result.file_path}:#{result.line_number}"
      label = "#{result.id} [#{result.info.severity}] #{location}"
      ob_puts "#{finding_indent}#{sanitize_label(label)}"
    end
  end

  # Simple tree node structure
  class TreeNode
    property children : Hash(String, TreeNode)
    property endpoints : Array(Endpoint)

    def initialize
      @children = {} of String => TreeNode
      @endpoints = [] of Endpoint
    end
  end

  private def build_path_tree(endpoints : Array(Endpoint))
    root = TreeNode.new
    endpoints.each do |endpoint|
      # Parse the URL path
      path = endpoint.url
      # A CLI command surface (`cli://tool/serve`) is not an HTTP path:
      # group it as cli -> tool -> serve instead of leaving the scheme as
      # a mangled `cli_` segment.
      path = path.sub("cli://", "cli/") if endpoint.cli?
      # Likewise for an MCP surface: mcp -> server -> tools -> name.
      path = path.sub("mcp://", "mcp/") if endpoint.mcp?
      # A realtime event surface (`ws://chatHub/SendMessage`) is not an HTTP
      # path: group it as ws -> chatHub -> SendMessage instead of leaving the
      # scheme as a mangled `ws_` segment.
      path = path.sub("wss://", "wss/").sub("ws://", "ws/") if endpoint.realtime?
      # Remove query parameters if any
      if path.includes?("?")
        path = path.split("?")[0]
      end
      # Handle root path
      if path == "/" || path == ""
        root.endpoints << endpoint
        next
      end
      # Split path into segments
      segments = path.split("/").reject(&.empty?)
      # A mindmap nests by indentation, so a route 10000 segments deep made
      # `output_tree` recurse 10000 times (stack overflow) and printed
      # ~50MB of leading spaces. Past MAX_DEPTH the rest of the route is one
      # node; no real route comes near it.
      if segments.size > MAX_DEPTH
        segments = segments[0, MAX_DEPTH - 1] << segments[(MAX_DEPTH - 1)..].join("/")
      end
      # Navigate/create tree structure
      current_node = root
      segments.each do |segment|
        # Sanitize segment for Mermaid compatibility (path-param aware)
        sanitized_segment = sanitize_path_segment(segment)
        if !current_node.children.has_key?(sanitized_segment)
          current_node.children[sanitized_segment] = TreeNode.new
        end
        current_node = current_node.children[sanitized_segment]
      end
      # Add endpoint to the final node
      current_node.endpoints << endpoint
    end
    root
  end

  # General-purpose Mermaid mindmap label sanitizer for free-text node
  # labels (header / cookie / parameter names, passive findings). Mermaid
  # treats (), [], {} as node-shape syntax, so anything outside Unicode
  # letters/digits/underscore is collapsed to `_`. \p{L}\p{N} keeps CJK /
  # accented text intact — an ASCII-only class turned `사용자` into `___`,
  # destroying the label.
  private def sanitize_label(text : String) : String
    sanitized = text.gsub(/[^\p{L}\p{N}_]/, "_")
    # Mindmap node ids can't lead with a digit.
    sanitized = "path_#{sanitized}" if sanitized =~ /^\d/
    # Ensure non-empty.
    sanitized.empty? ? "unnamed" : sanitized
  end

  # Sanitize a single URL path segment. Path parameters are spelled many
  # ways across frameworks — `{id}` (OpenAPI), `:id` (Sinatra / Rails /
  # Express), `*path` (named splat) and a bare `*` (splat / wildcard).
  # Normalize every form to a `param_<name>` node so the mindmap marks the
  # segment as a path parameter consistently, instead of leaking `:id` as
  # `_id` and `*` as `_`, which erased that meaning entirely.
  private def sanitize_path_segment(segment : String) : String
    if md = segment.match(/^\{(.+)\}$/) || segment.match(/^:(.+)$/) || segment.match(/^\*(.+)$/)
      return "param_#{sanitize_label(md[1])}"
    end
    return "param_wildcard" if segment == "*"
    sanitize_label(segment)
  end

  # Render one parameter group (headers / cookies / query / body / path or
  # a CLI bucket) as a labeled sub-node followed by its sorted members.
  # A no-op for empty buckets so absent locations don't clutter the map.
  private def render_param_group(bucket : Hash(String, String), label : String, indent : Int32)
    return if bucket.empty?

    group_indent = "  " * (indent + 1)
    ob_puts "#{group_indent}#{label}"
    item_indent = "  " * (indent + 2)
    bucket.keys.sort!.each do |name|
      ob_puts "#{item_indent}#{sanitize_label(name)}"
    end
  end

  private def output_tree(node : TreeNode, indent : Int32)
    # Output endpoints for this node
    node.endpoints.each do |endpoint|
      indent_str = "  " * indent
      # Label the node with the HTTP method, tagging websockets. The
      # protocol field is "ws" everywhere else in the codebase (analyzers,
      # common output, websocket tagger). NB: the tag is a bare ` websocket`
      # word, NOT `[websocket]` — in a mindmap `[...]` is node-shape syntax,
      # so `GET [websocket]` renders as a square node showing only
      # "websocket" with the method silently dropped.
      endpoint_label = sanitize_label(endpoint.method)
      endpoint_label += " websocket" if endpoint.protocol == "ws"
      ob_puts "#{indent_str}#{endpoint_label}"

      # Group parameters by their real request location. Each location is
      # attack-surface-distinct, so it gets its own group instead of being
      # flattened into one "body" bucket — the old merge also silently
      # overwrote same-named params across locations (a `token` query param
      # and a `token` json field collapsed into a single node).
      params_hash = endpoint.params_to_hash

      render_param_group(params_hash["header"], "headers", indent)
      render_param_group(params_hash["cookie"], "cookies", indent)
      render_param_group(params_hash["query"], "query", indent)

      # `body` covers both JSON and form payloads: both are request-body
      # namespaces and (unlike query vs body) a request never carries both.
      body_params = {} of String => String
      params_hash["json"].each { |key, value| body_params[key] = value }
      params_hash["form"].each { |key, value| body_params[key] = value }
      render_param_group(body_params, "body", indent)

      # Path params get their own group. The tree already shows each path
      # parameter as a `param_*` segment (its position in the URL); this
      # group names the params the endpoint reads, which is complementary.
      render_param_group(params_hash["path"], "path", indent)

      # CLI inputs (protocol "cli") live outside the six canonical HTTP
      # buckets — render flags / positional arguments / env reads as their
      # own groups so they aren't silently dropped from the mindmap.
      CLI_PARAM_LABELS.each do |param_type, label|
        bucket = params_hash[param_type]?
        render_param_group(bucket, label, indent) unless bucket.nil?
      end

      # Anything left is still a named input the endpoint reads: a multipart
      # `file` field, an `xml` request body, an Android intent `extra`. The
      # fixed list above covered nine of the fourteen param types analyzers
      # actually emit, so the rest were dropped from the map while every
      # other format showed them. Render the remaining buckets by name so a
      # new param type is never silently lost here again.
      params_hash.each do |param_type, bucket|
        next if RENDERED_BUCKETS.includes?(param_type) || CLI_PARAM_LABELS.has_key?(param_type)
        render_param_group(bucket, sanitize_label(param_type), indent)
      end
    end

    # Output children nodes recursively
    sorted_keys = node.children.keys.sort!
    sorted_keys.each do |segment|
      indent_str = "  " * indent
      ob_puts "#{indent_str}#{segment}"
      output_tree(node.children[segment], indent + 1)
    end
  end
end
