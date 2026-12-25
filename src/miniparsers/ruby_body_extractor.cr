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

    @@cache = Hash({UInt64, String}, Array(Parameter)).new
    @@cache_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@cache_mutex.synchronize { @@cache.clear }
    end

    def self.extract(source : String, request : String = "request") : Array(Parameter)
      return [] of Parameter unless source.includes?("parse")
      key = {ExtractionResultCache.source_fingerprint(source), request}
      if cached = @@cache_mutex.synchronize { @@cache[key]? }
        return cached.dup
      end
      result = new(request).extract(source)
      @@cache_mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, result) }.dup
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
        RubyParameterBindings.names(parameters, source).each do |name|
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
      when "element_reference"
        return if RubySourceIndex.write_only?(node)
        object = TS.field(node, "object") || return
        key = nil.as(Node?)
        TS.each_named_arg(node) { |child| key ||= child unless child.id == object.id }
        if key && (type = binding(object, source)) && type != "raw"
          add_parameter(key, type, source, result)
        end
      when "call"
        method = AST.field_text(node, "method", source)
        return unless RubyRequestExtractor::ACCESSORS.includes?(method)
        object = TS.field(node, "receiver") || return
        type = binding(object, source)
        return unless type && type != "raw"
        RubyRequestExtractor.each_accessor_key(node, method) { |key| add_parameter(key, type, source, result) }
      end
    end

    private def add_parameter(key : Node, type : String, source : String, result : Array(Parameter))
      name = RubySourceIndex.literal(key, source)
      result << Parameter.new(name, type) if name && !name.empty?
    end

    private def binding(node : Node, source : String) : String?
      case TS.node_type(node)
      when "parenthesized_statements"
        RubySourceIndex.wrapped_expression(node).try { |inner| binding(inner, source) }
      when "identifier"
        @bindings[TS.node_text(node, source)]?
      when "call"
        method = AST.field_text(node, "method", source)
        return unless method.in?("body", "read", "to_s", "parse", "parse!", "parse_query")
        receiver = TS.field(node, "receiver").try { |part| RubySourceIndex.receiver_name(part, source) }.to_s
        return "raw" if method == "body" && receiver == @request && !@request_shadowed
        if method.in?("read", "to_s") && (object = TS.field(node, "receiver"))
          return "raw" if binding(object, source) == "raw"
        end
        format = if method == "parse_query" && receiver.lchop("::").in?("Rack::Utils", "WEBrick::HTTPUtils")
                   "form"
                 elsif method.in?("parse", "parse!") && receiver.lchop("::").in?("JSON", "json")
                   "json"
                 end
        return unless format
        arg = AST.arguments(node).first? || return
        return unless binding(arg, source) == "raw"
        format
      end
    end
  end
end
