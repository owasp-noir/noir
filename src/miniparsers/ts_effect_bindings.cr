module Noir::TSContractExtractor
  # Endpoint factories and parameter builders are value imports. Keep a
  # negative binding for a conflicting import so it cannot fall through to
  # the conventional global names used by snippets and local barrels.
  private class EffectBindings
    ROOTS   = {"@effect/platform", "effect/unstable/httpapi", "effect/http-api"}
    MODULES = {"HttpApiEndpoint", "HttpApiSchema"}
    @names = {"HttpApiEndpoint" => "HttpApiEndpoint", "HttpApiSchema" => "HttpApiSchema"}

    def initialize(@source : String)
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

    def destructure(pattern, platform)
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
        bind(TreeSitter.node_text(local, @source), TreeSitter.node_text(key, @source), platform)
      end
    end

    def includes?(name : String)
      @names.has_key?(name)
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
          allowed = ROOTS.includes?(from) || from.starts_with?('.')
          bind(local, exported, !type_only && !type_keyword?(spec) && allowed)
        end
      when "namespace_import", "identifier"
        local = TreeSitter.node_type(part) == "identifier" ? part : TreeSitter.first_named_arg(part)
        return unless local
        name = TreeSitter.node_text(local, @source)
        mod = if ROOTS.includes?(from)
                "*"
              elsif ROOTS.includes?(from.rpartition('/')[0])
                from.rpartition('/')[2]
              elsif from.starts_with?('.')
                name
              end
        bind(name, mod || "", !type_only)
      end
    end

    private def bind(local, exported, allowed)
      if allowed && (MODULES.includes?(exported) || exported == "*")
        @names[local] = exported
      elsif MODULES.includes?(local)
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
