require "./python_route_extractor_ts"
require "../utils/top_level_split"

module Noir::TreeSitterPythonMcpExtractor
  alias Node = LibTreeSitter::TSNode
  alias Tree = Noir::TreeSitter
  alias Python = Noir::TreeSitterPythonRouteExtractor
  alias BindingKey = Tuple(Int32, String)

  enum SDK
    FastMCP
    MCPServer
    LowLevel
  end

  record Import, mod : String, name : String, local : String do
    def statement : String
      "from #{mod} import #{name} as #{local}"
    end

    def qualified : String
      return name if mod.empty?
      mod.ends_with?('.') ? "#{mod}#{name}" : "#{mod}.#{name}"
    end
  end

  alias ServerClass = SDK | Array(Import)
  record Server, sdk : ServerClass, name : String?, binding : String?, injected : Bool = false
  record Registration, server : Server | Import, kind : String, name : String, line : Int32,
    def_line : Int32? = nil, uri : String? = nil, name_resolved : Bool = true, schema_params : Array(String) = [] of String
  record CustomRoute, server : Server | Import, path : String, methods : Array(String), line : Int32, def_line : Int32
  record FileDeclarations, servers : Hash(String, Server), registrations : Array(Registration),
    custom_routes : Array(CustomRoute), classes : Hash(String, ServerClass), constructors : Array(Server)

  @@memo = {} of UInt64 => FileDeclarations
  @@memo_mutex = Mutex.new

  ExtractionResultCache.register_clearer do
    @@memo_mutex.synchronize { @@memo.clear }
  end

  def self.extract(source : String) : FileDeclarations
    key = ExtractionResultCache.source_fingerprint(source)
    ExtractionResultCache.fetch(@@memo, key, mutex: @@memo_mutex) do
      parser = Parser.new(source)
      Tree.parse_python(source) { |root| parser.extract(root) }
      FileDeclarations.new(parser.servers, parser.registrations, parser.custom_routes, parser.classes, parser.constructors)
    end
  end

  private class Parser
    CAPABILITIES    = {"tool", "prompt", "resource"}
    CUSTOM_ROUTE    = {"custom_route" => "GET"}
    BUILTIN_CLASSES = %w[bool bytes bytearray complex dict float frozenset int list memoryview object set str tuple type]

    record Parameter, type_hint : String?, definition : Node
    alias Binding = Node | Import | Parameter

    getter servers = {} of String => Server
    getter registrations = [] of Registration
    getter custom_routes = [] of CustomRoute
    getter classes = {} of String => ServerClass
    getter constructors = [] of Server
    @bindings = {} of BindingKey => Binding
    @plain_imports = {} of BindingKey => Set(String)
    @constructor_names = Set(String).new
    @local_classes = {} of Int32 => ServerClass?
    @file_sdk : SDK?
    @low_level_servers = [] of Server
    @low_level_tools = [] of Node
    @constants = {} of String => String

    def initialize(@source : String)
      @has_tool_schema = @source.includes?("inputSchema") || @source.includes?("input_schema")
    end

    def extract(root : Node)
      @constants = Python.module_strings(root, @source)
      Tree.walk(root) do |node|
        case Tree.node_type(node)
        when "assignment"                                then bind_assignment(node)
        when "for_statement", "augmented_assignment"     then bind_target(node, "left")
        when "named_expression"                          then bind_target(node, "name")
        when "parameters"                                then bind_parameters(node)
        when "function_definition", "class_definition"   then bind_definition(node)
        when "import_statement", "import_from_statement" then bind_imports(node)
        end
      end
      @bindings.each do |(row, name), value|
        next unless value.is_a?(Node)
        if Tree.node_type(value) == "class_definition"
          if owner = class_owner(value, Set(Int32).new)
            @constructor_names << name
            @classes[name] = owner if row == -1
          end
        end
      end
      @bindings.each do |(row, name), value|
        next unless row == -1 && value.is_a?(Node)
        if server = server_assignment(value, name)
          @servers[name] = server
        end
      end

      Tree.walk(root) do |node|
        case Tree.node_type(node)
        when "decorated_definition" then collect_decorators(node)
        when "call"                 then collect_call(node)
        end
      end
      @low_level_tools.each { |tool| collect_low_level_tool(tool) }
      @registrations.sort_by!(&.line)
    end

    private def text(node : Node) : String
      Tree.node_text(node, @source)
    end

    private def class_row(node : Node) : Int32?
      current = Tree.parent(node)
      while current
        return Tree.node_start_row(current) if Tree.node_type(current) == "class_definition"
        current = Tree.parent(current)
      end
    end

    # Class bodies have their own bindings, but methods do not close over them.
    private def scopes(node : Node) : Array(Int32)
      current = Tree.parent(node)
      while current
        case Tree.node_type(current)
        when "function_definition"
          return Python.enclosing_function_rows(node) << -1
        when "class_definition"
          return [Tree.node_start_row(current), -1]
        end
        current = Tree.parent(current)
      end
      [-1]
    end

    private def binding(name : String, node : Node) : Tuple(Int32, Binding)?
      rows = scopes(node)
      if name.starts_with?("self.")
        owner = class_row(node) || return
        rows = [owner]
      end
      rows.each do |row|
        if value = @bindings[{row, name}]?
          return {row, value}
        end
      end
    end

    private def bind_assignment(node : Node)
      left = Tree.field(node, "left") || return
      name = text(left)
      case Tree.node_type(left)
      when "identifier"
        row = scopes(node).first
      when "attribute"
        return unless name.matches?(/\Aself\.\w+\z/) && (row = class_row(node))
      else
        bind_pattern(left, node, scopes(node).first)
        return
      end
      @bindings[{row, name}] = node
    end

    private def bind_target(node : Node, field : String)
      target = Tree.field(node, field) || return
      bind_pattern(target, node, scopes(node).first)
    end

    private def bind_pattern(target : Node, statement : Node, row : Int32)
      case Tree.node_type(target)
      when "identifier"
        @bindings[{row, text(target)}] = statement
      when "list_pattern", "tuple_pattern", "pattern_list", "list_splat_pattern"
        Tree.each_named_arg(target) { |child| bind_pattern(child, statement, row) }
      end
    end

    private def bind_parameters(node : Node)
      definition = Tree.parent(node) || return
      row = scopes(node).first
      Tree.each_named_arg(node) do |param|
        name = Tree.node_type(param) == "identifier" ? param : Tree.field(param, "name") || Tree.first_named_arg(param)
        next unless name
        if {"list_splat_pattern", "dictionary_splat_pattern"}.includes?(Tree.node_type(name))
          name = Tree.first_named_arg(name) || next
        end
        next unless Tree.node_type(name) == "identifier"
        type_hint = Tree.field(param, "type").try { |type| text(type) }
        @bindings[{row, text(name)}] = Parameter.new(type_hint, definition)
      end
    end

    private def bind_definition(node : Node)
      name = Tree.field(node, "name") || return
      @bindings[{scopes(node).first, text(name)}] = node
    end

    private def bind_imports(node : Node)
      from = nil.as(String?)
      row = scopes(node).first
      Tree.each_named_arg(node) do |child|
        kind = Tree.node_type(child)
        if from.nil? && Tree.node_type(node) == "import_from_statement"
          from = text(child)
          note_sdk_import(from)
          next
        end
        case kind
        when "dotted_name"
          name = text(child)
          if from
            local = name
          else
            local = name.split('.', 2).first
            (@plain_imports[{row, local}] ||= Set(String).new) << name
          end
        when "aliased_import"
          name_node = Tree.field(child, "name") || next
          alias_node = Tree.field(child, "alias") || next
          name, local = text(name_node), text(alias_node)
        else
          next
        end
        imported = Import.new(from || "", name, local)
        @bindings[{row, local}] = imported
        note_sdk_import(imported.qualified)
        @constructor_names << local if sdk_class(imported.qualified)
      end
    end

    private def namespace?(name : String, prefix : String) : Bool
      name == prefix || name.starts_with?("#{prefix}.")
    end

    private def fastmcp_namespace?(name : String) : Bool
      name == "mcp.server.FastMCP" || namespace?(name, "fastmcp") || namespace?(name, "mcp.server.fastmcp")
    end

    private def note_sdk_import(name : String)
      if fastmcp_namespace?(name)
        @file_sdk = SDK::FastMCP
        @constructor_names << "FastMCP"
      elsif namespace?(name, "mcp.server")
        @file_sdk ||= SDK::MCPServer
        @constructor_names << "FastMCP" << "MCPServer" << "Server"
      end
    end

    # Resolve an SDK symbol through the Python import that binds its first segment.
    private def symbol(name : String, site : Node) : String?
      head, dot, tail = name.partition('.')
      row, imported = binding(head, site) || return
      return unless imported.is_a?(Import)
      unless imported.mod.empty?
        return "#{imported.qualified}#{dot}#{tail}"
      end
      if imported.local == imported.name.split('.', 2).first
        prefixes = @plain_imports[{row, head}]? || return
        name if prefixes.any? { |prefix| name == prefix || name.starts_with?("#{prefix}.") }
      else
        "#{imported.name}#{dot}#{tail}"
      end
    end

    private def sdk_class(qualified : String?) : SDK?
      case qualified
      when /\A(?:fastmcp|mcp\.server\.fastmcp)\.(?:\w+\.)*FastMCP\z/, "mcp.server.FastMCP" then SDK::FastMCP
      when /\Amcp\.server\.mcpserver\.(?:\w+\.)*MCPServer\z/, "mcp.server.MCPServer"       then SDK::MCPServer
      when "mcp.server.lowlevel.Server", "mcp.server.Server"                               then SDK::LowLevel
      end
    end

    private def class_owner(definition : Node, seen : Set(Int32)) : ServerClass?
      row = Tree.node_start_row(definition)
      return @local_classes[row] if @local_classes.has_key?(row)
      return unless seen.add?(row)
      bases = Tree.field(definition, "superclasses")
      imported = [] of Import
      if bases
        Tree.each_named_arg(bases) do |base|
          reference = reference_name(base) || next
          case owner = reference_class(reference, definition, seen)
          when SDK           then return @local_classes[row] = owner
          when Array(Import) then imported.concat(owner)
          end
        end
      end
      @local_classes[row] = imported.empty? ? nil : imported
    end

    # A known class without an SDK blocks the import-based parameter fallback.
    private def reference_class(name : String, site : Node, seen = Set(Int32).new) : (ServerClass | Symbol)?
      if qualified = symbol(name, site)
        if sdk = sdk_class(qualified)
          return sdk
        end
        return if {"typing.Any", "typing_extensions.Any"}.includes?(qualified)
        imported = binding(name, site).try(&.last)
        return [imported] if imported.is_a?(Import) && !imported.mod.empty?
        if name.includes?('.')
          mod, _, member = qualified.rpartition('.')
          return [Import.new(mod, member, member)] unless mod.empty?
        end
        return :non_server
      end
      definition = binding(name, site).try(&.last)
      if definition.is_a?(Node) && Tree.node_type(definition) == "class_definition"
        class_owner(definition, seen) || :non_server
      elsif BUILTIN_CLASSES.includes?(name)
        :non_server
      end
    end

    private def reference_name(node : Node) : String?
      node = Tree.unwrap_expression(node)
      if Tree.node_type(node) == "subscript"
        node = Tree.field(node, "value") || return
      end
      text(node) if {"identifier", "attribute"}.includes?(Tree.node_type(node))
    end

    # Peel union/optional wrappers even inside a quoted forward annotation.
    # Annotated metadata is never a candidate type.
    private def annotation_names(type_hint : String, depth = 0) : Array(String)
      return [] of String if depth >= 16
      type_hint = type_hint.strip
      if (quote = type_hint[0]?) && {'\'', '"'}.includes?(quote) && type_hint.ends_with?(quote)
        return annotation_names(type_hint.strip(quote), depth + 1)
      end
      if type_hint.starts_with?('(') && type_hint.ends_with?(')')
        return annotation_names(type_hint[1...-1], depth + 1)
      end
      parts = TopLevelSplit.split(type_hint, '|', TopLevelSplit::Rules::PYTHON)
      if parts.size > 1
        return parts.flat_map { |part| annotation_names(part, depth + 1) }
      end
      if wrapper = type_hint.match(/\A([\w.]+)\s*\[([\s\S]*)\]\z/)
        types = TopLevelSplit.split(wrapper[2], ',', TopLevelSplit::Rules::PYTHON)
        case wrapper[1].split('.').last
        when "Optional", "Annotated"
          return types.first?.try { |inner| annotation_names(inner, depth + 1) } || [] of String
        when "Union"
          return types.flat_map { |inner| annotation_names(inner, depth + 1) }
        else
          return [wrapper[1]]
        end
      end
      type_hint.matches?(/\A[\w.]+\z/) ? [type_hint] : [] of String
    end

    private def injected_server(parameter : Parameter, name : String) : Server?
      if type_hint = parameter.type_hint
        known_non_server = false
        imported = [] of Import
        annotation_names(type_hint).each do |type|
          case owner = reference_class(type, parameter.definition)
          when SDK
            return Server.new(owner, nil, name, injected: true) unless owner.low_level?
            known_non_server = true
          when Array(Import)
            imported.concat(owner)
          when Symbol
            known_non_server = true
          end
        end
        return Server.new(imported, nil, name, injected: true) unless imported.empty?
        return if known_non_server
      end
      if owner = @file_sdk
        Server.new(owner, nil, name, injected: true)
      end
    end

    private def server_assignment(assignment : Node, name : String) : Server?
      return if @constructor_names.empty? || Tree.node_type(assignment) != "assignment"
      value = Tree.field(assignment, "right").try { |node| Tree.unwrap_expression(node) } || return
      return unless Tree.node_type(value) == "call"
      server_call(value, name) || factory_server(value, name)
    end

    # Some modules construct their server in a local factory. Follow a single
    # direct return of an SDK constructor, without evaluating arguments or branches.
    private def factory_server(call : Node, name : String) : Server?
      function = Tree.field(call, "function") || return
      return unless Tree.node_type(function) == "identifier"
      definition = binding(text(function), call).try(&.last)
      return unless definition.is_a?(Node) && Tree.node_type(definition) == "function_definition"
      body = Tree.field(definition, "body") || return
      tail = nil
      Tree.each_named_arg(body) { |statement| tail = statement }
      return unless tail && Tree.node_type(tail) == "return_statement"
      constructor = Tree.first_named_arg(tail).try { |node| Tree.unwrap_expression(node) } || return
      return unless Tree.node_type(constructor) == "call" && (server = server_call(constructor, name))

      row = Tree.node_start_row(definition)
      returns = 0
      Tree.walk(body) do |node|
        returns += 1 if Tree.node_type(node) == "return_statement" && Python.enclosing_function_rows(node).first? == row
      end
      server if returns == 1
    end

    private def server_call(call : Node, binding_name : String? = nil) : Server?
      function = Tree.field(call, "function") || return
      reference = reference_name(function) || return
      return unless @constructor_names.includes?(reference.split('.').last)
      sdk = sdk_class(symbol(reference, call))
      unless sdk
        definition = binding(reference, call).try(&.last)
        return unless definition.is_a?(Node) && Tree.node_type(definition) == "class_definition"
        sdk = class_owner(definition, Set(Int32).new) || return
      end
      arg = argument(call, "name", 0)
      name = arg.try { |value| string_or_constant(value, call) }
      Server.new(sdk, name, binding_name.try(&.lchop("self.")))
    end

    private def receiver_server(receiver : Node, site : Node, *, allow_injected = true) : (Server | Import)?
      name = text(receiver)
      _, value = binding(name, site) || return
      case value
      when Import
        value unless value.mod.empty?
      when Parameter
        return unless allow_injected
        {"self", "cls"}.includes?(name) ? instance_server(site) : injected_server(value, name)
      when Node
        if server = server_assignment(value, name)
          return server unless server.sdk == SDK::LowLevel
        end
        return unless allow_injected && name.starts_with?("self.") && Tree.node_type(value) == "assignment"
        right = Tree.field(value, "right") || return
        right = Tree.unwrap_expression(right)
        return unless Tree.node_type(right) == "identifier"
        parameter = binding(text(right), value).try(&.last)
        injected_server(parameter, name.lchop("self.")) if parameter.is_a?(Parameter)
      end
    end

    # `self.tool(...)` registers on the instance, so the enclosing class has to
    # be a server class. The `self` of any other class is not a server,
    # whatever the file imports.
    private def instance_server(site : Node) : Server?
      definition = Tree.parent(site)
      while definition && Tree.node_type(definition) != "class_definition"
        definition = Tree.parent(definition)
      end
      return unless definition
      owner = class_owner(definition, Set(Int32).new) || return
      return if owner.is_a?(SDK) && owner.low_level?
      Server.new(owner, nil, Tree.field(definition, "name").try { |name| text(name) }, injected: true)
    end

    private def collect_decorators(node : Node)
      definition = Tree.field(node, "definition") || return
      return unless Tree.node_type(definition) == "function_definition"
      name = Tree.field(definition, "name") || return
      Tree.each_named_arg(node) do |decorator|
        next unless Tree.node_type(decorator) == "decorator"
        expr = Tree.first_named_arg(decorator).try { |expression| Tree.unwrap_expression(expression) } || next
        def_line = Tree.node_start_row(definition)
        if Tree.node_type(expr) == "call" && (function = Tree.field(expr, "function")) &&
           Tree.field(function, "attribute").try { |attribute| text(attribute) == "custom_route" }
          collect_custom_route(expr, function, decorator, def_line)
        else
          register(expr, decorator, text(name), def_line)
        end
      end
    end

    private def collect_custom_route(call : Node, function : Node, decorator : Node, def_line : Int32)
      receiver = Tree.field(function, "object") || return
      server = receiver_server(receiver, decorator, allow_injected: false) || return
      route = Python.decode_route_call(call, @source, nil, CUSTOM_ROUTE, strings: @constants, dotted_receiver: true) || return
      _, _, paths, methods, _, _ = route
      @custom_routes << CustomRoute.new(server, paths.first, methods, Tree.node_start_row(decorator) + 1, def_line)
    end

    private def collect_call(node : Node)
      function = Tree.field(node, "function").try { |expression| Tree.unwrap_expression(expression) } || return
      case Tree.node_type(function)
      when "call"
        handler = argument(node, "", 0) || return
        register_handler(function, node, handler)
      when "attribute"
        attribute = Tree.field(function, "attribute") || return
        case text(attribute)
        when "add_tool"
          handler = argument(node, "fn", 0) || return
          register_handler(node, node, handler)
          return
        when "tool", "prompt"
          if handler = direct_handler(node)
            register_handler(node, node, handler, direct: true)
          end
          return
        end
      end
      reference = reference_name(function) || return
      if server = server_call(node)
        if server.sdk == SDK::LowLevel
          @low_level_servers << server
        elsif server.name
          @constructors << server
        end
      elsif @has_tool_schema && {"mcp.Tool", "mcp.types.Tool"}.includes?(symbol(reference, node))
        @low_level_tools << node
      end
    end

    private def direct_handler(call : Node) : Node?
      handler = argument(call, "", 0).try { |expression| Tree.unwrap_expression(expression) } || return
      return unless {"identifier", "attribute", "lambda"}.includes?(Tree.node_type(handler))
      return if string_or_constant(handler, call)
      if Tree.node_type(handler) == "identifier"
        assignment = binding(text(handler), call).try(&.last)
        if assignment.is_a?(Node) && Tree.node_type(assignment) == "assignment"
          assigned = Tree.field(assignment, "right").try { |expression| Tree.unwrap_expression(expression) }
          return if assigned && ({"string", "concatenated_string"}.includes?(Tree.node_type(assigned)) || string_or_constant(assigned, assignment))
        end
      end

      # A decorator or the inner call of a decorator factory already has
      # its own registration path.
      expression = call
      parent = Tree.parent(expression)
      while parent && Tree.node_type(parent) == "parenthesized_expression"
        expression = parent
        parent = Tree.parent(expression)
      end
      if parent
        case Tree.node_type(parent)
        when "decorator"
          return
        when "call"
          return if Tree.field(parent, "function").try(&.id) == expression.id
        end
      end
      handler
    end

    private def register_handler(registration : Node, site : Node, handler : Node, *, direct : Bool = false)
      handler = Tree.unwrap_expression(handler)
      wrapper = nil
      if Tree.node_type(handler) == "call" && (function = Tree.field(handler, "function")) &&
         (text(function) == "Tool.from_function" || symbol(text(function), handler).try(&.ends_with?(".Tool.from_function")))
        wrapper = handler
        handler = argument(handler, "fn", 0).try { |node| Tree.unwrap_expression(node) } || return
      end
      reference = text(handler)
      name = reference.split('.').last
      def_line = nil
      # A bare name that holds the function (a parameter, a loop variable, the
      # result of a call) is not the name it is registered under.
      named = true
      if {"identifier", "attribute"}.includes?(Tree.node_type(handler))
        definition = handler_binding(reference, site)
        variable = Tree.node_type(handler) == "identifier"
        case definition
        when Import
          name = definition.name unless definition.mod.empty?
        when Node
          case Tree.node_type(definition)
          when "function_definition" then def_line = Tree.node_start_row(definition)
          when "class_definition"
          else named = !variable
          end
        else
          named = !variable
        end
      else
        name = reference
        named = false
      end
      register(registration, site, name, def_line, wrapper, handler_named: named, direct: direct)
    end

    private def handler_binding(reference : String, site : Node) : Binding?
      head, dot, method = reference.partition('.')
      value = binding(head, site).try(&.last)
      return value if dot.empty?

      row = if head == "self"
              class_row(site)
            elsif value.is_a?(Node) && Tree.node_type(value) == "class_definition"
              Tree.node_start_row(value)
            end
      @bindings[{row, method}]? if row
    end

    private def register(expression : Node, site : Node, handler : String, def_line : Int32?, wrapper : Node? = nil,
                         *, handler_named : Bool = true, direct : Bool = false)
      call = Tree.node_type(expression) == "call" ? expression : nil
      function = call ? Tree.field(call, "function") : expression
      return unless function && Tree.node_type(function) == "attribute"
      attribute = Tree.field(function, "attribute") || return
      kind = text(attribute)
      return unless CAPABILITIES.includes?(kind) || (kind == "add_tool" && Tree.node_type(site) == "call")
      receiver = Tree.field(function, "object") || return
      server = receiver_server(receiver, site) || return

      explicit = nil
      uri = nil
      if call
        case kind
        when "resource"
          uri = argument(call, "uri", 0).try { |node| string_or_constant(node, site) }
          explicit = argument(call, "name")
        when "add_tool"
          explicit = argument(call, "name", 1) || wrapper.try { |node| argument(node, "name", 1) }
          kind = "tool"
        else
          explicit = argument(call, "name", direct ? 1 : 0)
        end
      end
      literal = explicit.try { |node| string_or_constant(node, site) }
      name = literal || explicit.try { |node| text(node) } || handler
      @registrations << Registration.new(server, kind, name, Tree.node_start_row(site) + 1,
        def_line, uri, name_resolved: explicit ? !literal.nil? : handler_named)
    end

    private def string_or_constant(node : Node, site : Node) : String?
      node = Tree.unwrap_expression(node)
      if Tree.node_type(node) == "identifier"
        name = text(node)
        @constants[name]? if binding(name, site).try(&.first) == -1
      else
        Python.string_literal(node, @source)
      end
    end

    private def collect_low_level_tool(call : Node)
      schema = argument(call, "input_schema") || argument(call, "inputSchema") || return
      name = argument(call, "name").try { |node| Python.string_literal(node, @source) } || return
      properties = dictionary_entries(schema).find { |key, _| key == "properties" }
      params = properties ? dictionary_entries(properties[1]).map(&.first) : [] of String
      # With multiple constructors a Tool can belong to any of them.
      server = (@low_level_servers.first if @low_level_servers.size == 1) || Server.new(SDK::LowLevel, nil, nil)
      @registrations << Registration.new(server, "tool", name, Tree.node_start_row(call) + 1, schema_params: params)
    end

    private def dictionary_entries(node : Node) : Array(Tuple(String, Node))
      entries = [] of Tuple(String, Node)
      node = Tree.unwrap_expression(node)
      return entries unless Tree.node_type(node) == "dictionary"
      Tree.each_named_arg(node) do |pair|
        key = Tree.field(pair, "key").try { |key_node| Python.string_literal(key_node, @source) } || next
        value = Tree.field(pair, "value") || next
        entries << {key, value}
      end
      entries
    end

    private def argument(call : Node, keyword : String, index : Int32? = nil) : Node?
      args = Tree.field(call, "arguments") || return
      positional = nil
      i = 0
      Tree.each_named_arg(args) do |arg|
        if Tree.node_type(arg) == "keyword_argument"
          key = Tree.field(arg, "name")
          return Tree.field(arg, "value") if key && text(key) == keyword
        else
          positional = arg if i == index
          i += 1
        end
      end
      positional
    end
  end
end
