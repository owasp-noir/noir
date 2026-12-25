require "./js_ts_ast_helpers"

module Noir
  # Only the options passed to the static plugin describe a directory.
  # Other plugins can also take root and prefix options.
  module FastifyStatic
    extend self
    include JSTSAstHelpers

    private alias Node = LibTreeSitter::TSNode
    private PACKAGE = /\A(?:@fastify\/static|fastify-static)\z/

    def extract(source : String, path : String) : Array(Hash(String, String))
      mounts = [] of Hash(String, String)
      return mounts unless source.includes?("@fastify/static") || source.includes?("fastify-static")
      TreeSitter.parse_js_family(source, path) do |root|
        bindings = plugin_bindings(root, source)
        TreeSitter.walk(root) do |call|
          next unless TreeSitter.node_type(call) == "call_expression"
          next unless chain_method_name(call, source) == "register"
          args = arguments(call)
          next unless args.size == 2
          plugin = args[0]
          next unless package_call?(plugin, source) ||
                      (TreeSitter.node_type(plugin) == "identifier" && bindings.includes?(TreeSitter.node_text(plugin, source)))
          if mount = static_options(args[1], source)
            mounts << mount
          end
        end
      end
      mounts
    end

    private def arguments(call : Node) : Array(Node)
      args = [] of Node
      if list = arguments_node(call)
        TreeSitter.each_named_arg(list) { |arg| args << TreeSitter.unwrap_expression(arg) }
      end
      args
    end

    private def literal(node : Node, source : String) : String?
      case TreeSitter.node_type(node)
      when "string"
      when "template_string"
        TreeSitter.each_named_child(node) { |child| return if TreeSitter.node_type(child) == "template_substitution" }
      else
        return
      end
      decode_string(node, source)
    end

    private def package_call?(node : Node, source : String) : Bool
      return false unless TreeSitter.node_type(node) == "call_expression"
      fn = TreeSitter.field(node, "function") || return false
      return false unless TreeSitter.node_text(fn, source).in?("require", "import")
      args = arguments(node)
      args.size == 1 && !!literal(args.first, source).try(&.matches?(PACKAGE))
    end

    private def plugin_bindings(root : Node, source : String) : Set(String)
      names = Set(String).new
      TreeSitter.each_named_child(root) do |statement|
        case TreeSitter.node_type(statement)
        when "import_statement"
          package = TreeSitter.field(statement, "source") || next
          next unless literal(package, source).try(&.matches?(PACKAGE))
          next if TreeSitter.node_text(statement, source).matches?(/\Aimport\s+type\b/)
          TreeSitter.each_named_child(statement) do |clause|
            next unless TreeSitter.node_type(clause) == "import_clause"
            TreeSitter.each_named_child(clause) do |child|
              case TreeSitter.node_type(child)
              when "identifier"
                names << TreeSitter.node_text(child, source)
              when "named_imports"
                TreeSitter.each_named_arg(child) do |specifier|
                  next if TreeSitter.node_text(specifier, source).matches?(/\Atype\s/)
                  imported = TreeSitter.field(specifier, "name") || next
                  next unless TreeSitter.node_text(imported, source).in?("default", "fastifyStatic")
                  names << TreeSitter.node_text(TreeSitter.field(specifier, "alias") || imported, source)
                end
              end
            end
          end
        when "lexical_declaration", "variable_declaration"
          TreeSitter.each_named_child(statement) do |decl|
            name = TreeSitter.field(decl, "name") || next
            value = TreeSitter.field(decl, "value") || next
            next unless TreeSitter.node_type(name) == "identifier" && package_call?(value, source)
            names << TreeSitter.node_text(name, source)
          end
        end
      end
      names
    end

    private def static_options(node : Node, source : String) : Hash(String, String)?
      return unless TreeSitter.node_type(node) == "object"
      root = nil
      prefix = "/"
      TreeSitter.each_named_arg(node) do |property|
        # A spread or computed key could override the path or disable serving.
        if TreeSitter.node_type(property) == "shorthand_property_identifier"
          return if TreeSitter.node_text(property, source).in?("root", "prefix", "serve")
          next
        end
        return unless TreeSitter.node_type(property).in?("pair", "method_definition")
        key = TreeSitter.field(property, "key") || TreeSitter.field(property, "name") || return
        return if TreeSitter.node_type(key) == "computed_property_name"
        name = literal(key, source) || TreeSitter.node_text(key, source)
        next unless name.in?("root", "prefix", "serve")
        value = TreeSitter.unwrap_expression(TreeSitter.field(property, "value") || return)
        case name
        when "root"   then root = directory(value, source)
        when "prefix" then prefix = literal(value, source)
        when "serve"  then return unless TreeSitter.node_type(value) == "true"
        end
      end
      return unless root && prefix
      return if root.empty?
      {"static_path" => prefix, "file_path" => root}
    end

    private def directory(node : Node, source : String) : String?
      if text = literal(node, source)
        return text
      end
      return unless TreeSitter.node_type(node) == "call_expression"
      fn = TreeSitter.field(node, "function") || return
      return unless TreeSitter.node_text(fn, source).matches?(/\A(?:path\s*\.\s*)?(?:join|resolve)\z/)
      args = arguments(node)
      return unless args.size >= 2 && TreeSitter.node_text(args.first, source) == "__dirname"
      parts = args.skip(1).map { |arg| literal(arg, source) || return }
      File.join(parts)
    end
  end
end
