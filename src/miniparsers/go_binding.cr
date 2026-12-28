require "./go_struct_fields"
require "../models/endpoint"

# A destination keeps the file where its type was written, including when a
# helper accepts it as an interface or a generic parameter.
module Noir::GoBinding
  extend self
  alias TS = Noir::TreeSitter
  record Destination, type : String, file : String, local_types : Hash(String, String)? = nil
  alias Arguments = Hash(String, Destination)

  record Local, type : String, value : LibTreeSitter::TSNode?, declaration : LibTreeSitter::TSNode, parameter : Bool = false do
    def expression(source) : String
      value.try { |node| TS.node_text(node, source) } || ""
    end
  end

  private def assignment(type, node, key, slot = 0) : Local
    expr = nil.as(LibTreeSitter::TSNode?)
    TS.field(node, key).try do |list|
      index = 0
      TS.each_named_arg(list) do |child|
        expr = child if index == slot
        index += 1
      end
    end
    Local.new(type, expr, node)
  end

  private def declaration_local(spec, name, source) : Local?
    slot = 0
    TS.each_named_arg(spec) do |id|
      next unless TS.node_type(id) == "identifier"
      return assignment(node_field(spec, "type", source), spec, "value", slot) if TS.node_text(id, source) == name
      slot += 1
    end
    nil
  end

  private def initializer_local(name, parent, child, source) : Local?
    init = TS.field(parent, "initializer") || return
    return if init.id == child.id
    return unless {"short_var_declaration", "assignment_statement"}.includes?(TS.node_type(init))
    names = node_field(init, "left", source).split(',').map(&.strip)
    slot = names.index(name) || return
    assignment("", init, "right", slot)
  end

  private def each_binding_spec(node, &block : LibTreeSitter::TSNode ->) : Nil
    case TS.node_type(node)
    when "var_spec", "const_spec"
      yield node
    when "var_declaration", "const_declaration", "var_spec_list"
      TS.each_named_arg(node) { |child| each_binding_spec(child, &block) }
    end
  end

  private def declares_local?(node, name, source) : Bool
    if TS.node_type(node) == "short_var_declaration"
      return node_field(node, "left", source).split(',').any? { |part| part.strip == name }
    end
    found = false
    each_binding_spec(node) { |spec| found = true if declaration_local(spec, name, source) }
    found
  end

  # Look backwards through enclosing Go blocks. A later declaration or a
  # variable declared in a sibling closure cannot type this call's argument.
  def local(name : String, at : LibTreeSitter::TSNode, source : String) : Local?
    child = at
    while parent = TS.parent(child)
      case TS.node_type(parent)
      when "statement_list", "block", "expression_case", "default_case", "type_case"
        latest = nil
        TS.each_named_child(parent) do |statement|
          break if LibTreeSitter.ts_node_start_byte(statement) >= LibTreeSitter.ts_node_start_byte(child)
          if {"var_declaration", "const_declaration"}.includes?(TS.node_type(statement))
            each_binding_spec(statement) do |spec|
              if found = declaration_local(spec, name, source)
                latest = found
              end
            end
          elsif {"short_var_declaration", "assignment_statement"}.includes?(TS.node_type(statement))
            names = node_field(statement, "left", source).split(',').map(&.strip)
            if slot = names.index(name)
              declared = latest.try(&.type) || ""
              latest = assignment(declared, statement, "right", slot)
            end
          end
        end
        return latest if latest
      when "function_declaration", "method_declaration", "func_literal"
        {"parameters", "receiver", "result"}.each do |key|
          next unless list = TS.field(parent, key)
          TS.each_named_child(list) do |param|
            next unless TS.node_type(param) == "parameter_declaration"
            TS.each_named_child(param) do |id|
              return Local.new(node_field(param, "type", source), nil, param, parameter: true) if TS.node_type(id) == "identifier" && TS.node_text(id, source) == name
            end
          end
        end
      when "for_statement"
        if found = initializer_local(name, parent, child, source)
          return found
        end
        if (body = TS.field(parent, "body")) && LibTreeSitter.ts_node_start_byte(child) >= LibTreeSitter.ts_node_start_byte(body)
          TS.each_named_arg(parent) do |range|
            next unless TS.node_type(range) == "range_clause"
            left = TS.field(range, "left") || next
            TS.each_named_arg(left) do |id|
              if TS.node_type(id) == "identifier" && TS.node_text(id, source) == name
                return Local.new("", nil, range)
              end
            end
          end
        end
      when "if_statement", "expression_switch_statement", "type_switch_statement"
        if found = initializer_local(name, parent, child, source)
          return found
        end
      end
      child = parent
    end
    nil
  end

  def node_field(node, key, source) : String
    TS.field(node, key).try { |field| TS.node_text(field, source) } || ""
  end

  IDENT        = /\A[\p{L}_][\p{L}\d_]*\z/
  TYPE_LITERAL = /\A(?:&\s*)?((?:\w+\.)?\w+)\s*\{/
  NEW_TYPE     = /\Anew\(\s*((?:\w+\.)?\w+)\s*\)\z/

  # Local type declarations share the scope of their block. Keep this
  # environment with the destination when it crosses into a helper's file.
  private def typed(type, file, at, source) : Destination
    return Destination.new(type, file) unless source.includes?("type")
    locals = Hash(String, String).new
    child = at
    while parent = TS.parent(child)
      if {"statement_list", "block"}.includes?(TS.node_type(parent))
        TS.each_named_child(parent) do |statement|
          break if LibTreeSitter.ts_node_start_byte(statement) >= LibTreeSitter.ts_node_start_byte(child)
          next unless TS.node_type(statement) == "type_declaration"
          TS.each_named_child(statement) do |spec|
            next unless {"type_spec", "type_alias"}.includes?(TS.node_type(spec))
            locals.put_if_absent(node_field(spec, "name", source)) { node_field(spec, "type", source) }
          end
        end
      end
      child = parent
    end
    Destination.new(type, file, locals.empty? ? nil : locals)
  end

  def destination(text, call, source, file, forwarded : Arguments, depth = 0) : Destination?
    return if depth > 8
    name = text.strip.lchop('&').strip
    expr = name
    if name.matches?(IDENT)
      decl = local(name, call, source)
      return forwarded[name]? unless decl
      if decl.value.nil?
        return forwarded[name] if decl.parameter && forwarded.has_key?(name)
        return typed(decl.type, file, decl.declaration, source)
      end
      return typed(decl.type, file, decl.declaration, source) unless decl.type.empty?
      if type = literal_type(decl.value, source)
        return typed(type, file, decl.declaration, source)
      end
      expr = decl.expression(source)
      if value = decl.value
        if expr.lchop('&').matches?(IDENT)
          return destination(expr, value, source, file, forwarded, depth + 1)
        end
      end
    elsif text.includes?('{') && (args = TS.field(call, "arguments"))
      TS.each_named_arg(args) do |arg|
        next unless TS.node_text(arg, source) == text
        if type = literal_type(arg, source)
          return typed(type, file, arg, source)
        end
      end
    end
    if factory = forwarded[expr]?
      return factory
    end
    if m = expr.match(TYPE_LITERAL) || expr.match(NEW_TYPE)
      typed(m[1], file, call, source)
    end
  end

  # Method values reaching a local call after a conditional reassignment.
  # A straight-line assignment kills earlier candidates. A nested short
  # declaration shadows the outer variable, including in a switch case.
  def assigned_methods(name, call, source) : Array(LibTreeSitter::TSNode)
    assigned_values(name, call, source, "selector_expression")
  end

  def assigned_closures(name, call, source) : Array(LibTreeSitter::TSNode)
    assigned_values(name, call, source, "func_literal")
  end

  private def assigned_values(name, call, source, kind) : Array(LibTreeSitter::TSNode)
    result = [] of LibTreeSitter::TSNode
    local = local(name, call, source) || return result
    block = TS.parent(local.declaration) || return result
    while {"var_declaration", "var_spec_list"}.includes?(TS.node_type(block))
      block = TS.parent(block) || return result
    end
    return result unless {"statement_list", "block", "expression_case", "default_case", "type_case"}.includes?(TS.node_type(block))
    TS.each_named_arg(block) do |statement|
      break if LibTreeSitter.ts_node_start_byte(statement) >= LibTreeSitter.ts_node_start_byte(call)
      collect_assignments(statement, name, source, result, false, LibTreeSitter.ts_node_start_byte(call), kind)
    end
    result
  end

  private def collect_assignments(node, name, source, result, conditional, before, kind) : Nil
    return if LibTreeSitter.ts_node_start_byte(node) >= before
    case TS.node_type(node)
    when "assignment_statement", "short_var_declaration"
      if slot = node_field(node, "left", source).split(',').map(&.strip).index(name)
        result.clear unless conditional
        value = assignment("", node, "right", slot).value.try { |expr| TS.unwrap_expression(expr) }
        result << value if value && TS.node_type(value) == kind
      end
    when "var_spec"
      if local = declaration_local(node, name, source)
        result.clear unless conditional
        value = local.value.try { |expr| TS.unwrap_expression(expr) }
        result << value if value && TS.node_type(value) == kind
      end
    when "var_declaration", "var_spec_list"
      TS.each_named_arg(node) { |child| collect_assignments(child, name, source, result, conditional, before, kind) }
    when "func_literal", "function_declaration"
      return
    else
      TS.each_named_arg(node) do |child|
        break if declares_local?(child, name, source)
        collect_assignments(child, name, source, result, true, before, kind)
      end
    end
  end

  # Concrete arguments on an unconditional router delegation, e.g. a method
  # returning pkg.Router(s). Keep the declaring file across package boundaries.
  def returned_types(body, source, file, bound) : Hash(Int32, Destination)
    result = Hash(Int32, Destination).new
    statement = TS.first_named_arg(body)
    if statement && TS.node_type(statement) == "statement_list"
      return result unless TS.named_arg_count(statement) == 1
      statement = TS.first_named_arg(statement)
    end
    return result unless statement && TS.node_type(statement) == "return_statement"
    list = TS.first_named_arg(statement) || return result
    call = TS.first_named_arg(list) || return result
    call_arguments(call, source, file, bound)
  end

  private def call_arguments(call, source, file, bound)
    result = Hash(Int32, Destination).new
    args = TS.field(call, "arguments") || return result
    index = 0
    TS.each_named_arg(args) do |arg|
      if dest = destination(TS.node_text(arg, source), call, source, file, bound)
        result[index] = dest
      end
      index += 1
    end
    result
  end

  # Arguments to a builder passed to a mount. Keep separate bindings for
  # repeated mounts of the same builder with different implementations.
  def builder_arguments(node, source, file, method, bound = Arguments.new)
    sites = Hash(Int32, Hash(Int32, Destination)).new
    TS.walk(node) do |call|
      next unless TS.node_type(call) == "call_expression"
      next unless fn = TS.field(call, "function")
      next unless node_field(fn, "field", source) == method
      args = TS.field(call, "arguments") || next
      builder = nil
      TS.each_named_arg(args) { |arg| builder = arg }
      next unless builder && TS.node_type(builder) == "call_expression"
      types = call_arguments(builder, source, file, bound)
      sites[LibTreeSitter.ts_node_end_byte(call).to_i] = types unless types.empty?
    end
    sites
  end

  def parameter_types(decl, source, types) : Arguments
    result = Arguments.new
    return result if types.empty?
    params = TS.field(decl, "parameters") || return result
    index = 0
    TS.each_named_arg(params) do |param|
      TS.each_named_arg(param) do |name|
        next unless TS.node_type(name) == "identifier" && name.id != TS.field(param, "type").try(&.id)
        result[TS.node_text(name, source)] = types[index] if types.has_key?(index)
        index += 1
      end
    end
    result
  end

  # Transfer only fields actually initialized with the delegated argument in
  # the receiver's reaching composite literal. Other instances stay separate.
  def receiver_fields(receiver, at, source, bound, target) : Arguments
    fields = Arguments.new
    return fields if bound.empty? || !receiver.matches?(IDENT)
    value = local(receiver, at, source).try(&.value) || return fields
    value = TS.field(value, "operand") if TS.node_type(value) == "unary_expression"
    return fields unless value && TS.node_type(value) == "composite_literal"
    body = TS.field(value, "body") || return fields
    TS.each_named_arg(body) do |entry|
      next unless TS.node_type(entry) == "keyed_element"
      if dest = bound[node_field(entry, "value", source)]?
        fields["#{target}.#{node_field(entry, "key", source)}"] = dest
      end
    end
    fields
  end

  private def literal_type(value, source) : String?
    value = TS.field(value, "operand") if value && TS.node_type(value) == "unary_expression"
    node_field(value, "type", source) if value && TS.node_type(value) == "composite_literal"
  end

  # A method value can close over a different request factory at each
  # registration. Read the literal on that receiver's reaching assignment.
  alias FactorySites = Hash(Tuple(Int32, String), Arguments)

  # Concrete types returned by simple function-literal fields on a local
  # receiver, such as `MigrationStruct: func() Migrator { return &todoist.Migration{} }`.
  def receiver_factory_types(receiver : String, at : LibTreeSitter::TSNode, source : String) : Hash(String, String)
    factories = Hash(String, String).new
    return factories unless receiver.matches?(IDENT)
    value = local(receiver, at, source).try(&.value) || return factories
    value = TS.field(value, "operand") if TS.node_type(value) == "unary_expression"
    return factories unless value && TS.node_type(value) == "composite_literal" && (body = TS.field(value, "body"))

    TS.each_named_child(body) do |entry|
      next unless TS.node_type(entry) == "keyed_element"
      key = node_field(entry, "key", source)
      field = TS.field(entry, "value").try { |v| TS.first_named_arg(v) }
      next unless field && TS.node_type(field) == "func_literal"
      block = TS.field(field, "body") || next
      # Only a factory with a single unconditional composite-literal return.
      if match = TS.node_text(block, source).match(/\A\{\s*return\s+&?((?:\w+\.)?\w+)\s*\{[^{}]*\}\s*;?\s*\}\z/m)
        factories[key] = match[1]
      end
    end
    factories
  end

  # Factory fields on call receivers, keyed by the call's start byte. The Go
  # router-builder pass uses this for calls such as `web.RegisterRoutes(g)`;
  # parsing is only requested when a builder reads one of these fields.
  def receiver_factory_sites(source : String, fields : Set(String)) : Hash(UInt32, Hash(String, String))
    sites = Hash(UInt32, Hash(String, String)).new
    return sites if fields.empty?
    TS.parse_go(source) do |root|
      TS.walk(root) do |call|
        next unless TS.node_type(call) == "call_expression"
        function = TS.field(call, "function") || next
        next unless TS.node_type(function) == "selector_expression"
        receiver = node_field(function, "operand", source)
        factories = receiver_factory_types(receiver, call, source)
        factories.select! { |field, _| fields.includes?(field) }
        sites[LibTreeSitter.ts_node_start_byte(call)] = factories unless factories.empty?
      end
    end
    sites
  end

  def factory_sites(source : String, file : String) : FactorySites
    sites = FactorySites.new
    TS.parse_go(source) do |root|
      TS.walk(root) do |call|
        next unless TS.node_type(call) == "call_expression" && (args = TS.field(call, "arguments"))
        TS.each_named_arg(args) do |arg|
          next unless TS.node_type(arg) == "selector_expression"
          receiver = node_field(arg, "operand", source)
          next unless receiver.matches?(IDENT)
          factories = Arguments.new
          receiver_factory_types(receiver, call, source).each do |key, type|
            factories[key] = Destination.new(type, file)
          end
          unless factories.empty?
            sites[{LibTreeSitter.ts_node_end_byte(call).to_i, TS.node_text(arg, source)}] = factories
          end
        end
      end
    end
    sites
  end

  private record BindingRule, key : String, location : String, fallback : Bool, gin_default : Bool, gin_validation : Bool
  private record Candidate, name : String, dest : Destination, required : Bool, quoted : Bool

  # Select before expanding schemas. A tie removes the name, but its rank
  # must survive so a deeper field cannot revive it. Keep the winning
  # position to emit fields in declaration order across embedded structs.
  private class Selection
    getter fields = [] of Candidate
    @winners = Hash(String, Tuple(Int32, Int32)).new
    @embedded = Hash(Tuple(String, String), Int32).new

    # encoding/json counts repeated direct fields but queues each embedded
    # type's children just once at its shallowest level. This also prevents
    # exponential walks through repeated diamonds.
    def repeated?(file : String, type : String, depth : Int32) : Bool
      key = {file, type.rpartition('.').last}
      return true if (previous = @embedded[key]?) && previous <= depth
      @embedded[key] = depth
      false
    end

    def add(field : Candidate, rank : Int32?) : Nil
      if rank
        if previous = @winners[field.name]?
          return if rank > previous[0]
          if rank == previous[0]
            @winners[field.name] = {rank, -1}
            return
          end
        end
        @winners[field.name] = {rank, @fields.size}
      end
      @fields << field
    end

    def selected?(name : String, position : Int32) : Bool
      @winners.empty? || @winners[name][1] == position
    end
  end

  private def fields_for(index, dest : Destination, rule : BindingRule, visiting = Set(Destination).new) : Array(Param)?
    dest = Destination.new(Noir::GoStructFields.base_type(dest.type), dest.file, dest.local_types)
    return unless visiting.add?(dest)
    begin
      selection = Selection.new
      return unless collect_fields(index, dest, rule, selection, 0, Set(Destination).new)
      result = Array(Param).new(selection.fields.size)
      selection.fields.each_with_index do |field, position|
        next unless selection.selected?(field.name, position)
        param = Param.new(field.name, "", rule.location)
        param.required = true if field.required
        param.schema = field_schema(index, field.dest, rule, visiting, 0, field.quoted)
        result << param
      end
      result
    ensure
      visiting.delete(dest)
    end
  end

  # Embedding depth determines JSON precedence. Following a type alias
  # does not increase it. Schema recursion has a separate cycle guard.
  private def collect_fields(index, dest : Destination, rule, selection, depth, active) : Bool
    return true if active.size >= 32 || !active.add?(dest)
    begin
      type = Noir::GoStructFields.base_type(dest.type)
      if local_type = dest.local_types.try(&.[type]?)
        return collect_fields(index, Destination.new(local_type, dest.file, dest.local_types), rule, selection, depth, active)
      end
      file, fields = index.declaration(type, dest.file) || return false
      local_types = dest.local_types if type.matches?(/\Astruct\s*\{/)
      json = rule.key == "json"
      repeated = json && depth > 0 && selection.repeated?(file, type, depth)
      fields.each do |field|
        name = field.embedded ? field.name.rpartition('.').last : field.name
        exported = name[0]?.try(&.uppercase?)
        next unless field.embedded || exported
        tag = Noir::GoStructFields.lookup(field.tag, rule.key)
        next if tag == "-"
        wire, _, options = tag.to_s.partition(',')
        next if !json && wire == "-"
        wire = "" if json && !wire.empty? && !valid_json_name?(wire)
        child = Destination.new(field.type, file, local_types)
        if field.embedded && wire.empty?
          next if repeated && (local_types.try(&.has_key?(field.type)) || index.declaration(field.type, file))
          next if collect_fields(index, child, rule, selection, depth + 1, active)
        end
        tagged = !wire.empty?
        next unless exported || (json && tagged && index.declaration(field.type, file))
        unless tagged
          next unless rule.fallback
          next if rule.gin_default && !tag && Noir::GoStructFields.lookup(field.tag, "form")
          wire = name
        end
        next if wire.empty? || (!json && wire.blank?)
        required = rule.gin_validation && Noir::GoStructFields.lookup(field.tag, "binding").try(&.partition(',').first) == "required"
        quoted = json && options.includes?("string") && options.split(',').includes?("string")
        # Depth wins first, then an explicit name at the same depth.
        rank = depth * 2 + (tagged ? 0 : 1) if json
        selection.add(Candidate.new(wire, child, required, quoted), rank)
      end
      true
    ensure
      active.delete(dest)
    end
  end

  # encoding/json accepts letters, decimal digits and a fixed set of
  # punctuation. An invalid name falls back to the Go field name.
  private def valid_json_name?(name : String) : Bool
    name.valid_encoding? && name.each_char.all? do |char|
      char.ascii_alphanumeric? || char == '_' || "!#$%&()*+-./:;<=>?@[]^{|}~ ".includes?(char) ||
        (!char.ascii? && char.to_s.matches?(/\A[\p{L}\p{Nd}]\z/))
    end
  end

  private def field_schema(index, dest : Destination, rule, visiting : Set(Destination), depth : Int32, quoted = false) : ParamSchema?
    return if depth > 8 || visiting.size > 8
    type = Noir::GoStructFields.base_type(dest.type)
    case type
    when "string", "[]byte", "[]uint8", "time.Time"       then ParamSchema.new("string")
    when "bool"                                           then ParamSchema.new(quoted ? "string" : "boolean")
    when "float32", "float64"                             then ParamSchema.new(quoted ? "string" : "number")
    when /\A(?:u?int(?:8|16|32|64)?|uintptr|byte|rune)\z/ then ParamSchema.new(quoted ? "string" : "integer")
    when /\Amap\[/                                        then ParamSchema.new("object") if rule.location == "json"
    when /\A\[\s*\d*\s*\]\s*(.+)\z/m
      item = Destination.new($1, dest.file, dest.local_types)
      ParamSchema.new("array", items: field_schema(index, item, rule, visiting, depth + 1))
    else
      return unless rule.location == "json"
      if local = dest.local_types.try(&.[type]?)
        return field_schema(index, Destination.new(local, dest.file, dest.local_types), rule, visiting, depth + 1, quoted)
      end
      if !type.matches?(/\Astruct\s*\{/) && (target = index.alias_target(type, dest.file))
        return field_schema(index, Destination.new(target[1], target[0]), rule, visiting, depth + 1, quoted)
      end
      nested = BindingRule.new("json", "json", true, false, rule.gin_validation)
      properties = fields_for(index, dest, nested, visiting)
      ParamSchema.new("object", properties: properties) if properties
    end
  end

  def opaque(type : String) : Param
    param = Param.new("body", "", type)
    param.tags << Tag.new("unresolved", "Request binding destination could not be expanded", "go")
    param
  end

  # Each entry is the wire tag, output location and whether an exported
  # untagged field binds by Go name.
  # Fiber v2 parsers use explicit tags, including reqHeader and params
  # where the v3 binder uses header and uri.
  def params(kind : String, method : String, dest : Destination?, index : Noir::GoStructFields::Index?) : Array(Param)
    rules = case kind
            when "echo"
              tags = [{"param", "path", false}]
              tags << {"query", "query", false} if {"GET", "HEAD", "DELETE"}.includes?(method)
              tags.concat([{"json", "json", true}, {"form", "form", false}]) unless {"GET", "HEAD"}.includes?(method)
              tags
            when "BodyParser"      then [{"json", "json", false}, {"form", "form", false}]
            when "QueryParser"     then [{"query", "query", false}]
            when "ReqHeaderParser" then [{"reqHeader", "header", false}]
            when "ParamsParser"    then [{"params", "path", false}]
            when "CookieParser"    then [{"cookie", "cookie", false}]
            when "fiber_body"      then [{"json", "json", true}, {"form", "form", false}]
            when "fiber_form"      then [{"form", "form", true}]
            when "fiber_query"     then [{"query", "query", true}]
            when "fiber_header"    then [{"header", "header", true}]
            when "fiber_cookie"    then [{"cookie", "cookie", true}]
            when "fiber_uri"       then [{"uri", "path", true}]
            when "gin"
              method == "GET" ? [{"form", "query", true}] : [{"json", "json", true}, {"form", "form", true}]
            when "query"            then [{"form", "query", true}]
            when "echo_query"       then [{"query", "query", false}]
            when "uri"              then [{"uri", "path", true}]
            when "param"            then [{"param", "path", false}]
            when "header"           then [{"header", "header", true}]
            when "echo_header"      then [{"header", "header", false}]
            when "form"             then [{"form", "form", true}]
            when "json", "gin_json" then [{"json", "json", true}]
            else                         return [opaque("json")]
            end
    result = [] of Param
    resolved = false
    if dest && index
      rules.each do |key, location, fallback|
        gin_validation = {"gin", "gin_json", "query", "uri", "header", "form"}.includes?(kind)
        rule = BindingRule.new(key, location, fallback, kind == "gin" && key == "json", gin_validation)
        if fields = fields_for(index, dest, rule)
          resolved = true
          result.concat(fields)
        end
      end
    end
    if kind.ends_with?("Parser")
      result << opaque("json") if kind == "BodyParser" && result.empty?
      return result
    end
    resolved ? result : [opaque({"echo", "gin"}.includes?(kind) ? "json" : rules.first[1])]
  end
end
