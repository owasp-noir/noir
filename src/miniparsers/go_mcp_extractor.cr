require "json"
require "./go_binding"

module Noir::GoMcpExtractor
  extend self

  alias TS = Noir::TreeSitter
  alias Node = LibTreeSitter::TSNode

  SDK              = "github.com/modelcontextprotocol/go-sdk/mcp"
  METHODS          = {"AddTool" => "tool", "AddPrompt" => "prompt", "AddResource" => "resource", "AddResourceTemplate" => "resource"}
  DESCRIPTOR_TYPES = {
    "AddTool"             => "Tool",
    "AddPrompt"           => "Prompt",
    "AddResource"         => "Resource",
    "AddResourceTemplate" => "ResourceTemplate",
  }

  record Registration, kind : String, name : String, name_resolved : Bool, line : Int32, server : String?,
    receiver : String, uri : String?, params : Array(String)

  record ParamDef, name : String, type : String, type_node : Node, index : Int32

  record SdkCall, kind : String, method : String, helper : Bool, receiver : String, decl : Node, handler : Node?

  record Wrapper, kind : String, sdk_method : String, helper : Bool, server_index : Int32?,
    fixed_server : String?, fixed_receiver : String?, decl_index : Int32,
    handler_index : Int32?, handler_param_index : Int32?, type_param_index : Int32?

  alias WrapperIndex = Hash(Tuple(String, String), Wrapper)

  # Discovers top-level Go functions wrapping `mcp.AddTool` or
  # `(*mcp.Server).Add{Tool,Prompt,Resource,ResourceTemplate}`.
  def discover_wrappers(sources : Hash(String, String)) : WrapperIndex
    wrappers = WrapperIndex.new
    sources.each do |path, source|
      next unless source.includes?(SDK)
      dir = File.dirname(path)
      TS.parse_go(source) do |root|
        qualifier = sdk_qualifier(Noir::GoCalleeExtractor.extract_import_aliases(root, source)) || next
        globals = global_servers(root, source, qualifier)
        TS.each_named_child(root) do |decl|
          next unless TS.node_type(decl) == "function_declaration"
          fn_name = Noir::GoBinding.node_field(decl, "name", source)
          next if fn_name.empty?
          if wrapper = extract_wrapper(decl, source, qualifier, globals)
            wrappers[{dir, fn_name}] = wrapper
          end
        end
      end
    end
    wrappers
  end

  def may_call_wrapper?(path : String, source : String, wrappers : WrapperIndex,
                        import_dirs : Hash(String, String) = {} of String => String) : Bool
    return false if wrappers.empty?
    dir = File.dirname(path)
    wrappers.any? do |(wrapper_dir, name), _|
      next false unless source.includes?(name)
      dir == wrapper_dir || import_dirs.any? { |import_path, target_dir| target_dir == wrapper_dir && source.includes?(import_path) }
    end
  end

  def extract(source : String, file : String, structs : Noir::GoStructFields::Index,
              wrappers : WrapperIndex = WrapperIndex.new,
              import_dirs : Hash(String, String) = {} of String => String) : Array(Registration)
    registrations = [] of Registration
    file_dir = File.dirname(file)
    TS.parse_go(source) do |root|
      imports = Noir::GoCalleeExtractor.extract_import_aliases(root, source)
      qualifier = sdk_qualifier(imports)
      next if qualifier.nil? && wrappers.empty?
      globals = qualifier ? global_servers(root, source, qualifier) : {} of String => String
      TS.walk(root) do |call|
        next unless TS.node_type(call) == "call_expression"

        if qualifier && (direct = sdk_call(call, source, qualifier))
          next unless server = server_binding(direct.receiver, call, source, qualifier, globals)
          if reg = build_registration(direct.kind, direct.method, direct.helper, direct.decl, call, root,
               source, file, structs, server, direct.receiver, direct.handler, 2, nil)
            registrations << reg
          end
          next
        end

        next if wrappers.empty?
        wrapper = match_wrapper_call(call, source, file_dir, imports, import_dirs, wrappers) || next
        args = arguments(call)
        decl = args[wrapper.decl_index]? || next
        if srv_idx = wrapper.server_index
          srv_arg = args[srv_idx]? || next
          receiver = TS.node_text(srv_arg, source)
          server = (qualifier ? server_binding(receiver, call, source, qualifier, globals) : nil) || ""
        else
          server = wrapper.fixed_server || ""
          receiver = wrapper.fixed_receiver || ""
        end
        explicit_type = wrapper.type_param_index.try { |i| call_type_arguments(call, source)[i]? }
        handler = wrapper.handler_index.try { |i| args[i]? }
        if reg = build_registration(wrapper.kind, wrapper.sdk_method, wrapper.helper, decl, call, root,
             source, file, structs, server, receiver, handler, wrapper.handler_param_index || 2, explicit_type)
          registrations << reg
        end
      end
    end
    registrations
  end

  private def sdk_qualifier(imports : Hash(String, String)) : String?
    qualifier = imports.key_for?(SDK)
    qualifier if qualifier && !qualifier.in?("_", ".")
  end

  private def sdk_call(call : Node, source : String, qualifier : String) : SdkCall?
    selector = call_selector(call) || return
    method = Noir::GoBinding.node_field(selector, "field", source)
    kind = METHODS[method]? || return
    operand = Noir::GoBinding.node_field(selector, "operand", source)
    args = arguments(call)
    helper = operand == qualifier
    return if helper && method != "AddTool"
    receiver = helper ? (args.shift?.try { |arg| TS.node_text(arg, source) } || return) : operand
    decl = args.first? || return
    SdkCall.new(kind, method, helper, receiver, decl, args[1]?)
  end

  private def build_registration(kind : String, method : String, helper : Bool, decl : Node, call : Node, root : Node,
                                 source : String, file : String, structs : Noir::GoStructFields::Index,
                                 server : String, receiver : String, handler : Node?, handler_param_index : Int32,
                                 explicit_type : String?) : Registration?
    decl = literal_node(decl, call, source)
    uri_field = method == "AddResourceTemplate" ? "URITemplate" : "URI"
    uri = kind == "resource" ? field_value(decl, uri_field, source).try { |node| literal_string(node, source) } : nil
    key = field_value(decl, "Name", source)
    literal_name = key ? literal_string(key, source) : uri
    name = literal_name || key.try { |node| TS.node_text(node, source) } || return
    params = case kind
             when "tool"
               schema = field_value(decl, "InputSchema", source)
               properties = schema.try { |node| field_value(node, "Properties", source) || field_value(node, "properties", source) }
               names = properties ? literal_keys(properties, source) : [] of String
               names = struct_param_names(explicit_type, file, structs) if names.empty? && helper && explicit_type
               names = input_fields(handler, root, source, file, structs, handler_param_index) if names.empty? && helper && handler
               names
             when "prompt"
               prompt_args(decl, source)
             else
               [] of String
             end
    Registration.new(kind, name, !literal_name.nil?, TS.node_start_row(call) + 1,
      server.empty? ? nil : server, receiver, uri, params)
  end

  private def extract_wrapper(fn_decl : Node, source : String, qualifier : String,
                              globals : Hash(String, String)) : Wrapper?
    fn_body = TS.field(fn_decl, "body") || return
    params = function_params(fn_decl, source)
    return if params.empty?
    type_params = function_type_params(fn_decl, source)
    server_type = "#{qualifier}.Server"
    found : Wrapper? = nil

    TS.walk(fn_body) do |call|
      next if found || TS.node_type(call) != "call_expression"
      target = sdk_call(call, source, qualifier) || next
      expected_decl = "#{qualifier}.#{DESCRIPTOR_TYPES[target.method]}"

      server_index : Int32? = nil
      fixed_server : String? = nil
      fixed_receiver : String? = nil
      if srv_param = params.find { |p| p.name == target.receiver && p.type.strip.lchop('*') == server_type }
        server_index = srv_param.index
      elsif bound = server_binding(target.receiver, call, source, qualifier, globals)
        fixed_server = bound
        fixed_receiver = target.receiver
      else
        next
      end

      decl_candidates = params.select { |p| !p.name.empty? && p.type.strip.lchop('*') == expected_decl }
      next if decl_candidates.empty?
      decl_param = resolve_param_ref(target.decl, call, source, decl_candidates) || next

      handler_index, handler_param_index, type_param_index =
        resolve_wrapper_handler(target.kind, target.helper, target.handler, params, type_params, source)

      found = Wrapper.new(target.kind, target.method, target.helper, server_index, fixed_server, fixed_receiver,
        decl_param.index, handler_index, handler_param_index, type_param_index)
    end
    found
  end

  private def resolve_wrapper_handler(kind : String, helper : Bool, sdk_handler : Node?,
                                      params : Array(ParamDef), type_params : Array(String),
                                      source : String) : Tuple(Int32?, Int32?, Int32?)
    return {nil, nil, nil} unless kind == "tool" && helper && sdk_handler

    case TS.node_type(sdk_handler)
    when "identifier"
      name = TS.node_text(sdk_handler, source)
      if h_param = params.find { |p| p.name == name }
        tp_idx = if TS.node_type(h_param.type_node) == "function_type"
                   function_params(h_param.type_node, source)[2]?.try { |p| type_params.index(p.type.strip.lchop('*')) }
                 end
        return {h_param.index, 2, tp_idx}
      end
    when "func_literal"
      in_type = function_params(sdk_handler, source)[2]?.try(&.type.strip.lchop('*'))
      if in_type && (tp_idx = type_params.index(in_type))
        params.each do |param|
          next unless TS.node_type(param.type_node) == "function_type"
          if h_param_idx = function_params(param.type_node, source).index { |p| p.type.strip.lchop('*') == in_type }
            return {param.index, h_param_idx, tp_idx}
          end
        end
        return {nil, nil, tp_idx}
      end
    end
    {nil, nil, nil}
  end

  private def resolve_param_ref(node : Node, at : Node, source : String, candidates : Array(ParamDef),
                                depth : Int32 = 0) : ParamDef?
    return if depth > 4
    case TS.node_type(node)
    when "identifier"
      id = TS.node_text(node, source)
      local = Noir::GoBinding.local(id, at, source) || return
      if value = local.value
        resolve_param_ref(value, local.declaration, source, candidates, depth + 1)
      elsif local.parameter
        candidates.find { |p| p.name == id && TS.parent(p.type_node).try(&.id) == local.declaration.id }
      end
    when "unary_expression"
      TS.field(node, "operand").try { |op| resolve_param_ref(op, at, source, candidates, depth + 1) }
    when "parenthesized_expression"
      TS.first_named_child(node).try { |inner| resolve_param_ref(inner, at, source, candidates, depth + 1) }
    when "call_expression"
      matches = [] of ParamDef
      arguments(node).each do |arg|
        if hit = resolve_param_ref(arg, at, source, candidates, depth + 1)
          matches << hit unless matches.any? { |m| m.index == hit.index }
        end
      end
      matches.first if matches.size == 1
    end
  end

  private def match_wrapper_call(call : Node, source : String, file_dir : String,
                                 imports : Hash(String, String), import_dirs : Hash(String, String),
                                 wrappers : WrapperIndex) : Wrapper?
    callee = call_callee(call) || return
    case TS.node_type(callee)
    when "identifier"
      name = TS.node_text(callee, source)
      return if Noir::GoBinding.local(name, call, source)
      wrappers[{file_dir, name}]?
    when "selector_expression"
      operand = Noir::GoBinding.node_field(callee, "operand", source)
      return if Noir::GoBinding.local(operand, call, source)
      import_path = imports[operand]? || return
      target_dir = import_dirs[import_path]? || return
      wrappers[{target_dir, Noir::GoBinding.node_field(callee, "field", source)}]?
    end
  end

  private def function_params(fn_node : Node, source : String) : Array(ParamDef)
    result = [] of ParamDef
    params = TS.field(fn_node, "parameters") || return result
    index = 0
    TS.each_named_child(params) do |param|
      next unless TS.node_type(param) == "parameter_declaration"
      type_node = TS.field(param, "type") || next
      type_text = TS.node_text(type_node, source)
      names = [] of String
      TS.each_named_child(param) do |child|
        names << TS.node_text(child, source) if TS.node_type(child) == "identifier" && child.id != type_node.id
      end
      (names.empty? ? [""] : names).each do |name|
        result << ParamDef.new(name, type_text, type_node, index)
        index += 1
      end
    end
    result
  end

  private def function_type_params(fn_decl : Node, source : String) : Array(String)
    result = [] of String
    list = TS.field(fn_decl, "type_parameters") || return result
    TS.each_named_child(list) do |decl|
      next unless TS.node_type(decl) == "type_parameter_declaration"
      type_id = TS.field(decl, "type").try(&.id)
      TS.each_named_child(decl) do |child|
        result << TS.node_text(child, source) if TS.node_type(child) == "identifier" && child.id != type_id
      end
    end
    result
  end

  private def call_callee(call : Node) : Node?
    node = TS.field(call, "function") || return
    return node unless TS.node_type(node).in?("index_expression", "type_instantiation_expression")
    TS.field(node, "operand") || TS.field(node, "type") || TS.first_named_child(node)
  end

  private def call_type_arguments(call : Node, source : String) : Array(String)
    types = [] of String
    if type_args = TS.field(call, "type_arguments")
      TS.each_named_child(type_args) { |arg| types << TS.node_text(arg, source) }
      return types
    end
    fn_node = TS.field(call, "function") || return types
    case TS.node_type(fn_node)
    when "index_expression"
      TS.field(fn_node, "index").try { |idx| types << TS.node_text(idx, source) }
    when "type_instantiation_expression"
      TS.field(fn_node, "type_arguments").try { |list| TS.each_named_child(list) { |arg| types << TS.node_text(arg, source) } }
    end
    types
  end

  private def call_selector(call : Node) : Node?
    node = call_callee(call) || return
    node if TS.node_type(node) == "selector_expression"
  end

  private def arguments(call : Node) : Array(Node)
    nodes = [] of Node
    TS.field(call, "arguments").try { |list| TS.each_named_arg(list) { |node| nodes << node } }
    nodes
  end

  # Empty is a typed receiver whose actual server name is outside this file.
  private def server_binding(receiver : String, call : Node, source : String, qualifier : String,
                             globals : Hash(String, String), depth : Int32 = 0) : String?
    return if depth > 4 || !receiver.matches?(Noir::GoBinding::IDENT)
    local = Noir::GoBinding.local(receiver, call, source) || return globals[receiver]?
    if expr = local.value
      if server = constructor_name(expr, source, qualifier)
        return server
      elsif TS.node_type(expr) == "identifier"
        return server_binding(TS.node_text(expr, source), local.declaration, source, qualifier, globals, depth + 1)
      end
    end
    "" if local.type.strip.lchop('*') == "#{qualifier}.Server"
  end

  private def global_servers(root : Node, source : String, qualifier : String) : Hash(String, String)
    result = {} of String => String
    TS.each_named_child(root) do |decl|
      next unless TS.node_type(decl) == "var_declaration"
      TS.walk(decl) do |spec|
        next unless TS.node_type(spec) == "var_spec"
        next unless parent = TS.parent(spec)
        parent = TS.parent(parent) if TS.node_type(parent) == "var_spec_list"
        next unless parent && LibTreeSitter.ts_node_start_byte(parent) == LibTreeSitter.ts_node_start_byte(decl)
        name = Noir::GoBinding.node_field(spec, "name", source)
        next if name.empty?
        if (list = TS.field(spec, "value")) && (value = TS.first_named_arg(list)) && (server = constructor_name(value, source, qualifier))
          result[name] = server
        elsif Noir::GoBinding.node_field(spec, "type", source).strip.lchop('*') == "#{qualifier}.Server"
          result[name] = ""
        end
      end
    end
    result
  end

  private def constructor_name(node : Node, source : String, qualifier : String) : String?
    return unless TS.node_type(node) == "call_expression" && (selector = call_selector(node))
    return unless Noir::GoBinding.node_field(selector, "operand", source) == qualifier &&
                  Noir::GoBinding.node_field(selector, "field", source) == "NewServer"
    implementation = arguments(node).first?
    implementation.try { |value| field_value(value, "Name", source) }.try { |name| literal_string(name, source) } || ""
  end

  private def literal_node(node : Node, call : Node, source : String) : Node
    return node unless TS.node_type(node) == "identifier"
    Noir::GoBinding.local(TS.node_text(node, source), call, source).try(&.value) || node
  end

  private def body(node : Node) : Node?
    node = TS.field(node, "operand") || return if TS.node_type(node) == "unary_expression"
    node = TS.first_named_child(node) || return if TS.node_type(node) == "literal_element"
    case TS.node_type(node)
    when "literal_value"     then node
    when "composite_literal" then TS.field(node, "body")
    end
  end

  private def literal_string(node : Node, source : String) : String?
    node = TS.first_named_child(node) || return if TS.node_type(node) == "literal_element"
    text = TS.node_text(node, source)
    case TS.node_type(node)
    when "interpreted_string_literal" then JSON.parse(text).as_s?
    when "raw_string_literal"         then text[1...-1]
    end
  rescue JSON::ParseException
    nil
  end

  private def field_value(node : Node, key : String, source : String) : Node?
    list = body(node) || return
    TS.each_named_child(list) do |pair|
      next unless (name = TS.field(pair, "key")) && (value = TS.field(pair, "value"))
      return TS.first_named_child(value) || value if TS.node_text(name, source) == key || literal_string(name, source) == key
    end
    nil
  end

  private def literal_keys(node : Node, source : String) : Array(String)
    result = [] of String
    body(node).try do |list|
      TS.each_named_child(list) do |pair|
        if key = TS.field(pair, "key")
          literal_string(key, source).try { |name| result << name }
        end
      end
    end
    result
  end

  private def prompt_args(decl : Node, source : String) : Array(String)
    result = [] of String
    field_value(decl, "Arguments", source).try { |args| body(args) }.try do |list|
      TS.each_named_child(list) do |arg|
        field_value(arg, "Name", source).try { |name| literal_string(name, source) }.try { |name| result << name }
      end
    end
    result
  end

  private def input_fields(handler : Node, root : Node, source : String, file : String,
                           structs : Noir::GoStructFields::Index, param_index : Int32 = 2) : Array(String)
    case TS.node_type(handler)
    when "identifier"
      name = TS.node_text(handler, source)
      TS.each_named_child(root) do |decl|
        handler = decl if TS.node_type(decl) == "function_declaration" && Noir::GoBinding.node_field(decl, "name", source) == name
      end
    when "selector_expression"
      name = Noir::GoBinding.node_field(handler, "field", source)
      receiver = Noir::GoBinding.node_field(handler, "operand", source)
      destination = Noir::GoBinding.destination(receiver, handler, source, file, Noir::GoBinding::Arguments.new) || return [] of String
      receiver_type = destination.type.strip.lchop('*')
      methods = [] of Node
      TS.each_named_child(root) do |decl|
        next unless TS.node_type(decl) == "method_declaration" && Noir::GoBinding.node_field(decl, "name", source) == name
        declared_receiver = TS.field(decl, "receiver").try { |list| TS.first_named_child(list) }
        next unless declared_receiver
        declared_type = Noir::GoBinding.node_field(declared_receiver, "type", source).strip.lchop('*')
        methods << decl if declared_type == receiver_type
      end
      handler = methods.first if methods.size == 1
    end
    type = function_params(handler, source)[param_index]?.try(&.type) || return [] of String
    struct_param_names(type, file, structs)
  end

  private def struct_param_names(type : String, file : String, structs : Noir::GoStructFields::Index) : Array(String)
    Noir::GoBinding.params("json", "MCP", Noir::GoBinding::Destination.new(type, file), structs)
      .reject { |param| param.tags.any? { |tag| tag.name == "unresolved" } }.map(&.name)
  end
end
