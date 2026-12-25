require "./ruby_body_extractor"

module Noir
  class RailsControllerSyntax
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode
    alias Parameter = RubyRequestExtractor::Parameter
    alias Helper = Tuple(String, String?)

    record FieldGuard, primary : String? = nil, only_action : String? = nil

    class Action
      getter name : String
      getter line : Int32
      getter fields = [] of String
      getter guards = {} of String => FieldGuard
      getter containers = Set(String).new
      getter parameters = [] of Parameter
      getter policies = [] of String
      getter helpers = [] of Helper
      property? devise = false

      def initialize(@name, @line)
      end
    end

    record Controller, actions : Array(Action), json : Bool
    @definitions = {} of String => Node
    @locals = {} of String => Array(Node)
    @aliases = {} of String => String
    @roots = Set(String).new
    @json = false

    # Syntax nodes live only inside the tree callback. Public results contain
    # owned strings, line numbers and parameter records.
    def self.extract(source : String, wrappers : Set(String) = Set(String).new) : Controller
      result = Controller.new([] of Action, false)
      TS.parse_ruby(source) do |root|
        result = new(source, wrappers).controller(root)
      end
      result
    end

    def self.policy(source : String, action : String) : Array(String)
      result = [] of String
      TS.parse_ruby(source) do |root|
        parser = new(source, Set(String).new)
        parser.definitions(root)
        result = parser.list("permitted_attributes_for_#{action}", 0)
        result = parser.list("permitted_attributes", 0) if result.empty?
      end
      result
    end

    def initialize(@source : String, @wrappers : Set(String))
    end

    def controller(root : Node) : Controller
      definitions(root)
      actions = [] of Action
      @definitions.each do |name, node|
        next unless TS.node_type(node) == "method"
        @locals.clear
        @aliases.clear
        if TS.field(node, "parameters").try { |params| text(params).includes?("action_name") }
          @locals["action_name"] = [] of Node
        end
        action = Action.new(name, TS.node_start_row(node) + 1)
        if body = TS.field(node, "body")
          visit(body, action)
          action.parameters.concat(RubyBodyExtractor.extract(text(body)))
        end
        actions << action
      end
      actions.each { |action| action.containers.each { |key| action.fields << key unless @roots.includes?(key) } }
      Controller.new(actions, @json)
    end

    def definitions(node : Node, in_class : Bool = false) : Nil
      case TS.node_type(node)
      when "class", "module"
        return if in_class
        TS.field(node, "body").try { |body| definitions(body, TS.node_type(node) == "class") }
      when "method", "singleton_method"
        @definitions[AST.field_text(node, "name", @source)] = node
      when "assignment"
        left = TS.field(node, "left") || return
        right = TS.field(node, "right") || return
        @definitions[text(left)] = right if TS.node_type(left) == "constant"
      else
        TS.each_named_child(node) { |child| definitions(child, in_class) }
      end
    end

    private def text(node : Node) : String
      TS.node_text(node, @source)
    end

    private def children(node : Node) : Array(Node)
      nodes = [] of Node
      TS.each_named_arg(node) { |child| nodes << child }
      nodes
    end

    private def literal(node : Node?) : String?
      node.try { |item| RubySourceIndex.literal(item, @source) }
    end

    private def method_name(node : Node) : String
      AST.field_text(node, "method", @source)
    end

    private def receiver(node : Node) : Node?
      TS.field(node, TS.node_type(node) == "call" ? "receiver" : "object")
    end

    private def visit(node : Node, action : Action) : Nil
      kind = TS.node_type(node)
      return if kind.in?("method", "singleton_method", "class", "module")
      start = action.fields.size
      TS.each_named_child(node) { |child| visit(child, action) }
      case kind
      when "assignment", "operator_assignment", "binary"
        left = TS.field(node, "left") || return
        right = TS.field(node, "right") || return
        if kind == "binary" && start < action.fields.size && (required = required_action(node))
          action.fields[start..].each do |key|
            action.guards[key] = FieldGuard.new(action.guards[key]?.try(&.primary), required)
          end
        end
        return unless TS.node_type(left) == "identifier"
        name = text(left)
        if kind == "assignment"
          @locals[name] = [right]
          @aliases.delete(name)
          if alias_candidate?(right) && (key = param_key(right))
            @aliases[name] = key
            action.containers << key
          end
        elsif AST.field_text(node, "operator", @source).in?("<<", "+=")
          @locals[name]?.try(&.<<(right))
        end
      when "super"
        action.devise = true
      when "identifier"
        parent = TS.parent(node) || return
        return if TS.node_type(parent).in?("method_parameters", "block_parameters")
        return if TS.field(parent, "method").try(&.id) == node.id || TS.field(parent, "left").try(&.id) == node.id
        helper(node, text(node), action)
      when "call", "element_reference"
        object = receiver(node)
        name = kind == "call" ? method_name(node) : "[]"
        args = kind == "call" ? AST.arguments(node) : children(node).skip(1).to_a
        owner = object.try { |part| RubySourceIndex.receiver_name(part, @source) }.to_s
        if kind == "call"
          helper(node, name, action) if owner.empty? || owner == "self"
          if name == "render" && args.any? { |arg| TS.node_type(arg) == "pair" && literal(TS.field(arg, "key")) == "json" }
            @json = true
          end
          if name == "permitted_attributes" && owner.empty? && (record = args.first?) && TS.node_type(record).in?("instance_variable", "constant", "scope_resolution")
            action.policies << text(record)
          end
          if name.in?("push", "append", "concat")
            @locals[owner]?.try(&.concat(args))
          end
          action.devise = true if owner == "warden" && name.starts_with?("authenticate")
        end

        if name.in?("permit", "expect") && (owner.empty? || (object && params?(object)))
          args.each { |arg| action.fields.concat(list_values(arg, 0, name == "expect")) }
          if object && (key = param_key(object))
            @roots << key
          end
          return
        end
        return unless name.in?("[]", "fetch", "require", "dig")
        key = literal(name == "dig" ? args.last? : args.first?) || return
        return if key.empty?
        case owner
        when "request.headers", "request.env"
          return if key == "HTTP_VERSION" || (owner == "request.env" && !key.starts_with?("HTTP_"))
          if key.starts_with?("HTTP_") || key.in?("CONTENT_TYPE", "CONTENT_LENGTH")
            key = key.lchop("HTTP_").split('_').join('-', &.capitalize)
          end
          action.parameters << Parameter.new(key, "header")
        when "cookies", "cookies.signed", "cookies.encrypted"
          action.parameters << Parameter.new(key, "cookie")
        else
          return if key.in?("controller", "action") || !object || !params?(object)
          @aliases[owner]?.try { |root| @roots << root }
          parent = TS.parent(node)
          if parent && TS.node_type(parent) == "assignment" && TS.field(parent, "right").try(&.id) == node.id &&
             TS.field(parent, "left").try { |lhs| TS.node_type(lhs) } == "identifier" && alias_candidate?(node)
            return
          end
          if parent && receiver(parent).try(&.id) == node.id
            return if TS.node_type(parent) == "element_reference" || method_name(parent).in?("require", "fetch", "dig", "permit", "expect")
            if container?(parent)
              action.containers << key
              return
            end
          end
          if owner == "params" && kind == "element_reference" && (primary = fallback_primary(node, parent))
            action.guards[key] = FieldGuard.new(primary)
          end
          action.fields << key
        end
      end
    end

    # `action_name == "index" && ...` guards every subsequent operand
    # of this conjunction. An OR, a dynamic name or a local proves nothing.
    private def required_action(node : Node) : String?
      return if @locals.has_key?("action_name") || AST.field_text(node, "operator", @source) != "&&"
      # The outermost && already covers the prefix of a longer chain.
      if (parent = TS.parent(node)) && TS.node_type(parent) == "binary" && AST.field_text(parent, "operator", @source) == "&&"
        return if TS.field(parent, "left").try(&.id) == node.id
      end
      test = TS.field(node, "left") || return
      while TS.node_type(test) == "binary" && AST.field_text(test, "operator", @source) == "&&"
        test = TS.field(test, "left") || return
      end
      return unless TS.node_type(test) == "binary" && AST.field_text(test, "operator", @source) == "=="
      return unless AST.field_text(test, "left", @source) == "action_name"
      value = TS.field(test, "right") || return
      literal(value) if TS.node_type(value) == "string"
    end

    # In `params[:id] || params[:other_id]`, the right key is read only
    # when the path does not already supply the left key.
    private def fallback_primary(node : Node, parent : Node?) : String?
      return unless parent && TS.node_type(parent) == "binary" && AST.field_text(parent, "operator", @source) == "||"
      return unless TS.field(parent, "right").try(&.id) == node.id
      left = TS.field(parent, "left") || return
      return unless TS.node_type(left) == "element_reference" && receiver(left).try { |obj| text(obj) } == "params"
      param_key(left)
    end

    private def container?(node : Node) : Bool
      name = method_name(node)
      return true if name.in?("key?", "has_key?", "keys", "each", "to_unsafe_h", "to_h", "slice", "except")
      name.in?("is_a?", "kind_of?", "instance_of?") && AST.arguments(node).any? { |arg| text(arg).in?("Hash", "ActionController::Parameters", "Array") }
    end

    private def helper(node : Node, name : String, action : Action)
      return if name == action.name
      action.devise = true if name.in?("sign_in_params", "sign_up_params", "account_update_params", "resource_params", "super")
      action.parameters << Parameter.new("Accept-Language", "header") if name == "http_accept_language"
      parent = TS.parent(node)
      key = literal(children(parent)[1]?) if parent && TS.node_type(parent) == "element_reference" && receiver(parent).try(&.id) == node.id
      action.helpers << {name, key}
    end

    private def alias_candidate?(node : Node) : Bool
      TS.node_type(node) == "element_reference" || method_name(node) == "require"
    end

    private def param_key(node : Node) : String?
      kind = TS.node_type(node)
      return @aliases[text(node)]? if kind == "identifier"
      return unless kind.in?("call", "element_reference")
      return unless params?(node)
      literal(kind == "call" ? AST.arguments(node).first? : children(node)[1]?)
    end

    private def params?(node : Node) : Bool
      case TS.node_type(node)
      when "identifier"
        text(node) == "params" || @aliases.has_key?(text(node))
      when "call", "element_reference"
        if TS.node_type(node) == "call"
          name = method_name(node)
          return true if @wrappers.includes?(name) && !receiver(node)
          return false unless name.in?("require", "fetch", "dig", "slice", "except")
        end
        receiver(node).try { |object| params?(object) } || false
      else
        false
      end
    end

    def list(name : String, depth : Int32) : Array(String)
      return [] of String if depth > 4
      if items = @locals[name]?
        items.flat_map { |item| list_values(item, depth + 1) }
      elsif value = @definitions[name]?
        list_values(value, depth + 1)
      else
        [] of String
      end
    end

    private def list_values(node : Node, depth : Int32, expect : Bool = false) : Array(String)
      kind = TS.node_type(node)
      case kind
      when "identifier", "constant"
        return list(text(node), depth)
      when "pair"
        if expect && (value = TS.field(node, "value")) && TS.node_type(value) == "array" && TS.first_named_arg(value)
          return list_values(value, depth)
        end
        if key = literal(TS.field(node, "key"))
          return [key]
        end
      when "array", "symbol_array", "string_array", "hash", "splat_argument", "parenthesized_statements"
        return children(node).flat_map { |child| list_values(child, depth) }
      when "method", "singleton_method"
        if body = TS.field(node, "body")
          return list_values(body, depth)
        end
      when "then", "else", "body_statement"
        if last = children(node).last?
          return list_values(last, depth)
        end
      when "conditional", "if", "unless", "case", "when", "elsif"
        return children(node).reject { |child| TS.field(node, "condition").try(&.id) == child.id }.flat_map { |child| list_values(child, depth) }
      when "binary"
        return children(node).flat_map { |child| list_values(child, depth) } if AST.field_text(node, "operator", @source) == "+"
      when "call"
        if method_name(node).in?("freeze", "dup", "uniq", "compact", "flatten") && (object = receiver(node))
          return list_values(object, depth)
        end
      when "simple_symbol", "string", "bare_string", "bare_symbol"
        if value = literal(node)
          return [value]
        end
      end
      [] of String
    end
  end
end
