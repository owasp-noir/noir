require "../../engines/crystal_engine"
require "../../../utils/url_path"

module Analyzer::Crystal
  class Marten < CrystalEngine
    analyzer_for "crystal_marten"

    # Only files inside a project whose `shard.yml` depends on `marten`.
    # See `CrystalEngine#shard_dependencies` — `get "/path"` is the same
    # line in Kemal, Grip and Amber, so the manifest is what tells the
    # frameworks apart.
    protected def shard_dependencies : Array(String)
      ["marten"]
    end

    alias HandlerActionKey = Tuple(String, String, String)
    record HandlerAction, params : Array(Param), callees : Array(Noir::CrystalCalleeExtractor::Entry)
    @handler_actions = Hash(HandlerActionKey, HandlerAction).new
    @handler_methods = {} of Tuple(String, String) => Array(String)
    @handler_name_cache = {} of Tuple(String, String) => String
    @map_resolutions = {} of Tuple(String, String) => MapResolution

    HTTP_HANDLER_METHODS = {
      "get" => "GET", "post" => "POST", "put" => "PUT", "patch" => "PATCH",
      "delete" => "DELETE", "head" => "HEAD", "options" => "OPTIONS",
    }
    DEFAULT_HANDLER_METHODS  = ["get"]
    MARTEN_REQUEST_ACCESSORS = {
      "params"               => "path",
      "request.query_params" => "query",
      "request.data"         => "form",
      "request.headers"      => "header",
      "request.cookies"      => "cookie",
    }

    # One `path "…", Target[, name: …]` line inside a routing map. `target`
    # is either a handler const (leaf route) or another map const (mount).
    record MartenMapEntry, path : String, target : String, file : String, line : Int32

    # A `Marten::Routing::Map.draw do … end` block: the application's main
    # map (`Marten.routes.draw`, fqn `__main__`) or a named sub-map
    # (`Auth::ROUTES = Marten::Routing::Map.draw`, fqn `Auth::ROUTES`).
    record MartenRouteMap, fqn : String, project : String, entries : Array(MartenMapEntry)

    record MapResolution, map : MartenRouteMap?, ambiguous : Bool

    MAIN_MAP_FQN = "__main__"

    def analyze
      collect_public_dir_endpoints
      @handler_actions.clear
      @handler_methods.clear
      @handler_name_cache.clear
      @map_resolutions.clear

      # Marten splits routing across files: a main `Marten.routes.draw`
      # mounts per-app sub-maps (`path "/auth", Auth::ROUTES`) whose own
      # `path` declarations live in `src/apps/*/routes.cr`. Parse every map
      # up front so mounts can compose their prefix onto the sub-map's
      # routes (`/auth` + `/signin` => `/auth/signin`) instead of emitting
      # the sub-routes bare and the mount line as a junk endpoint.
      main_maps = [] of MartenRouteMap
      named_maps = Hash(Tuple(String, String), MartenRouteMap).new

      # Merged in file order, not worker-completion order: two apps that
      # declare the same map name leave the later file's map in place, so the
      # order decides which wins (see `ordered_file_scan`).
      per_file = ordered_file_scan do |path|
        local_main = [] of MartenRouteMap
        local_named = Hash(Tuple(String, String), MartenRouteMap).new
        source = read_source_lines(path)
        parse_route_maps_in_file(source, path, local_main, local_named)
        local_actions = collect_handler_actions(source, path)
        next if local_main.empty? && local_named.empty? && local_actions.empty?
        {local_main, local_named, local_actions}
      end
      per_file.each do |local_main, local_named, local_actions|
        main_maps.concat(local_main)
        local_named.each { |fqn, map| named_maps[fqn] = map }
        local_actions.each do |key, action|
          @handler_actions[key] = action
          methods = (@handler_methods[{key[0], key[1]}] ||= [] of String)
          methods << key[2] unless methods.includes?(key[2])
        end
      end

      emit_maps(main_maps, named_maps)
      result
    end

    # Map parsing replaces the per-file walk; `analyze` drives everything.
    def analyze_file(path : String) : Array(Endpoint)
      [] of Endpoint
    end

    # Walk a file, collecting each routing map (main or named) it declares.
    private def parse_route_maps_in_file(source : Noir::CrystalSourceIndex,
                                         path : String,
                                         main_maps : Array(MartenRouteMap),
                                         named_maps : Hash(Tuple(String, String), MartenRouteMap)) : Nil
      lines = source.lines
      module_stack = [] of NamedTuple(name: String, indent: Int32)
      index = 0

      while index < lines.size
        line = Noir::CrystalCalleeExtractor.strip_comment(lines[index])
        content = line.lstrip
        if content.empty?
          index += 1
          next
        end
        indent = line.size - content.size

        while !module_stack.empty? && module_stack.last[:indent] >= indent
          module_stack.pop
        end

        if mod = content.match(/^(?:abstract\s+)?module\s+([A-Z]\w*(?:::[A-Z]\w*)*)/)
          module_stack << {name: mod[1], indent: indent}
          index += 1
          next
        end

        if content.matches?(/^Marten\.routes\.draw\b/)
          entries, index = parse_draw_block(source, index, path)
          main_maps << MartenRouteMap.new(MAIN_MAP_FQN, crystal_project_key_for(path), entries)
          next
        end

        if const = content.match(/^([A-Z]\w*)\s*=\s*Marten::Routing::Map\.draw\b/)
          scope = module_stack.map(&.[:name]).join("::")
          fqn = scope.empty? ? const[1] : "#{scope}::#{const[1]}"
          entries, index = parse_draw_block(source, index, path)
          named_maps[{crystal_project_key_for(path), fqn}] = MartenRouteMap.new(fqn, crystal_project_key_for(path), entries)
          next
        end

        index += 1
      end
    end

    # Collect the `path` entries of a `…draw do … end` block opened at
    # `start_index`. Returns the entries and the index just past the
    # block's closing `end`, including routes nested in conditional guards.
    private def parse_draw_block(source : Noir::CrystalSourceIndex,
                                 start_index : Int32,
                                 path : String) : Tuple(Array(MartenMapEntry), Int32)
      entries = [] of MartenMapEntry
      finish = source.ends[start_index]? || source.lines.size
      (start_index + 1...finish).each do |index|
        content = source.lines[index].lstrip
        if route = content.match(/^path\s*(?:\(\s*)?['"](.*?)['"]\s*,\s*((?:::)?[A-Za-z_]\w*(?:::[A-Za-z_]\w*)*)/)
          route_path = normalize_crystal_interpolation(route[1])
          entries << MartenMapEntry.new(route_path, route[2], path, source.rows[index])
        end
      end
      {entries, finish + 1}
    end

    # Emit endpoints by walking each main map and composing mount prefixes
    # onto sub-map routes. A sub-map referenced by no map (orphan) is still
    # emitted bare so its routes are never lost.
    private def emit_maps(main_maps : Array(MartenRouteMap),
                          named_maps : Hash(Tuple(String, String), MartenRouteMap)) : Nil
      referenced = Set(Tuple(String, String)).new
      (main_maps + named_maps.values).each do |map|
        map.entries.each do |entry|
          if target = resolve_map(entry.target, named_maps, map.project)
            referenced << {target.project, target.fqn}
          end
        end
      end

      main_maps.each { |map| walk_map(map, "", named_maps, Set(String).new) }
      named_maps.each do |fqn, map|
        next if referenced.includes?(fqn)
        walk_map(map, "", named_maps, Set(String).new)
      end
    end

    private def walk_map(map : MartenRouteMap,
                         prefix : String,
                         named_maps : Hash(Tuple(String, String), MartenRouteMap),
                         visiting : Set(String)) : Nil
      return if visiting.includes?(map.fqn)
      visiting << map.fqn
      begin
        map.entries.each do |entry|
          if target = resolve_map(entry.target, named_maps, map.project)
            walk_map(target, Noir::URLPath.join(prefix, entry.path), named_maps, visiting)
          else
            emit_leaf(entry, prefix) unless ambiguous_map_reference?(entry.target, named_maps, map.project)
          end
        end
      ensure
        visiting.delete(map.fqn)
      end
    end

    private def map_resolution(target : String, named_maps : Hash(Tuple(String, String), MartenRouteMap), project : String) : MapResolution
      key = {project, target}
      @map_resolutions[key] ||= begin
        normalized = normalize_absolute_crystal_const(target)
        if exact = named_maps[{project, normalized}]?
          MapResolution.new(exact, false)
        elsif target.starts_with?("::")
          MapResolution.new(nil, false)
        else
          matches = named_maps.values.select { |map| map.project == project && map.fqn.ends_with?("::#{normalized}") }
          MapResolution.new(matches.size == 1 ? matches.first : nil, matches.size > 1)
        end
      end
    end

    private def resolve_map(target : String, named_maps : Hash(Tuple(String, String), MartenRouteMap), project : String) : MartenRouteMap?
      map_resolution(target, named_maps, project).map
    end

    private def ambiguous_map_reference?(target : String, named_maps : Hash(Tuple(String, String), MartenRouteMap), project : String) : Bool
      map_resolution(target, named_maps, project).ambiguous
    end

    private def emit_leaf(entry : MartenMapEntry, prefix : String) : Nil
      url = Noir::URLPath.join(prefix, entry.path)
      return unless valid_crystal_route_path?(url)

      base = crystal_project_key_for(entry.file)
      handler = resolve_handler_name(base, entry.target)
      methods = @handler_methods[{base, handler}]? || DEFAULT_HANDLER_METHODS
      methods.each do |method|
        endpoint = Endpoint.new(url, HTTP_HANDLER_METHODS[method])
        endpoint.details = Details.new(PathInfo.new(entry.file, entry.line))
        if action = @handler_actions[handler_action_key(base, handler, method)]?
          action.params.each { |param| endpoint.push_param(detached_crystal_param(param)) }
          attach_crystal_callees(endpoint, action.callees) if include_callee?
        end
        @result << endpoint
      end
    end

    private def resolve_handler_name(base : String, target : String) : String
      @handler_name_cache[{base, target}] ||= begin
        normalized = normalize_absolute_crystal_const(target)
        if @handler_methods.has_key?({base, normalized}) || target.starts_with?("::")
          normalized
        else
          matches = @handler_methods.keys.select { |key| key[0] == base && key[1].ends_with?("::#{normalized}") }
          matches.size == 1 ? matches.first[1] : normalized
        end
      end
    end

    private def include_callee? : Bool
      callees_needed?
    end

    private def read_source_lines(path : String) : Noir::CrystalSourceIndex
      Noir::CrystalSourceIndex.new(read_file_content(path))
    end

    private def collect_handler_actions(source : Noir::CrystalSourceIndex, path : String) : Hash(HandlerActionKey, HandlerAction)
      actions = Hash(HandlerActionKey, HandlerAction).new
      Noir::CrystalDefinitionIndex.new(source).entries.each do |entry|
        next if entry.kind != "class" || entry.class_method
        next unless HTTP_HANDLER_METHODS.has_key?(entry.name)
        next unless body = source.body(entry.index)
        params = crystal_request_params(body[0], MARTEN_REQUEST_ACCESSORS)
        callees = include_callee? ? Noir::CrystalCalleeExtractor.callees_for_body(body[0], path, body[1]) : [] of Noir::CrystalCalleeExtractor::Entry
        actions[handler_action_key(crystal_project_key_for(path), entry.namespace, entry.name)] = HandlerAction.new(params, callees)
      end
      actions
    end

    private def normalize_absolute_crystal_const(name : String) : String
      name.starts_with?("::") ? name[2, name.size - 2] : name
    end

    private def handler_action_key(base : String, handler : String, action : String) : HandlerActionKey
      {base, handler, action}
    end
  end
end
