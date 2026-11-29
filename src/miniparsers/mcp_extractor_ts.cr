require "./js_ts_ast_helpers"
require "./js_callee_extractor"

module Noir
  # Reads declarations from JS/TS syntax. The caller supplies imported source
  # on demand, so neither this extractor nor an imported module walks files.
  class TreeSitterMcpExtractor
    include JSTSAstHelpers

    alias Node = LibTreeSitter::TSNode
    alias TS = TreeSitter

    record Import, source : String, path : String, exported : String?
    record Registration, kind : String, name : String, name_resolved : Bool,
      line : Int32, params : Array(String), uri : String?,
      handler : Handler?, callees : Array(JSCalleeExtractor::Entry)
    record FileResult, registrations : Array(Registration), server_names : Array(String)
    private record Binding, value : Node?

    METHOD_KINDS = {
      "registerTool" => "tool", "registerResource" => "resource", "registerPrompt" => "prompt",
      "tool" => "tool", "resource" => "resource", "prompt" => "prompt",
    }
    ANNOTATIONS = {"title", "readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"}
    FUNCTIONS   = {"arrow_function", "function_expression", "function_declaration",
                   "generator_function", "generator_function_declaration", "method_definition"}
    REFERENCES = {"identifier", "member_expression", "subscript_expression"}
    STRINGS    = {"string", "template_string"}
    MAX_HOPS   = 16

    SDK_TYPE_MODULES = %w[@modelcontextprotocol/sdk @modelcontextprotocol/server @modelcontextprotocol/core @modelcontextprotocol/client]

    def self.extract(source : String, path : String = "source.ts", in_package : Bool = false,
                     include_callees : Bool = false, imports : Proc(String, Import?)? = nil, *, via_workspace : Bool = false) : FileResult?
      has_sdk_marker = !in_package && source.includes?("@modelcontextprotocol/")
      return unless in_package || via_workspace || has_sdk_marker
      result = nil
      TS.parse_js_family(source, path) do |root|
        extractor = new(source, path, root, include_callees, imports)
        full_scope = in_package || (has_sdk_marker && extractor.sdk_import?(root))
        result = extractor.extract(workspace_only: !full_scope) if full_scope || via_workspace
      end
      result
    end

    protected def initialize(@source : String, @path : String, @root : Node, @include_callees : Bool,
                             @imports : Proc(String, Import?)? = nil)
    end

    protected def sdk_import?(node : Node) : Bool
      specifier = case TS.node_type(node)
                  when "import_statement"
                    TS.field(node, "source")
                  when "call_expression"
                    if TS.field(node, "function").try { |fn| text(fn).in?("require", "import") }
                      TS.field(node, "arguments").try { |args| TS.first_named_arg(args) }
                    end
                  end
      if package = literal(specifier)
        return true if package.starts_with?("@modelcontextprotocol/") && !client_import?(package)
      end
      TS.each_named_child(node) { |child| return true if sdk_import?(child) }
      false
    end

    private def client_import?(package : String) : Bool
      package.in?("@modelcontextprotocol/client", "@modelcontextprotocol/sdk/client") ||
        package.starts_with?("@modelcontextprotocol/client/") || package.starts_with?("@modelcontextprotocol/sdk/client/")
    end

    protected def extract(*, workspace_only : Bool) : FileResult
      registrations = [] of Registration
      server_names = [] of String
      TS.walk(@root) do |node|
        case TS.node_type(node)
        when "call_expression"
          call_registration(node, workspace_only).try { |entry| registrations << entry }
        when "object"
          tool_object(node).try { |entry| registrations << entry } unless workspace_only
        when "new_expression"
          server_name(node).try { |name| server_names << name }
        end
      end
      FileResult.new(registrations, server_names.uniq)
    end

    private def text(node : Node) : String
      TS.node_text(node, @source)
    end

    protected def literal(node : Node?) : String?
      return unless node
      node = TS.unwrap_expression(node)
      return unless STRINGS.includes?(TS.node_type(node))
      TS.each_named_child(node) { |child| return if TS.node_type(child) == "template_substitution" }
      decode_string(node, @source)
    end

    private def property(node : Node) : {String, Node}?
      case TS.node_type(node)
      when "shorthand_property_identifier"
        {text(node), node}
      when "pair"
        key = TS.field(node, "key") || return
        value = TS.field(node, "value") || return
        name = TS.node_type(key) == "property_identifier" ? text(key) : literal(key)
        {name, value} if name
      end
    end

    protected def property_value(node : Node, wanted : String) : Node?
      return unless TS.node_type(node) == "object"
      TS.each_named_arg(node) do |child|
        entry = property(child)
        return entry[1] if entry && entry[0] == wanted
      end
      nil
    end

    protected def arguments(node : Node) : Array(Node)
      args = [] of Node
      TS.field(node, "arguments").try do |list|
        TS.each_named_arg(list) { |arg| args << TS.unwrap_expression(arg) }
      end
      args
    end

    protected def member_name(node : Node) : String?
      case TS.node_type(node)
      when "member_expression"
        TS.field(node, "property").try { |prop| text(prop) }
      when "subscript_expression"
        literal(TS.field(node, "index"))
      end
    end

    protected def constructor_name(node : Node) : String?
      constructor = TS.field(node, "constructor") || return
      TS.node_type(constructor) == "identifier" ? text(constructor) : member_name(constructor)
    end

    private def server_name(node : Node) : String?
      return unless constructor_name(node).in?("McpServer", "Server")
      config = arguments(node).first? || return
      with_value(config, allow_import: false) { |owner, value| owner.literal(owner.property_value(value, "name")) }
    end

    private def call_registration(call : Node, workspace_only : Bool) : Registration?
      fn = TS.field(call, "function") || return
      method = member_name(fn) || return
      kind = METHOD_KINDS[method]? || return
      args = arguments(call)
      registered_name = args.first? || return
      modern = method != kind
      callback = args.last
      if workspace_only
        return unless modern && workspace_call_shape?(kind, args)
      elsif modern
        return if args.size < (kind == "resource" ? 4 : 3)
      else
        return unless legacy_call?(kind, args)
      end

      handler, callees = callback_facts(callback)
      return if workspace_only && !handler.try(&.line)

      name, resolved = readable_name(registered_name, resolve_const: true)
      keys = case kind
             when "tool", "prompt"
               modern ? config_keys(args[1], kind) : legacy_keys(args[1...-1], kind)
             end
      uri = resource_uri(args[1]) if kind == "resource"
      Registration.new(kind, name, resolved, TS.call_name_row(call) + 1, keys || [] of String, uri, handler, callees)
    end

    private def workspace_call_shape?(kind : String, args : Array(Node)) : Bool
      resource = kind == "resource"
      return false unless args.size == (resource ? 4 : 3)
      name_type = TS.node_type(args[0])
      return false unless STRINGS.includes?(name_type) || REFERENCES.includes?(name_type)

      if resource
        valid_uri = with_value(args[1]) do |owner, uri|
          type = TS.node_type(uri)
          STRINGS.includes?(type) || (type == "new_expression" && owner.constructor_name(uri) == "ResourceTemplate")
        end
        return false unless valid_uri
      end
      with_value(args[-2]) { |_, config| TS.node_type(config) == "object" } || false
    end

    private def legacy_call?(kind : String, args : Array(Node)) : Bool
      minimum, maximum = case kind
                         when "tool"     then {2, 5}
                         when "resource" then {3, 4}
                         else                 {2, 4}
                         end
      return false unless args.size.in?(minimum..maximum)
      return false unless TS.node_type(args.first).in?("string", "template_string", "identifier")
      callback = args.last
      type = TS.node_type(callback)
      return true if FUNCTIONS.includes?(type)
      return false unless REFERENCES.includes?(type)
      # A known scalar or object is not a callback. An imported or passed-in
      # reference can be a callback even when its definition is unavailable.
      declaration = local_binding(callback).try(&.value) if type == "identifier"
      return true unless declaration
      declaration_type = TS.node_type(TS.unwrap_expression(declaration))
      FUNCTIONS.includes?(declaration_type) || REFERENCES.includes?(declaration_type) || declaration_type == "call_expression"
    end

    private def readable_name(node : Node, resolve_const : Bool) : {String, Bool}
      name = if resolve_const
               with_value(node) { |owner, value| owner.literal(value) }
             else
               literal(node)
             end
      return {name, true} if name
      node = TS.unwrap_expression(node)
      {identifier?(node) ? text(node) : "dynamic", false}
    end

    private def config_keys(config : Node, kind : String) : Array(String)?
      key = kind == "tool" ? "inputSchema" : "argsSchema"
      with_value(config) do |owner, value|
        owner.property_value(value, key).try { |schema| owner.schema_keys(schema) }
      end
    end

    private def legacy_keys(options : Array(Node), kind : String) : Array(String)?
      options = options.skip(1) if options.first?.try { |first| STRINGS.includes?(TS.node_type(first)) }
      shape = options.first? || return
      with_value(shape) do |owner, value|
        # A second option is the annotation argument, making the first
        # option unambiguously the schema even if its keys resemble hints.
        next if kind == "tool" && options.size == 1 && owner.annotations?(value)
        owner.schema_keys(value)
      end
    end

    protected def annotations?(node : Node) : Bool
      return false unless TS.node_type(node) == "object"
      found = false
      TS.each_named_arg(node) do |child|
        entry = property(child)
        return false unless entry && ANNOTATIONS.includes?(entry[0])
        value = TS.unwrap_expression(entry[1])
        type = TS.node_type(value)
        unless identifier?(value) || REFERENCES.includes?(type) || type == "undefined"
          return false unless entry[0] == "title" ? STRINGS.includes?(type) : type.in?("true", "false")
        end
        found = true
      end
      found
    end

    private def tool_object(node : Node) : Registration?
      schema = property_value(node, "inputSchema") || return
      name_node = property_value(node, "name") || return
      return unless TS.node_type(TS.unwrap_expression(name_node)) == "string" || tool_declaration_evidence
      name, resolved = readable_name(name_node, resolve_const: false)
      Registration.new("tool", name, resolved, TS.node_start_row(node) + 1,
        schema_keys(schema) || [] of String, nil, nil, [] of JSCalleeExtractor::Entry)
    end

    private getter tool_declaration_evidence : Bool do
      @source.includes?("Tool") && tool_declaration_evidence?(@root)
    end

    private def tool_declaration_evidence?(node : Node) : Bool
      case TS.node_type(node)
      when "identifier", "shorthand_property_identifier"
        return true if text(node) == "ListToolsRequestSchema"
      when "property_identifier"
        if text(node) == "ListToolsRequestSchema" && TS.parent(node).try { |parent| TS.node_type(parent) == "member_expression" }
          return true
        end
      when "import_specifier"
        return true if sdk_tool_type_import?(node)
      end
      TS.each_named_child(node) { |child| return true if tool_declaration_evidence?(child) }
      false
    end

    private def sdk_tool_type_import?(specifier : Node) : Bool
      return false unless TS.field(specifier, "name").try { |name| text(name) == "Tool" }
      while parent = TS.parent(specifier)
        if TS.node_type(parent) == "import_statement"
          package = literal(TS.field(parent, "source")) || return false
          return SDK_TYPE_MODULES.any? { |sdk| package == sdk || package.starts_with?("#{sdk}/") }
        end
        specifier = parent
      end
      false
    end

    protected def object_keys(node : Node) : Array(String)?
      return unless TS.node_type(node) == "object"
      keys = [] of String
      TS.each_named_arg(node) { |child| property(child).try { |entry| keys << entry[0] } }
      keys.uniq
    end

    protected def schema_keys(node : Node, depth : Int32 = 0) : Array(String)?
      return if depth >= MAX_HOPS
      with_value(node) do |owner, value|
        case TS.node_type(value)
        when "object"
          type = owner.literal(owner.property_value(value, "type"))
          properties = owner.property_value(value, "properties")
          if type == "object"
            properties ? owner.with_value(properties) { |context, shape| context.object_keys(shape) } : [] of String
          else
            owner.object_keys(value)
          end
        when "call_expression"
          owner.call_schema_keys(value, depth + 1)
        when "member_expression", "subscript_expression"
          if owner.member_name(value) == "shape"
            TS.field(value, "object").try { |schema| owner.schema_keys(schema, depth + 1) }
          end
        end
      end
    end

    protected def call_schema_keys(call : Node, depth : Int32) : Array(String)?
      fn = TS.field(call, "function") || return
      args = arguments(call)
      if (member_name(fn) || text(fn)).in?("object", "strictObject")
        return args.first?.try { |arg| with_value(arg) { |owner, shape| owner.object_keys(shape) } }
      end
      # Look through a chain before visiting wrapper arguments. Never descend
      # into callback bodies or treat an arbitrary options object as a schema.
      if receiver = TS.field(fn, "object")
        if TS.node_type(receiver).in?("call_expression", "identifier", "member_expression")
          if keys = schema_keys(receiver, depth)
            return keys
          end
        end
      end
      args.each do |arg|
        next unless TS.node_type(arg).in?("call_expression", "identifier", "member_expression")
        if keys = schema_keys(arg, depth)
          return keys
        end
      end
      nil
    end

    private def resource_uri(node : Node) : String?
      with_value(node) do |owner, value|
        if TS.node_type(value) == "new_expression" && owner.constructor_name(value) == "ResourceTemplate"
          owner.arguments(value).first?.try { |arg| owner.with_value(arg) { |context, uri| context.literal(uri) } }
        else
          owner.literal(value)
        end
      end
    end

    private def callback_facts(callback : Node) : {Handler?, Array(JSCalleeExtractor::Entry)}
      empty = [] of JSCalleeExtractor::Entry
      reference = REFERENCES.includes?(TS.node_type(callback))
      name = reference ? text(callback) : "closure"
      facts = if (member = member_name(callback)) && (receiver = TS.field(callback, "object"))
                if TS.node_type(receiver) == "this"
                  class_handler(callback, member).try { |method| callback_definition(method, name) }
                else
                  with_value(receiver) do |owner, object|
                    owner.object_handler(object, member).try { |method| owner.callback_definition(method, name) }
                  end
                end
              else
                with_value(callback) { |owner, node| owner.callback_definition(node, name) }
              end
      facts || {reference ? Handler.new(name) : nil, empty}
    end

    protected def callback_definition(node : Node, name : String) : {Handler, Array(JSCalleeExtractor::Entry)}?
      node = TS.unwrap_expression(node)
      if FUNCTIONS.includes?(TS.node_type(node))
        {Handler.new(name, @path, TS.node_start_row(node) + 1), handler_callees(node)}
      end
    end

    protected def object_handler(object : Node, name : String) : Node?
      return unless TS.node_type(object) == "object"
      property_value(object, name) || method_definition(object, name)
    end

    private def class_handler(reference : Node, name : String) : Node?
      while scope = TS.parent(reference)
        return method_definition(scope, name) if TS.node_type(scope) == "class_body"
        reference = scope
      end
      nil
    end

    private def method_definition(owner : Node, name : String) : Node?
      TS.each_named_arg(owner) do |member|
        next unless TS.node_type(member) == "method_definition"
        next if TS.node_type(LibTreeSitter.ts_node_child(member, 0)).in?("get", "set")
        if key = TS.field(member, "name")
          return member if text(key) == name || literal(key) == name
        end
      end
      nil
    end

    protected def handler_callees(node : Node) : Array(JSCalleeExtractor::Entry)
      return [] of JSCalleeExtractor::Entry unless @include_callees
      JSCalleeExtractor.callees_for_handler_node(node, @source, @path)
    end

    private def identifier?(node : Node) : Bool
      TS.node_type(node).in?("identifier", "shorthand_property_identifier")
    end

    # Resolve visible, immutable declarations. A parameter or mutable
    # binding shadows any outer constant with the same name.
    private def local_binding(use : Node) : Binding?
      name = text(use)
      node = use
      while scope = TS.parent(node)
        type = TS.node_type(scope)
        if type.in?("program", "statement_block")
          if binding = scope_binding(scope, name)
            return binding
          end
        elsif FUNCTIONS.includes?(type) && parameter?(scope, name)
          return Binding.new(nil)
        end
        node = scope
      end
      nil
    end

    private def parameter?(fn : Node, name : String) : Bool
      return true if TS.field(fn, "parameter").try { |param| text(param) == name }
      if params = TS.field(fn, "parameters")
        TS.each_named_arg(params) do |param|
          binding = TS.field(param, "pattern") || param
          return true if TS.node_type(binding) == "identifier" && text(binding) == name
        end
      end
      false
    end

    private def scope_binding(scope : Node, name : String) : Binding?
      TS.each_named_arg(scope) do |stmt|
        stmt = TS.field(stmt, "declaration") || next if TS.node_type(stmt) == "export_statement"
        case TS.node_type(stmt)
        when "function_declaration", "generator_function_declaration"
          return Binding.new(stmt) if TS.field(stmt, "name").try { |id| text(id) == name }
        when "lexical_declaration", "variable_declaration"
          TS.each_named_arg(stmt) do |decl|
            id = TS.field(decl, "name") || next
            next unless TS.node_type(id) == "identifier" && text(id) == name
            value = TS.field(decl, "value") if TS.field(stmt, "kind").try { |kind| text(kind) == "const" }
            return Binding.new(value)
          end
        end
      end
      nil
    end

    protected def with_value(node : Node, allow_import : Bool = true, &block : TreeSitterMcpExtractor, Node -> T) : T? forall T
      MAX_HOPS.times do
        node = TS.unwrap_expression(node)
        return block.call(self, node) unless identifier?(node)
        if binding = local_binding(node)
          node = binding.value || return
          next
        end
        if allow_import && (dependency = @imports.try(&.call(text(node))))
          return with_import(dependency, &block)
        end
        return
      end
      nil
    end

    private def with_import(dependency : Import, &block : TreeSitterMcpExtractor, Node -> T) : T? forall T
      result = nil
      TS.parse_js_family(dependency.source, dependency.path) do |root|
        owner = self.class.new(dependency.source, dependency.path, root, @include_callees)
        if exported = owner.exported_value(dependency.exported || "default")
          result = owner.with_value(exported, &block)
        end
      end
      result
    end

    protected def exported_value(wanted : String) : Node?
      TS.each_named_arg(@root) do |stmt|
        if TS.node_type(stmt) == "expression_statement"
          if value = commonjs_export(stmt, wanted)
            return value
          end
        end
        next unless TS.node_type(stmt) == "export_statement"
        next if TS.field(stmt, "source") # One hop, no re-exports.
        if wanted == "default" && (value = TS.field(stmt, "value"))
          return value
        end
        if decl = TS.field(stmt, "declaration")
          if FUNCTIONS.includes?(TS.node_type(decl))
            return decl if TS.field(decl, "name").try { |name| text(name) == wanted }
          elsif TS.field(decl, "kind").try { |kind| text(kind) == "const" }
            TS.each_named_arg(decl) do |binding|
              return TS.field(binding, "value") if TS.field(binding, "name").try { |id| text(id) == wanted }
            end
          end
        end
        TS.each_named_arg(stmt) do |clause|
          next unless TS.node_type(clause) == "export_clause"
          TS.each_named_arg(clause) do |specifier|
            name = TS.field(specifier, "name") || next
            exported = TS.field(specifier, "alias") || name
            return name if text(exported) == wanted
          end
        end
      end
      nil
    end

    private def commonjs_export(stmt : Node, wanted : String) : Node?
      assignment = TS.first_named_arg(stmt) || return
      return unless TS.node_type(assignment) == "assignment_expression"
      target = TS.field(assignment, "left") || return
      value = TS.field(assignment, "right") || return
      if text(target) == "module.exports"
        return value if wanted == "default"
        return property_value(TS.unwrap_expression(value), wanted)
      end
      return unless member_name(target) == wanted
      value if TS.field(target, "object").try { |owner| text(owner).in?("exports", "module.exports") }
    end
  end
end
