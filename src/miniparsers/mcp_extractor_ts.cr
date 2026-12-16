require "./js_ts_ast_helpers"
require "./js_callee_extractor"

module Noir
  # Reads declarations from JS/TS syntax. The caller supplies imported source
  # on demand, so neither this extractor nor an imported module walks files.
  class TreeSitterMcpExtractor
    include JSTSAstHelpers

    alias Node = LibTreeSitter::TSNode
    alias TS = TreeSitter

    record Import, source : String, path : String
    record Registration, kind : String, name : String, name_resolved : Bool,
      line : Int32, params : Array(String), uri : String?,
      handler : Handler?, callees : Array(JSCalleeExtractor::Entry)
    record FileResult, registrations : Array(Registration), server_names : Array(String)
    private record ModuleBinding, specifier : String, exported : String? = nil, commonjs : Bool = false
    private record Binding, value : Node? = nil, type : Node? = nil,
      imported : ModuleBinding? = nil, immutable : Bool = true

    private enum Receiver
      NotServer
      Unknown
      Server
    end

    # A back edge provides no evidence. Results that depend on a back edge
    # or the depth limit are reusable within this lookup only: a later lookup
    # can start on the other side of a cycle and find independent evidence.
    private class ResolutionMemo(K, V)
      @complete = {} of K => V
      @current = {} of K => V
      @depth = 0
      @incomplete = 0

      def resolve(key : K, fallback : V, & : -> V) : V
        return @complete[key] if @complete.has_key?(key)
        return incomplete(@current[key]) if @current.has_key?(key)

        checkpoint = @incomplete
        walk_cutoffs = Fiber.current.noir_ts_walk_cutoffs
        @current[key] = fallback
        @depth += 1
        begin
          result = yield
          if checkpoint == @incomplete && walk_cutoffs == Fiber.current.noir_ts_walk_cutoffs
            @complete[key] = result
            @current.delete(key)
          else
            @current[key] = result
          end
          result
        ensure
          @depth -= 1
          if @depth.zero?
            @current.clear
            @incomplete = 0
          end
        end
      end

      def incomplete(fallback : V) : V
        @incomplete += 1
        fallback
      end
    end

    private alias Span = Tuple(UInt32, UInt32)
    @receivers = ResolutionMemo(Tuple(Span, Symbol, String?), Receiver).new
    @schemas = ResolutionMemo(Span, Array(String)?).new
    @scope_bindings = {} of Tuple(Span, String) => Binding?

    METHOD_KINDS = {
      "registerTool" => "tool", "registerResource" => "resource", "registerPrompt" => "prompt",
      "tool" => "tool", "resource" => "resource", "prompt" => "prompt",
    }
    ANNOTATIONS = {"title", "readOnlyHint", "destructiveHint", "idempotentHint", "openWorldHint"}
    FUNCTIONS   = {"arrow_function", "function_expression", "function_declaration",
                   "generator_function", "generator_function_declaration", "method_definition"}
    REFERENCES = {"identifier", "member_expression", "subscript_expression"}
    STRINGS    = {"string", "template_string"}
    # Expressions that can produce a name without being one.
    COMPUTED_NAMES = {"binary_expression", "call_expression", "ternary_expression", "parenthesized_expression", "await_expression"}
    MAX_HOPS       = 16

    SDK_TYPE_MODULES   = %w[@modelcontextprotocol/sdk @modelcontextprotocol/server @modelcontextprotocol/core @modelcontextprotocol/client]
    SDK_SERVER_MODULES = %w[@modelcontextprotocol/sdk/server @modelcontextprotocol/server]
    SERVER_TYPES       = {"McpServer", "Server"}
    GLOBAL_RECEIVERS   = {"window", "globalThis", "document", "console", "process", "navigator"}

    def self.extract(source : String, path : String = "source.ts", in_package : Bool = false,
                     include_callees : Bool = false, imports : Proc(String, Import?)? = nil, *, via_workspace : Bool = false) : FileResult?
      has_sdk_marker = !in_package && source.includes?("@modelcontextprotocol/")
      return unless in_package || via_workspace || has_sdk_marker
      result = nil
      TS.parse_js_family(source, path) do |root|
        extractor = new(source, path, root, include_callees, imports)
        full_scope = in_package || (has_sdk_marker && extractor.sdk_imported)
        result = extractor.extract(workspace_only: !full_scope) if full_scope || via_workspace
      end
      result
    end

    protected def initialize(@source : String, @path : String, @root : Node, @include_callees : Bool,
                             @imports : Proc(String, Import?)? = nil)
    end

    protected getter sdk_imported : Bool do
      @source.includes?("@modelcontextprotocol/") && sdk_import?(@root)
    end

    private def sdk_import?(node : Node) : Bool
      specifier = case TS.node_type(node)
                  when "import_statement"
                    TS.field(node, "source")
                  when "call_expression"
                    if TS.field(node, "function").try { |fn| text(fn).in?("require", "import") }
                      TS.field(node, "arguments").try { |args| TS.first_named_arg(args) }
                    end
                  end
      if package = literal(specifier)
        return true if sdk_server_module?(package)
      end
      TS.each_named_child(node) { |child| return true if sdk_import?(child) }
      false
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

    private def span(node : Node) : Span
      {LibTreeSitter.ts_node_start_byte(node), LibTreeSitter.ts_node_end_byte(node)}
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
      constructor = TS.field(node, "constructor") || return
      return unless sdk_server_reference?(constructor, allow_ambient: true)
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
      if modern
        # Keep unknown receivers for wrapper APIs, but an import from an
        # unrelated package gives this registration a different owner.
        receiver = TS.field(fn, "object") || return
        if identifier?(receiver) && (imported = local_binding(receiver).try(&.imported))
          return unless relative_module?(imported.specifier) || sdk_server_module?(imported.specifier)
        end
      end
      if workspace_only
        return unless modern && workspace_call_shape?(kind, args)
      elsif modern
        return if args.size < (kind == "resource" ? 4 : 3)
      else
        receiver = TS.field(fn, "object") || return
        receiver_evidence = receiver_kind(receiver)
        return if receiver_evidence.not_server?
        return unless legacy_call?(kind, args, computed_name: receiver_evidence.server?)
      end

      handler, callees = callback_facts(callback)
      return if (workspace_only || receiver_evidence.try(&.unknown?)) && !handler.try(&.line)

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

    # On a receiver known to be a server the name may be any expression that
    # yields a string (`PREFIX + "search"`, `nameFor(tool)`): the registration
    # is real and is reported with its name unread. An unknown receiver needs
    # a name that reads as one.
    private def legacy_call?(kind : String, args : Array(Node), *, computed_name : Bool = false) : Bool
      minimum, maximum = case kind
                         when "tool"     then {2, 5}
                         when "resource" then {3, 4}
                         else                 {2, 4}
                         end
      return false unless args.size.in?(minimum..maximum)
      name_type = TS.node_type(args.first)
      return false unless STRINGS.includes?(name_type) || REFERENCES.includes?(name_type) ||
                          (computed_name && COMPUTED_NAMES.includes?(name_type))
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

    protected def receiver_kind(node : Node, depth : Int32 = 0) : Receiver
      return @receivers.incomplete(Receiver::Unknown) if depth >= MAX_HOPS
      node = TS.unwrap_expression(node)
      @receivers.resolve({span(node), :expression, nil}, Receiver::NotServer) { classify_receiver(node, depth) }
    end

    private def classify_receiver(node : Node, depth : Int32) : Receiver
      case TS.node_type(node)
      when "new_expression"
        constructor = TS.field(node, "constructor") || return Receiver::Unknown
        sdk_server_reference?(constructor, allow_ambient: true) ? Receiver::Server : Receiver::NotServer
      when "identifier", "shorthand_property_identifier"
        binding = local_binding(node)
        return GLOBAL_RECEIVERS.includes?(text(node)) ? Receiver::NotServer : Receiver::Unknown unless binding
        typed = receiver_type(binding.type)
        return typed unless typed.unknown?
        if imported = binding.imported
          return imported_receiver(imported, depth)
        end
        binding.value.try { |value| receiver_kind(value, depth + 1) } || Receiver::Unknown
      when "call_expression"
        fn = TS.field(node, "function") || return Receiver::Unknown
        with_value(fn) { |owner, value| owner.factory_receiver(value, depth + 1) } || Receiver::Unknown
      when "this"
        body = enclosing_class(node) || return Receiver::Unknown
        klass = TS.parent(body) || return Receiver::Unknown
        if base = class_base(klass)
          return Receiver::Server if sdk_server_reference?(base, allow_ambient: true)
        end
        Receiver::NotServer
      else
        if property = this_member(node)
          if body = enclosing_class(node)
            return class_receiver(body, property, depth)
          end
        elsif (member = member_name(node)) && (object = TS.field(node, "object")) && identifier?(object)
          binding = local_binding(object)
          return Receiver::NotServer if !binding && GLOBAL_RECEIVERS.includes?(text(object))
          if imported = binding.try(&.imported)
            if imported.exported.nil?
              return imported_receiver(imported, depth, member)
            end
          end
        end
        Receiver::Unknown
      end
    end

    private def imported_receiver(imported : ModuleBinding, depth : Int32, member : String? = nil) : Receiver
      name = imported.exported || member || ("default" if imported.commonjs)
      if name
        result = in_import(imported.specifier, name) { |owner, value| owner.receiver_kind(value, depth + 1) }
        return result if result
      end
      if relative_module?(imported.specifier) || sdk_server_module?(imported.specifier)
        Receiver::Unknown
      else
        Receiver::NotServer
      end
    end

    private def class_base(klass : Node) : Node?
      TS.each_named_arg(klass) do |child|
        next unless TS.node_type(child) == "class_heritage"
        if clause = TS.first_named_arg(child)
          return TS.node_type(clause) == "extends_clause" ? TS.field(clause, "value") : clause
        end
      end
    end

    private def receiver_type(type_annotation : Node?) : Receiver
      type = type_annotation.try { |node| TS.first_named_arg(node) } || return Receiver::Unknown
      if TS.node_type(type) == "generic_type"
        type = TS.field(type, "name") || return Receiver::Unknown
      end
      return Receiver::Server if sdk_server_reference?(type)
      if TS.node_type(type).in?("type_identifier", "nested_type_identifier", "predefined_type") &&
         !text(type).in?("any", "unknown")
        Receiver::NotServer
      else
        Receiver::Unknown
      end
    end

    protected def factory_receiver(fn : Node, depth : Int32) : Receiver
      return @receivers.incomplete(Receiver::Unknown) if depth >= MAX_HOPS
      return Receiver::Unknown unless FUNCTIONS.includes?(TS.node_type(fn))
      @receivers.resolve({span(fn), :factory, nil}, Receiver::NotServer) do
        factory_result(fn, depth)
      end
    end

    private def factory_result(fn : Node, depth : Int32) : Receiver
      typed = receiver_type(TS.field(fn, "return_type"))
      return typed if typed.server?
      body = TS.field(fn, "body") || return typed
      observed = if TS.node_type(body) == "statement_block"
                   returned_receiver(body, depth)
                 else
                   receiver_kind(body, depth + 1)
                 end
      return Receiver::Server if observed.try(&.server?)
      typed.unknown? ? (observed || typed) : typed
    end

    private def returned_receiver(node : Node, depth : Int32) : Receiver?
      type = TS.node_type(node)
      return if FUNCTIONS.includes?(type) || type == "class_body"
      if type == "return_statement"
        value = TS.first_named_arg(node)
        return value ? receiver_kind(value, depth + 1) : Receiver::NotServer
      end
      result = nil.as(Receiver?)
      TS.each_named_arg(node) do |child|
        result = stronger_receiver(result, returned_receiver(child, depth))
        return result if result.try(&.server?)
      end
      result
    end

    private def sdk_server_reference?(node : Node, *, allow_ambient : Bool = false) : Bool
      if TS.node_type(node).in?("identifier", "type_identifier")
        binding = local_binding(node)
        return allow_ambient && SERVER_TYPES.includes?(text(node)) unless binding
        imported = binding.imported || return false
        name = imported.exported == "default" ? text(node) : imported.exported
        return SERVER_TYPES.includes?(name) && server_class_module?(imported.specifier)
      end

      namespace = TS.field(node, "object") || TS.field(node, "module") || return false
      return false unless identifier?(namespace)
      member = member_name(node) || TS.field(node, "name").try { |name| text(name) }
      imported = local_binding(namespace).try(&.imported) || return false
      imported.exported.nil? && SERVER_TYPES.includes?(member) && server_class_module?(imported.specifier)
    end

    private def relative_module?(specifier : String) : Bool
      specifier.starts_with?("./") || specifier.starts_with?("../")
    end

    private def server_class_module?(specifier : String) : Bool
      sdk_server_module?(specifier) || relative_module?(specifier)
    end

    private def sdk_server_module?(specifier : String) : Bool
      specifier == "@modelcontextprotocol/sdk" ||
        SDK_SERVER_MODULES.any? { |sdk| specifier == sdk || specifier.starts_with?("#{sdk}/") }
    end

    private def class_receiver(body : Node, property : String, depth : Int32) : Receiver
      @receivers.resolve({span(body), :property, property}, Receiver::NotServer) do
        inspect_class_property(body, property, depth)
      end
    end

    private def inspect_class_property(body : Node, property : String, depth : Int32) : Receiver
      assignments = nil.as(Receiver?)
      TS.each_named_arg(body) do |member|
        case TS.node_type(member)
        when "public_field_definition", "field_definition"
          key = TS.field(member, "name") || TS.field(member, "property") || next
          next unless text(key) == property || literal(key) == property
          typed = receiver_type(TS.field(member, "type"))
          return typed unless typed.unknown?
          if value = TS.field(member, "value")
            assignments = stronger_receiver(assignments, receiver_kind(value, depth + 1))
          end
        when "method_definition"
          if TS.field(member, "name").try { |name| text(name) == "constructor" }
            if param = parameter_node(member, property)
              if child_token?(param, "accessibility_modifier", "readonly")
                typed = receiver_type(TS.field(param, "type"))
                return typed unless typed.unknown?
              end
            end
          end
          assignments = stronger_receiver(assignments, property_assignment_receiver(member, property, depth))
        end
      end
      assignments || Receiver::Unknown
    end

    private def child_token?(node : Node, *types : String) : Bool
      LibTreeSitter.ts_node_child_count(node).times do |i|
        child = LibTreeSitter.ts_node_child(node, i)
        return true if types.includes?(TS.node_type(child))
      end
      false
    end

    private def property_assignment_receiver(node : Node, property : String, depth : Int32) : Receiver?
      type = TS.node_type(node)
      return if type == "class_body" || (FUNCTIONS.includes?(type) && !type.in?("arrow_function", "method_definition"))
      result = nil.as(Receiver?)
      if type == "assignment_expression"
        left = TS.field(node, "left")
        if left && this_member(left) == property
          result = TS.field(node, "right").try { |right| receiver_kind(right, depth + 1) }
        end
      end
      TS.each_named_arg(node) do |child|
        return result if result.try(&.server?)
        result = stronger_receiver(result, property_assignment_receiver(child, property, depth))
      end
      result
    end

    private def stronger_receiver(left : Receiver?, right : Receiver?) : Receiver?
      return right unless left
      right && right.value > left.value ? right : left
    end

    private def readable_name(node : Node, resolve_const : Bool) : {String, Bool}
      name = if resolve_const
               with_value(node) { |owner, value| owner.literal(value) }
             else
               literal(node)
             end
      return {name, true} if name
      {text(node), false}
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
      member = member_name(TS.unwrap_expression(name_node))
      name, resolved = readable_name(name_node, resolve_const: !member.nil?)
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
      return @schemas.incomplete(nil) if depth >= MAX_HOPS
      with_value(node) { |owner, value| owner.schema_value_keys(value, depth) }
    end

    protected def schema_value_keys(value : Node, depth : Int32) : Array(String)?
      @schemas.resolve(span(value), nil) do
        case TS.node_type(value)
        when "object"
          type = literal(property_value(value, "type"))
          properties = property_value(value, "properties")
          keys = properties.try { |props| with_value(props) { |context, shape| context.object_keys(shape) } }
          keys || (type == "object" ? [] of String : object_keys(value))
        when "call_expression"
          call_schema_keys(value, depth + 1)
        when "member_expression", "subscript_expression"
          if member_name(value) == "shape"
            TS.field(value, "object").try { |schema| schema_keys(schema, depth + 1) }
          end
        end
      end
    end

    protected def call_schema_keys(call : Node, depth : Int32) : Array(String)?
      fn = TS.field(call, "function") || return
      args = arguments(call)
      method = member_name(fn) || text(fn)
      if method.in?("object", "strictObject")
        return args.first?.try { |arg| with_value(arg) { |owner, shape| owner.object_keys(shape) } }
      end
      # Look through a chain before visiting wrapper arguments. Never descend
      # into callback bodies or treat an arbitrary options object as a schema.
      keys = TS.field(fn, "object").try { |receiver| schema_keys(receiver, depth) }
      case method
      when "extend", "merge", "and"
        extra = args.first?.try { |arg| schema_keys(arg, depth) }
        return (keys | extra) if keys && extra
        return keys || extra
      when "pick", "omit"
        mask = args.first?.try { |arg| schema_mask(arg) }
        return keys unless keys && mask
        return method == "pick" ? (keys & mask) : (keys - mask)
      end
      return keys if keys

      args.each do |arg|
        next unless TS.node_type(arg).in?("call_expression", "identifier", "member_expression", "subscript_expression")
        if keys = schema_keys(arg, depth)
          return keys
        end
      end
      nil
    end

    private def schema_mask(node : Node) : Array(String)?
      return unless TS.node_type(node) == "object"
      keys = [] of String
      TS.each_named_arg(node) do |child|
        entry = property(child) || return
        keys << entry[0]
      end
      keys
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
      facts = if member = this_member(callback)
                enclosing_class(callback).try do |body|
                  method_definition(body, member).try { |method| callback_definition(method, name) }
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

    private def member_value(node : Node, name : String) : Node?
      case TS.node_type(node)
      when "object"
        property_value(node, name) || method_definition(node, name)
      when "enum_declaration"
        if body = TS.field(node, "body")
          TS.each_named_arg(body) do |entry|
            key = TS.field(entry, "name") || next
            return TS.field(entry, "value") if text(key) == name || literal(key) == name
          end
        end
      end
    end

    private def this_member(node : Node) : String?
      receiver = TS.field(node, "object") || return
      member_name(node) if TS.node_type(receiver) == "this"
    end

    private def enclosing_class(reference : Node) : Node?
      while scope = TS.parent(reference)
        type = TS.node_type(scope)
        return scope if type == "class_body"
        return if FUNCTIONS.includes?(type) && !type.in?("arrow_function", "method_definition")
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

    # Find the nearest binding, even if its value is unavailable.
    private def local_binding(use : Node) : Binding?
      name = text(use)
      node = use
      while scope = TS.parent(node)
        type = TS.node_type(scope)
        case type
        when "program", "statement_block", "switch_body"
          if binding = scope_binding(scope, name)
            return binding
          end
        when "for_in_statement", "catch_clause"
          pattern = type == "catch_clause" ? TS.field(scope, "parameter") : TS.field(scope, "left") if type == "catch_clause" || TS.field(scope, "kind")
          return Binding.new if pattern && pattern_binds?(pattern, name)
        when "for_statement"
          if initializer = TS.field(scope, "initializer")
            if initializer_binding = declaration_binding(initializer, name)
              return initializer_binding
            end
          end
        else
          if FUNCTIONS.includes?(type)
            if param = parameter_node(scope, name)
              return Binding.new(type: TS.field(param, "type"))
            end
            if type != "method_definition" && TS.field(scope, "name").try { |id| text(id) == name }
              return Binding.new(scope)
            end
          end
        end
        node = scope
      end
      nil
    end

    private def parameter_node(fn : Node, name : String) : Node?
      if single = TS.field(fn, "parameter")
        return single if pattern_binds?(single, name)
      end
      if params = TS.field(fn, "parameters")
        TS.each_named_arg(params) do |param|
          binding = TS.field(param, "pattern") || param
          return param if pattern_binds?(binding, name)
        end
      end
      nil
    end

    private def pattern_binds?(pattern : Node, name : String) : Bool
      case TS.node_type(pattern)
      when "identifier", "shorthand_property_identifier_pattern"
        text(pattern) == name
      when "assignment_pattern", "object_assignment_pattern"
        TS.field(pattern, "left").try { |node| pattern_binds?(node, name) } || false
      when "pair_pattern"
        TS.field(pattern, "value").try { |node| pattern_binds?(node, name) } || false
      when "object_pattern", "array_pattern", "rest_pattern"
        TS.each_named_arg(pattern) { |node| return true if pattern_binds?(node, name) }
        false
      else
        false
      end
    end

    private def scope_binding(scope : Node, name : String) : Binding?
      key = {span(scope), name}
      return @scope_bindings[key] if @scope_bindings.has_key?(key)
      walk_cutoffs = Fiber.current.noir_ts_walk_cutoffs
      binding = find_scope_binding(scope, name)
      @scope_bindings[key] = binding if walk_cutoffs == Fiber.current.noir_ts_walk_cutoffs
      binding
    end

    private def find_scope_binding(scope : Node, name : String) : Binding?
      TS.each_named_arg(scope) do |stmt|
        type = TS.node_type(stmt)
        stmt = TS.field(stmt, "declaration") || next if type == "export_statement"
        binding = if type.in?("switch_case", "switch_default")
                    scope_binding(stmt, name)
                  else
                    declaration_binding(stmt, name)
                  end
        if binding
          return binding
        end
      end
      nil
    end

    private def declaration_binding(stmt : Node, name : String) : Binding?
      case TS.node_type(stmt)
      when "function_declaration", "generator_function_declaration", "class_declaration", "enum_declaration",
           "interface_declaration", "type_alias_declaration"
        return Binding.new(stmt) if TS.field(stmt, "name").try { |id| text(id) == name }
      when "lexical_declaration", "variable_declaration"
        immutable = TS.field(stmt, "kind").try { |kind| text(kind) == "const" } || false
        TS.each_named_arg(stmt) do |decl|
          pattern = TS.field(decl, "name") || next
          next unless pattern_binds?(pattern, name)
          value = TS.field(decl, "value")
          if TS.node_type(pattern) == "identifier"
            imported = value.try { |node| module_binding(node) }
            return Binding.new(value, TS.field(decl, "type"), imported, immutable)
          end
          imported = value.try { |node| module_binding(node) }
          if imported && imported.exported.nil? && (key = imported_key(pattern, name))
            return Binding.new(imported: ModuleBinding.new(imported.specifier, key), immutable: immutable)
          end
          return Binding.new
        end
      when "import_statement"
        if imported = static_import(stmt, name)
          return Binding.new(imported: imported)
        end
      end
      nil
    end

    private def imported_key(pattern : Node, name : String) : String?
      return unless TS.node_type(pattern) == "object_pattern"
      TS.each_named_arg(pattern) do |item|
        return name if TS.node_type(item) == "shorthand_property_identifier_pattern" && text(item) == name
        next unless TS.node_type(item) == "pair_pattern"
        value = TS.field(item, "value") || next
        next unless identifier?(value) && text(value) == name
        key = TS.field(item, "key") || next
        return TS.node_type(key) == "property_identifier" ? text(key) : literal(key)
      end
    end

    private def static_import(stmt : Node, local : String) : ModuleBinding?
      specifier = literal(TS.field(stmt, "source")) || return
      clause = TS.first_named_arg(stmt) || return
      return unless TS.node_type(clause) == "import_clause"
      TS.each_named_arg(clause) do |node|
        case TS.node_type(node)
        when "identifier"
          return ModuleBinding.new(specifier, "default") if text(node) == local
        when "namespace_import"
          return ModuleBinding.new(specifier) if TS.first_named_arg(node).try { |id| text(id) == local }
        when "named_imports"
          TS.each_named_arg(node) do |import|
            name = TS.field(import, "name") || next
            alias_node = TS.field(import, "alias") || name
            return ModuleBinding.new(specifier, literal(name) || text(name)) if text(alias_node) == local
          end
        end
      end
      nil
    end

    private def module_binding(node : Node) : ModuleBinding?
      node = TS.unwrap_expression(node)
      exported = member_name(node)
      if exported
        node = TS.field(node, "object") || return
        node = TS.unwrap_expression(node)
      end
      awaited = TS.node_type(node) == "await_expression"
      node = TS.first_named_arg(node) || return if awaited
      return unless TS.node_type(node) == "call_expression"
      fn = TS.field(node, "function") || return
      commonjs = text(fn) == "require"
      return unless commonjs || (awaited && text(fn) == "import")
      args = TS.field(node, "arguments") || return
      if specifier = literal(TS.first_named_arg(args))
        ModuleBinding.new(specifier, exported, commonjs)
      end
    end

    # Resolve a member chain from its base. The pending member names travel
    # into imported modules while their trees are alive.
    protected def with_value(node : Node, allow_import : Bool = true, members : Array(String)? = nil,
                             &block : TreeSitterMcpExtractor, Node -> T) : T? forall T
      pending = members || [] of String
      fallback = nil.as(Node?)
      MAX_HOPS.times do
        node = TS.unwrap_expression(node)
        if identifier?(node)
          binding = local_binding(node) || break
          break unless binding.immutable
          if imported = binding.imported
            exported = imported.exported || pending.pop? || ("default" if imported.commonjs) || break
            if allow_import
              result = with_import(imported.specifier, exported, pending, &block)
              return result unless result.nil?
            end
            break
          end
          node = binding.value || break
        elsif (key = member_name(node)) && (receiver = TS.field(node, "object"))
          fallback ||= node if pending.empty?
          pending << key
          node = receiver
        elsif key = pending.pop?
          node = member_value(node, key) || break
        else
          return block.call(self, node)
        end
      end
      # A fluent schema's .shape has no literal member to resolve.
      fallback.try { |member| block.call(self, member) }
    end

    private def with_import(specifier : String, export_name : String, members : Array(String),
                            &block : TreeSitterMcpExtractor, Node -> T) : T? forall T
      in_import(specifier, export_name) do |owner, exported|
        owner.with_value(exported, members: members, &block)
      end
    end

    # Imported trees have no loader, so a lookup can cross one module boundary.
    private def in_import(specifier : String, export_name : String, &block : TreeSitterMcpExtractor, Node -> T) : T? forall T
      dependency = @imports.try(&.call(specifier)) || return
      result = nil
      TS.parse_js_family(dependency.source, dependency.path) do |root|
        owner = self.class.new(dependency.source, dependency.path, root, @include_callees)
        if exported = owner.exported_value(export_name)
          result = block.call(owner, exported)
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
          return decl if wanted == "default" && child_token?(stmt, "default")
          if FUNCTIONS.includes?(TS.node_type(decl)) || TS.node_type(decl) == "enum_declaration"
            return decl if TS.field(decl, "name").try { |name| text(name) == wanted }
          elsif TS.node_type(decl).in?("lexical_declaration", "variable_declaration")
            TS.each_named_arg(decl) do |binding|
              name = TS.field(binding, "name") || next
              return name if identifier?(name) && text(name) == wanted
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
        return with_value(value) { |_, object| member_value(object, wanted) }
      end
      return unless member_name(target) == wanted
      value if TS.field(target, "object").try { |owner| text(owner).in?("exports", "module.exports") }
    end
  end
end
