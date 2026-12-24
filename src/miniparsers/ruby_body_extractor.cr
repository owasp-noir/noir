require "./ruby_request_extractor"

module Noir
  # Track body values inside one handler. Visit assignments after their RHS
  # so data = data[:key] reads the old binding before invalidating it.
  class RubyBodyExtractor
    alias TS = TreeSitter
    alias AST = EntryPointSyntax
    alias Node = LibTreeSitter::TSNode
    alias Parameter = RubyRequestExtractor::Parameter

    @bindings = {} of String => String

    def self.extract(source : String, request : String = "request") : Array(Parameter)
      return [] of Parameter unless source.includes?("parse")
      new(request).extract(source)
    end

    def initialize(@request : String)
    end

    def extract(source : String) : Array(Parameter)
      result = [] of Parameter
      TS.parse_ruby(source) { |root| visit(root, source, result) }
      result.uniq
    end

    private def visit(node : Node, source : String, result : Array(Parameter))
      kind = TS.node_type(node)
      return if kind.in?("method", "singleton_method", "class", "module")
      TS.each_named_child(node) { |child| visit(child, source, result) }
      case kind
      when "assignment", "operator_assignment"
        lhs = TS.field(node, "left") || return
        return unless TS.node_type(lhs) == "identifier"
        name = TS.node_text(lhs, source)
        return if AST.field_text(node, "operator", source) == "||=" && @bindings.has_key?(name)
        rhs = TS.field(node, "right") || return
        if type = binding(rhs, source)
          @bindings[name] = type
        else
          @bindings.delete(name)
        end
      when "element_reference", "call"
        if kind == "element_reference"
          object = TS.field(node, "object") || return
          key = nil.as(Node?)
          TS.each_named_arg(node) { |child| key ||= child unless child.id == object.id }
        else
          return unless AST.field_text(node, "method", source).in?("fetch", "dig")
          object = TS.field(node, "receiver") || return
          key = AST.arguments(node).first?
        end
        return unless key
        type = binding(object, source)
        return unless type && type != "raw"
        name = RubySourceIndex.literal(key, source)
        result << Parameter.new(name, type) if name && !name.empty?
      end
    end

    private def binding(node : Node, source : String) : String?
      case TS.node_type(node)
      when "identifier"
        @bindings[TS.node_text(node, source)]?
      when "call"
        method = AST.field_text(node, "method", source)
        receiver = TS.field(node, "receiver").try { |part| RubySourceIndex.receiver_name(part, source) }.to_s
        return "raw" if method == "body" && receiver == @request
        return "raw" if method.in?("read", "to_s") && receiver == "#{@request}.body"
        return unless method.in?("parse", "parse!", "parse_query")
        arg = AST.arguments(node).first? || return
        return unless binding(arg, source) == "raw"
        return "form" if method == "parse_query"
        "json" if receiver.lchop("::").in?("JSON", "json")
      end
    end
  end
end
