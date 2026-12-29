require "./js_route_imports"
require "./js_serverless_function_extractor"
require "../utils/top_level_split"

module Noir
  class Meteor
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode
    alias Handler = JSServerlessFunctionExtractor::Handler
    record Route, path : String, verb : String, handler : Handler do
      def arguments
        TopLevelSplit.split(handler.params, ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).compact_map do |arg|
          arg.match(/\A(?:\.\.\.)?([A-Za-z_$][\w$]*)\s*(?:[?:=]|\z)/).try(&.[1])
        end
      end
    end

    @meteor = Set{"Meteor"}
    @webapp = Set{"WebApp"}
    @routes = [] of Route

    def initialize(@source : String)
      JSRouteImports.each(JSRouteExtractor.strip_js_comments(@source)) do |name, package, member|
        @meteor.delete(name)
        @webapp.delete(name)
        @meteor << name if package == "meteor/meteor" && member == "Meteor"
        @webapp << name if package == "meteor/webapp" && member == "WebApp"
      end
    end

    def extract(path : String, callees : Bool = false) : Array(Route)
      JSHandlerTable.with_module_bindings(@source, path, callees) do |root, bindings|
        @meteor.delete("Meteor") if bindings.local_binding?("Meteor")
        @webapp.delete("WebApp") if bindings.local_binding?("WebApp")
        visit(root, bindings)
      end
      @routes
    end

    # Restrict registrations to module statements, server guards and startup
    # callbacks. In particular, do not descend into client simulation stubs.
    private def visit(node : Node, bindings) : Nil
      case TS.node_type(node)
      when "program", "statement_block", "expression_statement", "else_clause"
        TS.each_named_arg(node) { |child| visit(child, bindings) }
      when "if_statement"
        condition = TS.field(node, "condition") || return
        test = TS.node_text(condition, @source).gsub(/\s+/, "")
        if @meteor.any? { |name| test.in?("(#{name}.isServer)", "(!#{name}.isClient)") }
          TS.field(node, "consequence").try { |body| visit(body, bindings) }
        elsif @meteor.any? { |name| test.in?("(#{name}.isClient)", "(!#{name}.isServer)") }
          TS.field(node, "alternative").try { |body| visit(body, bindings) }
        end
      when "call_expression"
        fn = TS.field(node, "function") || return
        parts = TS.node_text(fn, @source).gsub(/\s+/, "").split('.')
        args = TS.field(node, "arguments") || return
        first = TS.first_named_arg(args) || return
        if parts.size == 2 && @meteor.includes?(parts[0])
          case parts[1]
          when "startup"
            TS.field(first, "body").try { |body| visit(body, bindings) }
          when "methods"
            methods(bindings.resolve_value(first), bindings)
          when "publish"
            name = bindings.literal(first) || return
            handler = arguments(args)[1]? || return
            add("ws://meteor/publication/#{name}", "SEND", handler, node, bindings)
          end
        elsif parts.size == 3 && @webapp.includes?(parts[0]) && parts[1].in?("handlers", "connectHandlers", "rawConnectHandlers")
          url = bindings.literal(first) || return
          return unless url.starts_with?('/')
          verb = parts.last.upcase
          verb = "ANY" if verb.in?("ALL", "USE")
          return unless verb == "ANY" || JSHandlerTable::KNOWN_METHODS.includes?(verb)
          values = arguments(args)
          add(url, verb, values.last, node, bindings) if values.size >= 2
        end
      end
    end

    private def arguments(args)
      values = [] of Node
      TS.each_named_arg(args) { |arg| values << arg }
      values
    end

    private def methods(object, bindings)
      return unless TS.node_type(object) == "object"
      TS.each_named_arg(object) do |member|
        case TS.node_type(member)
        when "method_definition", "pair"
          key = TS.field(member, "name") || TS.field(member, "key") || next
          value = TS.field(member, "value") || member
        when "shorthand_property_identifier"
          key = value = member
        else
          next
        end
        name = case TS.node_type(key)
               when "property_identifier", "shorthand_property_identifier"
                 TS.node_text(key, @source)
               when "string"
                 bindings.literal(key)
               when "computed_property_name"
                 TS.first_named_arg(key).try { |expr| bindings.literal(expr) }
               end
        next if !name || name.empty?
        add("ws://meteor/method/#{name}", "SEND", value, member, bindings)
      end
    end

    private def add(path, verb, value, declaration, bindings)
      line = TS.node_start_row(declaration) + 1
      fn = bindings.handler(value, line) || return
      @routes << Route.new(path, verb, JSServerlessFunctionExtractor.handler(path, fn, line))
    end
  end
end
