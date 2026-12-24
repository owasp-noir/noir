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
    @request_shadowed = false

    def self.extract(source : String, request : String = "request") : Array(Parameter)
      return [] of Parameter unless source.includes?("parse")
      new(request).extract(source)
    end

    def initialize(@request : String)
    end

    def extract(source : String) : Array(Parameter)
      @bindings.clear
      @request_shadowed = false
      result = [] of Parameter
      TS.parse_ruby(source) { |root| visit(root, source, result) }
      result.uniq
    end

    private def visit(node : Node, source : String, result : Array(Parameter))
      kind = TS.node_type(node)
      return if kind.in?("method", "singleton_method", "class", "module")
      if kind.in?("block", "do_block", "lambda") && (parameters = TS.field(node, "parameters"))
        # Ruby block parameters hide an outer binding for this block only.
        saved = {} of String => String?
        TS.each_named_child(parameters) do |param|
          next unless TS.node_type(param) == "identifier"
          name = TS.node_text(param, source)
          saved[name] = @bindings.delete(name)
        end
        previous_request_shadowed = @request_shadowed
        @request_shadowed ||= saved.has_key?(@request)
        begin
          TS.each_named_child(node) { |child| visit(child, source, result) }
        ensure
          saved.each do |name, value|
            if value
              @bindings[name] = value
            else
              @bindings.delete(name)
            end
          end
          @request_shadowed = previous_request_shadowed
        end
        return
      end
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
          return if RubySourceIndex.write_only?(node)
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
        return "raw" if method == "body" && receiver == @request && !@request_shadowed
        if method.in?("read", "to_s") && (object = TS.field(node, "receiver"))
          return "raw" if binding(object, source) == "raw"
        end
        return unless method.in?("parse", "parse!", "parse_query")
        arg = AST.arguments(node).first? || return
        return unless binding(arg, source) == "raw"
        return "form" if method == "parse_query" && receiver.lchop("::").in?("Rack::Utils", "WEBrick::HTTPUtils")
        "json" if receiver.lchop("::").in?("JSON", "json")
      end
    end
  end
end
