module Noir::TSContractExtractor
  # Endpoint factories and parameter builders are value imports. Keep a
  # negative binding for a conflicting import so it cannot fall through to
  # the conventional global names used by snippets and local barrels.
  private class EffectBindings
    ROOTS   = {"@effect/platform", "effect/unstable/httpapi", "effect/http-api"}
    MODULES = {"HttpApiEndpoint", "HttpApiSchema", "HttpApiGroup", "HttpApi", "Schema", "Struct"}
    @names : Hash(String, String) = MODULES.to_h { |name| {name, name} }
    getter verbs = {} of String => String
    getter members = {} of String => Tuple(String, LibTreeSitter::TSNode)

    getter shapes = {} of Pointer(Void) => EffectShape
    getter? from_key : Bool

    def initialize(@source : String)
      @from_key = @source.includes?("fromKey")
    end

    def record(stmt)
      case TreeSitter.node_type(stmt)
      when "import_statement"
        path = TreeSitter.field(stmt, "source") || return
        from = TreeSitter.decode_string_literal(path, @source)
        type_only = type_keyword?(stmt)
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
        if value && EFFECT_VERBS.has_key?(exported)
          @members[name] = {exported, value}
        end
      end
    end

    def includes?(name : String)
      name == "require" || @names.has_key?(name) || @verbs.has_key?(name) || @members.has_key?(name)
    end

    def [](name : String)
      @names[name]?
    end

    private def read_import(part, from, type_only)
      case TreeSitter.node_type(part)
      when "named_imports"
        TreeSitter.each_named_arg(part) do |spec|
          name = TreeSitter.field(spec, "name") || next
          local = TreeSitter.node_text(TreeSitter.field(spec, "alias") || name, @source)
          exported = TreeSitter.node_text(name, @source)
          value = !type_only && !type_keyword?(spec)
          allowed = ROOTS.includes?(from) || from.starts_with?('.') || (from.in?("effect", "@effect/schema") && exported.in?("Schema", "Struct"))
          bind(local, exported, value && allowed)
          if value && EFFECT_VERBS.has_key?(exported) && ROOTS.any? { |root| from == "#{root}/HttpApiEndpoint" }
            @verbs[local] = EFFECT_VERBS[exported]
          end
        end
      when "namespace_import", "identifier"
        local = TreeSitter.node_type(part) == "identifier" ? part : TreeSitter.first_named_arg(part)
        return unless local
        name = TreeSitter.node_text(local, @source)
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

    private def type_keyword?(node)
      LibTreeSitter.ts_node_child_count(node).times do |i|
        child = LibTreeSitter.ts_node_child(node, i)
        break if LibTreeSitter.ts_node_is_named(child) && TreeSitter.node_type(child) != "comment"
        return true if TreeSitter.node_type(child) == "type"
      end
      false
    end
  end
end
