module Noir::TSContractExtractor
  # Endpoint factories and parameter builders are value imports. Keep a
  # negative binding for a conflicting import so it cannot fall through to
  # the conventional global names used by snippets and local barrels.
  private class EffectBindings
    ROOTS        = {"@effect/platform", "effect/unstable/httpapi", "effect/http-api"}
    MODULES      = {"HttpApiEndpoint", "HttpApiSchema", "HttpApiGroup", "HttpApi", "Schema", "Struct"}
    PATH_SCHEMAS = Set{"String", "NonEmptyString", "NumberFromString", "UUID", "ULID", "BooleanFromString", "BigInt", "Date"}
    OPERATIONS   = PATH_SCHEMAS | Set{"param", "optional", "Struct", "TaggedStruct", "Union", "Class", "TaggedClass", "TaggedError", "TaggedRequest",
                                      "pick", "omit", "extend", "fieldsAssign", "encodeKeys", "fromKey",
                                      "asFormUrlEncoded", "asMultipart", "asMultipartStream", "asJson"}

    @names : Hash(String, String) = MODULES.to_h { |name| {name, name} }
    getter verbs = {} of String => String
    getter operations = {} of String => Tuple(String, String)
    getter members = {} of String => Tuple(String, LibTreeSitter::TSNode)

    getter shapes = {} of Pointer(Void) => EffectShape
    getter? from_key : Bool
    getter? field_spreads : Bool

    getter file : EffectFile?

    def initialize(@source : String, @file : EffectFile? = nil)
      @field_spreads = !@file.nil? && @source.includes?("fields") && @source.includes?("...")
      @from_key = @source.includes?("fromKey")
    end

    def record(stmt)
      case TreeSitter.node_type(stmt)
      when "import_statement"
        path = TreeSitter.field(stmt, "source") || return
        from = TreeSitter.decode_string_literal(path, @source)
        type_only = EffectBindings.type_keyword?(stmt)
        TreeSitter.each_named_arg(stmt) do |clause|
          next unless TreeSitter.node_type(clause) == "import_clause"
          TreeSitter.each_named_arg(clause) { |part| read_import(part, from, type_only) }
        end
      when "function_declaration", "generator_function_declaration", "enum_declaration"
        if name = TreeSitter.field(stmt, "name")
          bind(TreeSitter.node_text(name, @source), "", false)
        end
      end
    end

    def destructure(pattern, from, value)
      TreeSitter.each_named_arg(pattern) do |part|
        case TreeSitter.node_type(part)
        when "shorthand_property_identifier_pattern"
          key = local = part
        when "pair_pattern"
          key = TreeSitter.field(part, "key") || next
          local = TreeSitter.field(part, "value") || next
        else
          next
        end
        name = TreeSitter.node_text(local, @source)
        exported = TreeSitter.node_text(key, @source)
        bind(name, exported, ROOTS.includes?(from) || (from.in?("effect", "@effect/schema") && exported.in?("Schema", "Struct")))
        if value && (EFFECT_VERBS.has_key?(exported) || OPERATIONS.includes?(exported))
          @members[name] = {exported, value}
        end
      end
    end

    def includes?(name : String)
      name == "require" || @file.try { |file| file.imports.has_key?(name) || file.namespaces.has_key?(name) } || @names.has_key?(name) || @verbs.has_key?(name) || @members.has_key?(name) || @operations.has_key?(name)
    end

    def [](name : String)
      @names[name]?
    end

    private def operation_module(from)
      case from
      when "effect/Schema", "@effect/schema/Schema" then "Schema"
      when "effect/Struct"                          then "Struct"
      else
        root, _, mod = from.rpartition('/')
        mod if mod == "HttpApiSchema" && ROOTS.includes?(root)
      end
    end

    private def read_import(part, from, type_only)
      case TreeSitter.node_type(part)
      when "named_imports"
        TreeSitter.each_named_arg(part) do |spec|
          name = TreeSitter.field(spec, "name") || next
          local = TreeSitter.node_text(TreeSitter.field(spec, "alias") || name, @source)
          exported = TreeSitter.node_text(name, @source)
          value = !type_only && !EffectBindings.type_keyword?(spec)
          if value && (from.starts_with?("./") || from.starts_with?("../") || (from.starts_with?('@') && !from.starts_with?("@effect/")))
            @file.try { |file| file.imports[local] = {from, exported} }
          end
          allowed = ROOTS.includes?(from) || from.starts_with?('.') || (from.in?("effect", "@effect/schema") && exported.in?("Schema", "Struct"))
          bind(local, exported, value && allowed)
          if value && EFFECT_VERBS.has_key?(exported) && ROOTS.any? { |root| from == "#{root}/HttpApiEndpoint" }
            @verbs[local] = EFFECT_VERBS[exported]
          elsif OPERATIONS.includes?(exported) && (owner = operation_module(from))
            # Keep negative imports too so a type-only schema cannot
            # become a synthetic parameter in a tagged path.
            @operations[local] = {value ? owner : "", exported}
          end
        end
      when "namespace_import", "identifier"
        local = TreeSitter.node_type(part) == "identifier" ? part : TreeSitter.first_named_arg(part)
        return unless local
        name = TreeSitter.node_text(local, @source)
        if !type_only && TreeSitter.node_type(part) == "namespace_import" && (from.starts_with?("./") || from.starts_with?("../"))
          @file.try { |file| file.namespaces[name] = from }
        end
        mod = if ROOTS.includes?(from)
                "*"
              elsif from.in?("effect", "@effect/schema")
                "effect"
              elsif from.in?("effect/Schema", "@effect/schema/Schema")
                "Schema"
              elsif from == "effect/Struct"
                "Struct"
              elsif ROOTS.includes?(from.rpartition('/')[0])
                from.rpartition('/')[2]
              elsif from.starts_with?('.')
                name
              end
        bind(name, mod || "", !type_only)
      end
    end

    private def bind(local, exported, allowed)
      if allowed && (MODULES.includes?(exported) || exported.in?("*", "effect"))
        @names[local] = exported
      elsif MODULES.includes?(local) || local == "require"
        @names[local] = ""
      end
    end

    def self.type_keyword?(node)
      LibTreeSitter.ts_node_child_count(node).times do |i|
        child = LibTreeSitter.ts_node_child(node, i)
        break if LibTreeSitter.ts_node_is_named(child) && TreeSitter.node_type(child) != "comment"
        return true if TreeSitter.node_type(child) == "type"
      end
      false
    end
  end

  # A named import, a destructured member and a const alias must still
  # belong to the requested module. In particular, Struct.pick and
  # Schema.pick take different arguments.
  private def effect_operation(call, owner, ctx) : String?
    return unless ctx.grammar.type(call) == "call_expression"
    fn = TreeSitter.field(call, ctx.grammar.function_id) || return
    effect_member(fn, owner, ctx)
  end

  private def effect_member(fn, owner, ctx) : String?
    bindings = ctx.effect_bindings || return
    (MAX_ALIAS_DEPTH + 1).times do
      fn = ctx.grammar.unwrap(fn)
      case ctx.grammar.type(fn)
      when "identifier"
        name = text(fn, ctx)
        if ctx.decls.has_key?(name)
          fn = ctx.static_decl(fn) || return
          next
        end
        return if ctx.nested_effect? && ctx.shadowed?(fn, name)
        if imported = bindings.operations[name]?
          return imported[1] if imported[0] == owner
        elsif member = bindings.members[name]?
          return member[0] if effect_module?(member[1], owner, ctx)
        end
        return
      when "member_expression"
        object = TreeSitter.field(fn, ctx.grammar.object_id) || return
        return unless effect_module?(ctx.grammar.unwrap(object), owner, ctx)
        prop = TreeSitter.field(fn, ctx.grammar.property_id) || return
        return text(prop, ctx)
      else
        return
      end
    end
    nil
  end
end
