require "../../engines/elixir_engine"
require "../../../miniparsers/elixir_plug_json_body"
require "../../../miniparsers/elixir_source_index"

module Analyzer::Elixir
  class Plug < ElixirEngine
    analyzer_for "elixir_plug"

    # A `forward "/p", to: Mod` (Plug.Router) or `forward "/p", Mod`
    # (Phoenix router). `path`/`line` locate the statement.
    record Forward, path : String, line : Int32, prefix : String, target : String

    # A child router reached through `forward` serves its routes under the
    # forward path only, and the forward itself is not a route. Collect the
    # forwards of every scanned router (Plug or Phoenix), then re-root the
    # child's routes and drop the forward endpoint.
    def analyze
      super
      routers = plug_router_modules
      return @result if routers.empty?

      forwards = collect_forwards(routers)
      return @result if forwards.empty?

      module_by_path = routers.invert
      forwarded_at = forwards.map { |fwd| {fwd.path, fwd.line} }.to_set
      prefix_cache = {} of String => Array(String)

      rerooted = [] of Endpoint
      @result.each do |endpoint|
        location = endpoint.details.code_paths.first?
        next if endpoint.method == "ANY" && location && forwarded_at.includes?({location.path, location.line || 0})

        mod = location.try { |loc| module_by_path[loc.path]? }
        prefixes = mod ? forward_prefixes(mod, forwards, module_by_path, prefix_cache, Set(String).new) : [] of String
        if prefixes.empty?
          rerooted << endpoint
          next
        end

        prefixes.each do |prefix|
          copy = Endpoint.new(Noir::URLPath.join_absorbing(prefix, endpoint.url), endpoint.method, endpoint.params, endpoint.details)
          endpoint.callees.each { |callee| copy.push_callee(callee) }
          rerooted << copy
        end
      end
      @result = rerooted
    end

    # Full mount paths of `mod`: each forward to it, under the mount paths
    # of the router that forward sits in (when that router is itself
    # forwarded to).
    private def forward_prefixes(mod : String,
                                 forwards : Array(Forward),
                                 module_by_path : Hash(String, String),
                                 cache : Hash(String, Array(String)),
                                 visiting : Set(String)) : Array(String)
      if cached = cache[mod]?
        return cached
      end
      return [] of String if visiting.includes?(mod)
      visiting << mod

      prefixes = [] of String
      forwards.each do |fwd|
        next unless fwd.target == mod
        parent = module_by_path[fwd.path]?
        parent_prefixes = parent ? forward_prefixes(parent, forwards, module_by_path, cache, visiting) : [] of String
        if parent_prefixes.empty?
          prefixes << fwd.prefix
        else
          parent_prefixes.each { |pp| prefixes << Noir::URLPath.join_absorbing(pp, fwd.prefix) }
        end
      end
      visiting.delete(mod)
      cache[mod] = prefixes.uniq
    end

    # Forwards to a scanned Plug.Router in any Elixir file. Phoenix `scope`
    # blocks contribute their path and module alias; the walk counts
    # `do`/`end` depth, so a scope opener must end its line with `do`.
    private def collect_forwards(routers : Hash(String, String)) : Array(Forward)
      forwards = [] of Forward
      scan_target_files.each do |path|
        next unless scan_accepts?(path)
        content = read_file_content(path)
        next unless content.includes?("forward")

        own_module = routers.key_for?(path)
        syntax = Noir::ElixirSourceIndex.parse(content)
        syntax.calls.each do |call|
          next if call.nested
          next unless call.target == "forward" && (url = call.literal(0))
          name = call.value(1) || call.options["to"]?.try(&.text) || next
          scopes = [] of Noir::ElixirSourceIndex::Call
          parent = syntax.owner(call, ["scope"])
          while parent
            scopes << parent
            parent = syntax.owner(parent, ["scope"])
          end
          scopes.reverse!
          mod = scopes.compact_map { |scope| scope.value(1) || scope.options["alias"]?.try(&.text) }.join('.')
          target = resolve_plug_router(name, mod, routers) || next
          next if target == own_module
          prefix = scopes.reduce("") { |acc, scope| Noir::URLPath.join_absorbing(acc, scope.literal(0).to_s) }
          forwards << Forward.new(path, call.row + 1, Noir::URLPath.join_absorbing(prefix, url), target)
        end
      end
      forwards
    end

    def analyze_file(path : String) : Array(Endpoint)
      # Extension and `*_test.exs` filtering live in ElixirEngine's
      # `parallel_file_scan`; Plug only needs the remaining .ex/.exs
      # split (.exs scripts still carry Plug.Router modules).
      ext = File.extname(path)
      return [] of Endpoint unless ext == ".ex" || ext == ".exs"

      endpoints = [] of Endpoint
      # `read_file_content` reuses the detector's already-cached bytes
      # (same "utf-8"/`invalid: :skip` decoding as the `File.open` this
      # replaced) instead of re-reading the file from disk here.
      content = read_file_content(path)
      # A Phoenix router is owned by the Phoenix analyzer, which
      # understands `scope` prefixes, the `resources` macro, and the
      # controller/action mapping. The bare `get "/path"` handler here
      # would re-extract those same lines stripped of their scope
      # prefix and minus every `resources`-generated route — degraded
      # duplicates that pollute the result. Skip the file and let the
      # Phoenix analyzer handle it.
      return endpoints if phoenix_router?(content)
      analyze_content(content, path).each do |endpoint|
        endpoints << endpoint unless endpoint.method.empty?
      end
      endpoints
    end

    # `use MyAppWeb, :router` (or, rarely, `use Phoenix.Router`) marks a
    # Phoenix router module. The Plug.Router DSL never uses either, so
    # this distinguishes the two even though both share `get`/`post`
    # route macros.
    private def phoenix_router?(content : String) : Bool
      return false unless content.includes?("Phoenix.Router") || content.includes?(":router")
      Noir::ElixirSourceIndex.parse(content).calls.any? do |call|
        call.target == "use" && (call.value(0) == "Phoenix.Router" || call.value(1) == ":router")
      end
    end

    # File-level gate: Plug.Router only registers absolute paths via the
    # verb/`match`/`forward` macros. Files with none of those tokens
    # cannot contribute endpoints (models, views, plain modules).
    PLUG_ROUTE_EVIDENCE_RE = /
      \b(?:get|post|put|patch|delete|head|options|query|forward|match)
      \s*(?:\(\s*)?["']
    /x

    def analyze_content(content : String, file_path : String) : Array(Endpoint)
      endpoints = Array(Endpoint).new
      return endpoints unless content.matches?(PLUG_ROUTE_EVIDENCE_RE)

      syntax = Noir::ElixirSourceIndex.parse(content)
      router = syntax.calls.any? { |call| call.target == "use" && call.value(0) == "Plug.Router" }
      syntax.calls.each do |call|
        next if call.nested
        next unless call.target == "match" || PLUG_ROUTE_MACROS.has_key?(call.target)
        next unless router || call.block || call.target == "forward" || call.options.has_key?("to")
        routes(call).each do |endpoint|
          endpoint.details = Details.new(PathInfo.new(file_path, call.row + 1))
          if call.block
            params_from_call(call, endpoint.method).each { |param| endpoint.push_param(param) }
            if callees_needed?
              callees = Noir::ElixirCalleeExtractor.callees_for_lines(call.body.lines, file_path, call.body_row + 1)
              attach_elixir_callees(endpoint, callees)
            end
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    private def params_from_call(call : Noir::ElixirSourceIndex::Call, method : String) : Array(Param)
      body = call.inline ? call.body : call.body.lchop("do").rchop("end")
      syntax = Noir::ElixirSourceIndex.parse(body)
      params = [] of Param
      types = {"conn.query_params" => "query", "conn.body_params" => "form", "conn.cookies" => "cookie",
               "conn.params" => method == "GET" ? "query" : "form"}
      syntax.reads.each do |read|
        type = types[read.target]? || next
        params << Param.new(read.key, "", type)
      end
      syntax.calls.each do |read|
        next unless read.name == "get_req_header" && read.value(0) == "conn"
        read.literal(1).try { |key| params << Param.new(key, "", "header") }
      end
      Noir::ElixirPlugJsonBody.keys(call.body.lines) { |line| elixir_block_depth_delta(line) }.each do |key|
        params << Param.new(key, "", "json")
      end
      params.uniq { |param| {param.name, param.param_type} }
    end

    PLUG_ROUTE_MACROS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "head"    => "HEAD",
      "options" => "OPTIONS",
      "forward" => "ANY", # The mount delegates every method to the target plug.
      # RFC 10008, shipped in elixir-plug/plug#1319 (merged 2026-06-25).
      "query" => "QUERY",
    }

    def line_to_endpoint(line : String) : Array(Endpoint)
      Noir::ElixirSourceIndex.parse(line).calls.reject(&.nested).flat_map { |call| routes(call) }
    end

    private def routes(call : Noir::ElixirSourceIndex::Call) : Array(Endpoint)
      endpoints = [] of Endpoint
      path = call.literal(0) || return endpoints
      return endpoints unless path.starts_with?('/')
      methods = if call.target == "match"
                  via = call.options["via"]?
                  via ? via.text.scan(/:(\w+)/).map(&.[1].upcase) : ["GET"]
                elsif method = PLUG_ROUTE_MACROS[call.target]?
                  [method]
                else
                  return endpoints
                end
      methods.each do |verb|
        endpoint = Endpoint.new(path, verb)
        add_plug_path_params(endpoint) unless verb == "ANY"
        endpoints << endpoint
      end
      endpoints
    end
  end
end
