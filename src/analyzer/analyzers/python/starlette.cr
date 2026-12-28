require "../../engines/python_engine"
require "./starlette_endpoint_support"
require "./tornado"
require "../../../miniparsers/python_value_slots"
require "../../../miniparsers/python_registration_extractor"

module Analyzer::Python
  class Starlette < PythonEngine
    include StarletteEndpointSupport
    analyzer_for "python_starlette"

    # Marks in a prefix that a part was not read, or is not a literal.
    UNREAD   = "\u{FDD0}"
    COMPUTED = "\u{FDD1}"
    # Before a node: what its `routes` attribute holds. A `Mount` has the routes
    # below it there, without its own path.
    OPENED = "\u{FDD2}"

    # The arguments that hold what a call serves, by keyword or position.
    CONTENT = {
      "Mount" => %w[app routes 1 2], "Host" => %w[app routes 1], "mount" => %w[app 1], "host" => %w[app 1], "include_router" => %w[router 0],
      "Starlette" => %w[routes 1], "FastAPI" => %w[routes], "Router" => %w[routes 0], "APIRouter" => %w[routes], "Litestar" => %w[route_handlers 0],
      "Route" => %w[], "WebSocketRoute" => %w[], "add_route" => %w[], "add_websocket_route" => %w[], "list" => %w[0], "tuple" => %w[0],
    } of ::String => Array(::String)
    APPS = %w[Starlette Router FastAPI Litestar]

    alias Syntax = Noir::PythonSourceIndex
    alias Binding = Syntax::Assignment | Syntax::Import | Syntax::Declaration
    alias Edge = Tuple(::String, ::String, ::String)
    alias Symbols = Hash(::String, Tuple(::String, ::String))
    private record Route, owner : ::String, path : ::String, row : Int32, url : ::String?, handler : ::String?,
      verbs : Array(::String), ws : Bool, node : ::String, static : Bool = false

    # What a file binds, by name: once for each `scope` and kind.
    private class Names
      getter items = Hash(::String, Array(Binding)).new { |hash, key| hash[key] = [] of Binding }
      getter rebound : Hash(::String, Array(Noir::TornadoRoutes::Rebinding))
      getter pairs = Set(Tuple(Int32?, ::String)).new
      getter rows = Hash(Int32, Array(Syntax::Assignment)).new { |hash, key| hash[key] = [] of Syntax::Assignment }
      getter imports : Hash(::String, Array(Syntax::Import))

      def initialize(index : Syntax, rebindings : Array(Noir::TornadoRoutes::Rebinding))
        {index.assignments, index.imports, index.functions, index.classes}.each &.each { |item| @items[item.name] << item }
        index.assignments.each do |item|
          @rows[item.row] << item
          item.name.scan(/[\w.]+/) { |part| @pairs << {item.scope, part[0]} } if item.name.includes?(',')
        end
        @rebound = rebindings.group_by(&.name)
        @imports = index.imports.group_by(&.name)
      end
    end

    @names = {} of ::String => Names
    @edges = [] of Tuple(::String, ::String, ::String)
    @registrations = [] of Route
    @computed = Set(::String).new
    @scoped = [] of Edge
    @handed = [] of Edge
    @apps = Set(::String).new
    @stored = Set(::String).new
    @loops = Set(::String).new
    @external = Set(::String).new
    @mounts = Set(::String).new
    @opened = Set(::String).new
    @altered = Set(::String).new
    @builtins = Set(::String).new
    @handed_on = Set(::String).new
    @content = {} of ::String => Array(::String)
    @members = {} of ::String => Array(::String)
    @paths = {} of ::String => ::String
    private getter strings : Tornado { Tornado.new(@raw_options) }
    @prefixes = {} of ::String => Array(::String)
    @symbols = {} of ::String => Symbols
    @sources = {} of ::String => ::String
    @lines = {} of ::String => Array(::String)
    @classes = {} of ::String => Hash(::String, Int32)
    @functions = {} of ::String => Hash(::String, Int32)
    @syntax = {} of ::String => Syntax

    def analyze
      each_python_source do |path, base|
        source = read_file_content(path)
        next unless source.includes?("starlette") || (source.includes?("fastapi") && (source.includes?("include_router") || source.includes?(".mount")))
        @sources[path] = source
        @symbols[path] = Noir::ImportGraph::Python.find_imported_symbols(base, path, source)
        collect(path, source)
      end
      children = @edges.map(&.[2]).to_set
      @edges.each { |parent, _, _| @prefixes[parent] ||= [""] unless children.includes?(parent) }
      propagate_mount_prefixes(@prefixes, @edges) { |parent, child| normalize_route_prefix(parent, child) }
      trace_scopes unless @computed.empty? && @edges.empty?
      @registrations.each { |registration| emit_route(registration) }
      # A route certain to be served at the same address stays certain.
      certain = result.reject(&.resolution).map { |item| {item.method, item.url, item.protocol} }.to_set
      result.map! do |item|
        item.resolution = nil if certain.includes?({item.method, item.url, item.protocol})
        item
      end
      result
    end

    private def normalize_route_prefix(parent_prefix : ::String, child_prefix : ::String) : ::String
      full_prefix = "/#{parent_prefix}#{child_prefix}".gsub(/\/+/, "/")
      full_prefix == "/" ? "" : full_prefix
    end

    private def imported_symbol(symbols : Symbols, reference : ::String) : Tuple(::String, ::String)?
      if dot = reference.rindex('.')
        target = symbols[reference[0, dot]]? || return
        target[1].empty? ? {target[0], reference[(dot + 1)..]} : nil
      else
        target = symbols[reference]? || return
        target[1].empty? ? nil : target
      end
    end

    # An inline list belongs to its enclosing call. A named list or app
    # belongs to the file declaring it, including across import aliases.
    private def collect(path : ::String, source : ::String)
      syntax = @syntax[path] ||= Syntax.parse(source)
      apps = syntax.calls.compact_map { |call| call.binding if call.name.in?("Starlette", "Router") }.to_set
      starlette = source.includes?("starlette")
      fastapi = syntax.imports.any? { |item| item.target.partition('.').first == "fastapi" }
      parents = if fastapi
                  Noir::PythonRegistrationExtractor.instances(syntax, %w[FastAPI APIRouter], "fastapi", "FastAPI").map(&.name).to_set
                end
      local = syntax.assignments.map(&.name).to_set
      owners = {} of Int32 => ::String
      inline_apps = {} of Int32 => ::String
      syntax.calls.each_with_index do |call, index|
        owner = call.parent.try { |parent| owners[parent]? } || "#{path}\0#{call.container}"
        # A FastAPI-only parent file contributes inclusion edges. The
        # actual Starlette routes may be declared in an imported module.
        unless starlette
          next unless parents.try(&.includes?(call.receiver))
          # Only link references here. StaticFiles and inline applications
          # in FastAPI-only modules belong to their declaring analyzer.
          if call.name == "mount"
            child = call.argument(1, "app") || next
            next unless child.kind.in?("identifier", "attribute")
          elsif call.name != "include_router"
            next
          end
        end
        case call.name
        when "include_router"
          next unless parents.try(&.includes?(call.receiver))
          target = call.argument(0, "router") || next
          next unless target.kind.in?("identifier", "attribute")
          prefix = call.args.find(&.keyword.==("prefix"))
          url = prefix ? (prefix.literal || next) : ""
          @edges << {"#{path}\0#{call.receiver}", url, resolve_node(path, target.value, local)}
        when "Starlette", "Router", "APIRouter", "FastAPI"
          next if call.name.in?("APIRouter", "FastAPI") && !fastapi
          node = "#{path}\0#{call.binding || "@#{call.start_byte}"}"
          # A Router or Starlette instance constructed in Mount's app
          # argument is itself the mounted child. Keep middleware and
          # other calls nested in the same Mount out of that edge.
          if (parent = call.parent) && (target = inline_apps[parent]?) && target == source.byte_slice(call.start_byte...call.end_byte)
            node = owner
          end
          owners[index] = node
          routes = call.name == "Router" ? call.argument(0, "routes") : call.args.find(&.keyword.==("routes"))
          if routes && routes.kind.in?("identifier", "attribute")
            @edges << {node, "", resolve_node(path, routes.value, local)}
          end
        when "Mount", "mount", "asgi"
          url = (call.argument(0, "path") || next).literal
          @computed << path if url.nil?
          mount_index = index
          if call.name == "asgi"
            # In Litestar's asgi(...)(app) the two calls start at the
            # same byte, and the outer call owns the mounted app.
            next unless call.keyword("is_mount") == "True" && (parent = call.parent)
            wrapper = syntax.calls[parent]
            next unless wrapper.start_byte == call.start_byte && wrapper.args.size == 1
            next unless syntax.imports.any? { |item| item.target == "litestar.asgi" && item.name == call.callee }
            mount_index = parent
            target = wrapper.args.first
          else
            owner = "#{path}\0#{call.receiver}" if call.name == "mount"
            target = call.args.find(&.keyword.==("routes")) || call.argument(1, "app") || next
          end
          if target.kind == "call" && target.reference.try(&.ends_with?("StaticFiles"))
            @registrations << Route.new(owner, path, call.row, url, nil, ["GET"], false, "#{path}\0@#{call.start_byte}:#{syntax.calls[mount_index].end_byte}", true)
          elsif url.nil?
            next # `trace_scopes` reads the path and places the children
          elsif target.kind.in?("identifier", "attribute")
            @edges << {owner, url, resolve_node(path, target.value, local)}
          else
            nested = "#{path}\0@#{call.start_byte}"
            inline_apps[mount_index] = target.value if target.kind == "call"
            owners[mount_index] = nested
            @edges << {owner, url, nested}
          end
        when "Route", "WebSocketRoute", "add_route", "add_websocket_route"
          if call.name.starts_with?("add_")
            receiver = call.receiver.rchop(".router")
            next unless apps.includes?(receiver) || receiver.in?("app", "router")
            owner = "#{path}\0#{receiver}"
          end
          url = (call.argument(0, "path") || next).literal
          @computed << path if url.nil?
          handler = call.argument(1, "endpoint").try(&.reference)
          ws = call.name.in?("WebSocketRoute", "add_websocket_route")
          @registrations << Route.new(owner, path, call.row, url, handler, call.methods, ws, "#{path}\0@#{call.start_byte}:#{call.end_byte}")
        end
      end
    end

    private def resolve_node(path : ::String, target : ::String, local : Set(::String)) : ::String
      if !local.includes?(target) && (decl = imported_symbol(@symbols[path], target))
        "#{decl[0]}\0#{decl[1]}"
      else
        "#{path}\0#{target}"
      end
    end

    # `collect` keys a node by file and name, which cannot place the routes below
    # a computed path. This graph has one for each binding, call, class and
    # function result, `*` for an attribute of an unknown object and `**` for an
    # unknown import. An app that nothing else holds or reads is a root.
    private def trace_scopes
      leaves = @registrations.map(&.node).to_set
      # A file that never names Starlette can still place what it imports.
      files = @computed.concat(@registrations.map(&.path))
      importers = Hash(::String, Array(::String)).new { |hash, key| hash[key] = [] of ::String }
      python_source_files.each { |path| import_words(path).each { |word| importers[word] << path } }
      queue = files.to_a
      importers["*"].each { |path| queue << path if files.add?(path) } unless files.empty?
      while found = queue.pop?
        importers[found.rchop("/__init__.py").rchop(".py").split('/').last].each { |other| queue << other if files.add?(other) }
      end
      files.concat(@sources.keys).each { |path| link_names(path) }
      files.each { |path| link(path, leaves) }
      open_mounts
      @scoped.map! { |from, prefix, to| {from, to.in?(@altered) ? UNREAD + prefix : prefix, to} } unless @altered.empty?
      # Any object can be the unknown one, except those that hold it.
      nodes = reach(leaves, up: true)
      holders = @scoped.group_by(&.[2])
      @scoped.map(&.[2]).uniq!.select(&.starts_with?('*')).each do |unknown|
        found = (@members[unknown]? || @members["*#{unknown}"]? || next).select(&.in?(nodes))
        above = reach(Set{unknown}, up: true, edges: holders) unless found.empty?
        found.each do |node|
          next if above.try(&.includes?(node))
          @scoped << {unknown, UNREAD, node}
          (holders[node] ||= [] of Edge) << @scoped.last
        end
      end
      # Code outside the scan can mount one of the apps it gets in another.
      holding = reach(@apps, up: true)
      @handed.select(&.[2].in?(holding)).group_by(&.[0]).each_value do |given|
        @stored.concat(given.map(&.[2])) if given.uniq(&.[1]).size > 1
      end
      mounts = @scoped.reject(&.[1].delete(UNREAD).empty?).map(&.[2]).to_set
      held = reach(@apps | mounts | @stored)
      # Drop the names and calls that also read a held value but serve nothing.
      given = Set(::String).new
      @scoped.reject! do |from, _, to|
        next if !to.in?(held) || from.in?(held) || to.in?(mounts)
        # A call or default can serve what it is given in one more place.
        given << to if from.matches?(/\0[@?]/) && !from.in?(@builtins)
        true
      end
      nodes = reach(leaves, up: true)
      # What is known to be placed is not looked for elsewhere.
      placed = @scoped.select!(&.[2].in?(nodes)).reject(&.[0].matches?(/\A\*|\0class\0/)).map(&.[2]).to_set
      @scoped.reject! { |from, _, to| from.matches?(/\A\*|\0class\0/) && to.in?(placed) }
      @handed_on = reach(given & placed)
      (nodes - @scoped.map(&.[2]) - @opened).each { |node| @prefixes[node] = [node.in?(@apps) && !node.in?(@stored) ? "" : UNREAD] }
      propagate_mount_prefixes(@prefixes, @scoped) do |parent, child|
        marks = {COMPUTED, UNREAD}.select { |mark| parent.includes?(mark) || child.includes?(mark) }.join
        marks + normalize_route_prefix(parent.delete(UNREAD + COMPUTED), child.delete(UNREAD + COMPUTED))
      end
    end

    # Links what reads `routes` of a name or call to the mounts behind it, or to
    # the name or call itself if there is none.
    private def open_mounts
      held = @scoped.group_by(&.[0])
      opened = @scoped.select(&.[2].starts_with?(OPENED)).map(&.[2].lchop(OPENED)).uniq!.to_h do |node|
        mounts, seen, queue = [] of Edge, Set{node}, [{node, ""}]
        while entry = queue.pop?
          held[entry[0]]?.try &.each do |_, prefix, child|
            mark = entry[1].empty? && !prefix.includes?(UNREAD) ? "" : UNREAD
            child = child.lchop(OPENED)
            next mounts << {node, mark, child} if @mounts.includes?(child)
            queue << {child, mark} if !@content.has_key?(child) && seen.add?(child)
          end
        end
        {node, mounts}
      end
      @scoped = @scoped.flat_map do |from, prefix, to|
        mounts = opened[to.lchop(OPENED)] if to.starts_with?(OPENED)
        next [{from, prefix, to.lchop(OPENED)}] if mounts.nil? || mounts.empty?
        @opened << to.lchop(OPENED)
        mounts.map { |_, mark, mount| {from, prefix + mark, mount} }
      end
    end

    # What `nodes` hold, or what holds them, themselves included.
    private def reach(nodes : Set(::String), up : Bool = false, edges : Hash(::String, Array(Edge)) = @scoped.group_by(&.[up ? 2 : 0])) : Set(::String)
      seen, queue = nodes.dup, nodes.to_a
      while node = queue.pop?
        edges[node]?.try &.each { |from, _, to| (up ? from : to).tap { |other| queue << other if seen.add?(other) } }
      end
      seen
    end

    # The words of a file's import statements.
    private def import_words(path : ::String) : Set(::String)
      read_file_content(path).scan(/^[ \t]*(?:from[ \t][^\n]*?import\b[ \t]*(?:\([^)]*\)|(?:[^\n]*\\\r?\n)*[^\n]*)|import[ \t][^\n]*)/m).flat_map(&.[0].scan(/\w+|\*/).map(&.[0])).to_set
    end

    private def names_of(path : ::String) : Names
      @names[path] ||= Names.new(strings.source_index(path), strings.rebindings(path))
    end

    # The bindings of a file by name. An instance holds what its class binds.
    private def link_names(path : ::String)
      index = strings.source_index(path)
      {index.assignments, index.functions, index.classes}.each &.each do |item|
        node = node_of(path, item)
        klass = index.class_rows[item.name.starts_with?("self.") ? index.function_rows[item.scope]?.try(&.scope) : item.scope]?
        (@members[klass ? "*\0#{item.name.lchop("self.")}" : "**\0#{item.name}"] ||= [] of ::String) << node
        @scoped << {node_of(path, klass), UNREAD, node} if klass
        item.bases.each { |base| @scoped << {node, UNREAD, "**\0#{base.split('.').last}"} } if item.is_a?(Syntax::Declaration)
      end
    end

    private def node_of(path : ::String, item : Binding) : ::String
      "#{path}\0#{item.is_a?(Syntax::Declaration) ? strings.source_index(path).class_rows.has_key?(item.row) ? "class" : "()" : item.name}\0#{item.row}"
    end

    private def link(path : ::String, leaves : Set(::String))
      index = strings.source_index(path)
      slots = Noir::PythonValueSlots.new(read_file_content(path))
      slots.targets.each { |name| @loops << "#{path}\0#{name}\0-1" }
      # These calls read any name of the file.
      @stored.concat(index.assignments.map { |item| node_of(path, item) }) if index.calls.any? { |call| call.callee.in?("globals", "locals", "vars") && call.args.empty? }
      # A decorator can do anything with what its function returns.
      index.functions.each do |item|
        @stored << node_of(path, item) if index.decorators[item.row]?.try(&.any? { |name| !nodes_for(path, name, item.scope, item.row).empty? })
      end
      # What takes routes away again leaves a list or router not known.
      index.assignments.each do |item|
        @altered.concat(holders_for(path, item.name.rchop(".routes"), item.scope, item.row)) if item.name.ends_with?(".routes") && !item.name.starts_with?("self.")
      end
      index.calls.each_with_index do |call, position|
        @altered.concat(holders_for(path, call.receiver, call.scope, call.row)) if call.name.in?("clear", "remove", "pop") && !call.receiver.empty?
        node = "#{path}\0@#{call.start_byte}:#{call.end_byte}"
        site = slots.calls[{call.start_byte, call.end_byte}]? || next
        renamed = names_of(path).imports[call.callee]?.try &.find { |item| item.target.matches?(/\A(?:starlette|fastapi|litestar)\./) }
        name = renamed.try(&.target.split('.').last) || call.name
        # Litestar's `asgi(path)(app)` is a mount.
        inner = index.calls[position + 1]?.try { |item| item if item.name == "asgi" && item.start_byte == call.start_byte && item.keyword("is_mount") == "True" }
        if content = inner ? %w[0] : CONTENT[name]?
          @content[node] = content
          @mounts << node if inner || name.in?("Mount", "Host")
          prefix = ""
        else
          targets = site.hidden.includes?(call.callee.partition('.')[0]) ? ["?"] : nodes_for(path, call.callee, site.scope, call.row)
          prefix = targets.size == 1 && targets[0].includes?("\0()\0") ? "" : UNREAD
          connect([node], prefix, targets)
          @external << node if targets.empty?
          @builtins << node if targets.empty? && !names_of(path).imports.has_key?(call.callee.partition('.')[0])
          # `await app(scope, receive, send)` serves the app where the caller is.
          @stored.concat(targets.reject(&.matches?(/\A[*?]|\0(?:\(\)|class)\0/))) if call.args.size == 3
        end
        receiver = name.in?("mount", "host", "include_router", "add_route", "add_websocket_route")
        @apps.concat(site.slot.try { |slot| places(path, slot) << node unless slot.grown || slot.stored || slot.unsure || slot.call } || [node]) if name.in?(APPS)
        argument = name == "include_router" ? call.args.find(&.keyword.==("prefix")) : (inner || call).argument(0, "path") if inner || receiver || name.in?("Mount", "Route", "WebSocketRoute")
        if argument && name != "host"
          value = argument.literal || path_value(path, argument.value, site, call.row)
          @paths[node] = value if value
          prefix = argument.literal || COMPUTED + (value || UNREAD) unless leaves.includes?(node)
        end
        receiver ? connect(holders_for(path, call.receiver, site.scope, call.row), prefix, [node]) : put(path, site.slot, prefix, [site.opened ? OPENED + node : node])
      end
      slots.names.each do |name|
        values = nodes_for(path, name.text, name.scope, name.row)
        # A list mounted in the new list of its own name is left as it is read elsewhere.
        again = name.slot.call.try { |call| "#{path}\0@#{call.join(':')}".in?(@mounts) } && names_of(path).rows[name.row]?.try &.any? { |item| item.name == name.text && item.value.matches?(/\b#{Regex.escape(name.text)}\b/) }
        put(path, name.slot, again || values.any?(&.matches?(/\A\*|\0(?:\(\)|class)\0/)) ? UNREAD : "", values)
      end
    end

    # Gives `values` to what holds `slot`, or notes that anything can read them.
    private def put(path : ::String, slot : Noir::PythonValueSlots::Slot?, prefix : ::String, values : Array(::String))
      return connect(["?"], prefix, values) unless slot
      holders = places(path, slot)
      call = holders[0]? if slot.call && holders != ["?"]
      passed = call && !@content.has_key?(call)
      connect(holders, slot.unsure || passed ? UNREAD + prefix : prefix, values)
      if slot.stored || call.nil? && slot.call || passed && !@external.includes?(call)
        @stored.concat(values).delete("?")
      elsif passed && call
        values.each { |value| @handed << {call, slot.name, value} }
      end
    end

    # Several nodes on one side mean that the value is not certain.
    private def connect(places : Array(::String), prefix : ::String, values : Array(::String))
      prefix = UNREAD + prefix if places.size > 1 || values.size > 1
      places = ["?"] if places.empty?
      places.each { |place| values.each { |value| @scoped << {place, prefix, value} unless value.in?(place, "?") } }
    end

    # The nodes that hold the value in `slot`.
    private def places(path : ::String, slot : Noir::PythonValueSlots::Slot) : Array(::String)
      return holders_for(path, slot.name, slot.scope, slot.row) if slot.grown
      call = slot.call || return ["#{path}\0#{slot.name}\0#{slot.row}"]
      node = "#{path}\0@#{call.join(':')}"
      [@content[node]?.try(&.includes?(slot.name)) == false ? "?" : node]
    end

    # The nodes that an addition through `name` reaches.
    private def holders_for(path : ::String, name : ::String, scope : Int32?, row : Int32) : Array(::String)
      nodes_for(path, name, scope, row).map(&.lchop(OPENED))
    end

    # The nodes `name` can stand for where it is read, none if only code outside
    # the scan binds it, and `?` for a parameter.
    private def nodes_for(path : ::String, name : ::String, scope : Int32?, row : Int32, depth : Int32 = 0) : Array(::String)
      name = name.lchop('*')
      owner, _, attribute = name.rpartition('.')
      head = name.partition('.')[0]
      return ["*\0#{attribute}"] if depth > 8 || !name.matches?(Tornado::NAME_RE) || owner.in?("self", "cls")
      index, known = strings.source_index(path), names_of(path)
      same = !owner.empty? && attribute.in?("routes", "router") # `app.routes` holds what `app` holds
      if same && !imported(path).has_key?(owner) && !known.imports.has_key?(owner) && !known.items[owner]?.try(&.any? { |item| item.is_a?(Syntax::Declaration) && index.class_rows.has_key?(item.row) })
        found = nodes_for(path, owner, scope, row, depth + 1)
        found = opened(found) if attribute == "routes"
        return found.any?(&.starts_with?('*')) ? found << "**\0#{attribute}" : found
      end
      rebound = {head, "*"}.flat_map { |key| known.rebound[key]? || [] of Noir::TornadoRoutes::Rebinding }
      place = strings.binding_scope(path, head, scope)
      globals = rebound.select(&.declared).map(&.scope)
      items = (known.items[head]? || [] of Binding).select { |item| item.scope == place || item.scope.in?(globals) }
      param = index.function_rows[place]?.try(&.params.any?(&.name.lstrip('*').==(head)))
      latest = index.visible_binding(head, scope, row) if (param || items.size > 1) && place == scope && globals.empty?
      if latest.is_a?(Binding) && !(latest.is_a?(Syntax::Assignment) && latest.conditional)
        items, param = [latest], false if index.invalidations.none? { |item| item.conditional && item.row == latest.row && item.names.includes?(head) }
      end
      # A class attribute with one value.
      if items.size == 1 && !param && owner == head && (klass = items[0]).is_a?(Syntax::Declaration) && index.class_rows.has_key?(klass.row)
        bound = known.items[attribute]?.try(&.select { |item| item.scope == klass.row && item.is_a?(Syntax::Assignment) })
        return [node_of(path, bound[0])] if bound && bound.size == 1
      end
      return ["*\0#{attribute}"] unless owner.empty? || items.any?(Syntax::Import)
      found = items.flat_map do |item|
        next [node_of(path, item)] unless item.is_a?(Syntax::Import)
        inner = owner.lchop(item.name) # `b` of `import a` and `a.b.app`
        # The import graph has one entry for a name that several imports bind.
        target = imported(path)[owner.presence || name]? unless known.imports[item.name].any?(&.target.!=(item.target))
        target ||= strings.imported_symbol(path, item.target + inner)
        named = !target.nil? && !target[1].empty?
        next nodes_for(target[0], named ? target[1] : attribute, nil, Int32::MAX, depth + 1).try { |nodes| named && attribute == "routes" && same ? opened(nodes) : nodes } if target && (named ? same || owner.empty? : !owner.empty?)
        outside = target.nil? && {item.target, item.target.rpartition('.')[0]}.all? { |file| file.empty? || strings.module_file(path, file).nil? }
        outside ? [] of ::String : ["**\0#{attribute}", "**\0#{item.target.split('.').last}"]
      end
      target = "#{path}\0#{name}\0-1"
      found << target if @loops.includes?(target)
      # `a, b = b, a` gives a name what is not followed.
      param = true if known.pairs.includes?({place, head})
      # Only a builtin has no binding at all.
      found << (param ? "?" : "**\0#{name}") if param || items.empty? && found.empty? && (depth > 0 || !rebound.empty? || name == "setattr")
      found.uniq
    end

    private def opened(nodes : Array(::String)) : Array(::String)
      nodes.map { |node| node.matches?(/\A[*?#{OPENED}]|\0class\0/) ? node : OPENED + node }
    end

    private def imported(path : ::String) : Symbols
      @symbols[path] ||= Noir::ImportGraph::Python.find_imported_symbols(python_base_path_for(path), path, read_file_content(path))
    end

    # A certain value that Starlette accepts: empty, or starting with a slash.
    private def path_value(path : ::String, text : ::String, site : Noir::PythonValueSlots::Call, row : Int32) : ::String?
      expr = Noir::TornadoRoutes.expression(text)
      return if expr.nil? || expr.names.any? { |name| site.hidden.includes?(name.partition('.')[0]) }
      value = strings.certain_value(expr, path, site.scope, row)
      value if value && (value.empty? || value.starts_with?('/'))
    end

    private def emit_route(route : Route)
      contexts = handler_contexts(route)
      methods = route.ws ? ["GET"] : route.verbs
      methods = contexts.keys.reject(&.empty?) if methods.empty?
      methods = ["GET"] if methods.empty?
      path = route.url || @paths[route.node]? || return
      prefixes = @prefixes[route.node]? || [UNREAD]
      if route.url
        declared = @prefixes[route.owner]? || [""]
        if prefixes.none?(&.includes?(COMPUTED)) && prefixes.any?(&.includes?(UNREAD))
          prefixes = declared
        elsif route.node.in?(@handed_on)
          # Next to a computed path, a bare one only shows that it was not read.
          declared = declared.reject(&.empty?) if prefixes.any?(&.includes?(COMPUTED))
          prefixes = declared | prefixes
        end
      end
      prefixes.each do |prefix|
        known = prefix.delete(UNREAD + COMPUTED)
        url = normalize_route_url(known, path)
        url = static_route_path(url) if route.static
        methods.each do |method|
          params = extract_path_params(known + path)
          context = contexts[method]? || contexts[""]?
          context.try(&.first.each { |param| add_unique(params, param) })
          endpoint = Endpoint.new(url, method, params, Details.new(PathInfo.new(route.path, route.row + 1)))
          endpoint.protocol = "ws" if route.ws
          context.try(&.last.each { |callee| endpoint.push_callee(callee) })
          endpoint.mark_resolution("prefix") if prefix.includes?(UNREAD)
          result << endpoint
        end
      end
    end

    private def handler_contexts(route : Route) : Hash(::String, Tuple(Array(Param), Array(Callee)))
      contexts = {} of ::String => Tuple(Array(Param), Array(Callee))
      ref = route.handler || return contexts
      path, name = imported_symbol(@symbols[route.path], ref) || {route.path, ref}
      return contexts unless @sources.has_key?(path) || File.file?(path)
      source = @sources[path] ||= read_file_content(path)
      lines = @lines[path] ||= source.lines
      syntax = @syntax[path] ||= Syntax.parse(source)
      classes = @classes[path] ||= syntax.classes.to_h { |klass| {klass.name, klass.row} }
      functions = @functions[path] ||= syntax.functions.to_h { |function| {function.name, function.row} }
      if klass = classes[name]?
        members = syntax.methods_by_scope[klass]? || return contexts
      elsif row = functions[name]?
        members = [syntax.function_rows[row]]
      else
        return contexts
      end
      members.each do |member|
        if klass
          if route.ws
            next unless member.name.in?("on_connect", "on_receive", "on_disconnect")
          else
            next unless HTTP_METHODS.includes?(member.name)
          end
        end
        request = member.params.find { |arg| !arg.name.in?("self", "cls") }.try(&.name).to_s
        params, callees = starlette_handler_context(lines, member.row, request, path, definition_base_path: python_base_path_for(path), source: source)
        key = klass && !route.ws ? member.name.upcase : ""
        current = contexts[key] ||= {[] of Param, [] of Callee}
        current.first.concat(params)
        current.last.concat(callees)
      end
      contexts
    end
  end
end
