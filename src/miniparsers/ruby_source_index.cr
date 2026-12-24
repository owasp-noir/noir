require "./entry_point_syntax"
require "./extraction_result_cache"

module Noir
  # Owned syntax records: no TSNode escapes the parse block. All offsets are
  # bytes in the original source, including for files with non-ASCII literals.
  class RubySourceIndex
    alias TS = TreeSitter
    alias AST = EntryPointSyntax

    record Argument, kind : String, text : String, value : String?, elements : Array(Argument) do
      def string_template : String?
        return value if value
        return unless kind == "string" && text.starts_with?('"') && text.ends_with?('"')
        text[1...-1]
      end

      def values : Array(String)
        if value = self.value
          [value]
        elsif kind.in?("array", "string_array", "symbol_array")
          elements.flat_map(&.values)
        else
          [] of String
        end
      end
    end
    record Call, name : String, receiver : String, arguments : Array(Argument),
      line : Int32, start_byte : Int32, end_byte : Int32, body : String?, body_line : Int32,
      ancestors : Array(Int32), owner : String, parameters : Array(String), scope : Int32?, in_method : Bool, has_block : Bool, collection : Argument? do
      def signature : String
        head = receiver.empty? ? name : "#{receiver}.#{name}"
        arguments.empty? ? head : "#{head} #{arguments.join(", ", &.text)}"
      end

      def keyword(name : String) : Argument?
        arguments.each do |arg|
          pairs = arg.kind == "hash" ? arg.elements : [arg]
          pairs.each do |pair|
            next unless pair.kind == "pair" && pair.elements.size == 2
            key = pair.elements.first
            return pair.elements.last if (key.value || key.text.rchop(':')) == name
          end
        end
        nil
      end
    end

    record Method, name : String, line : Int32, body : String, body_line : Int32, visibility : String, parameters : Array(String), start_byte : Int32
    record Type, name : String, superclass : String, line : Int32, methods : Array(Method), scope : Int32
    record Read, receiver : String, arguments : Array(Argument), line : Int32

    record Scope, name : String, superclass : String, nesting : Array(String)

    getter assignments = {} of String => Argument
    getter scopes = [] of Scope
    getter constants = Set(String).new
    getter calls = [] of Call
    getter types = [] of Type
    getter reads = [] of Read

    @@cache = Hash(UInt64, RubySourceIndex).new
    @@mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@mutex.synchronize { @@cache.clear }
    end

    def self.parse(source : String) : RubySourceIndex
      key = ExtractionResultCache.source_fingerprint(source)
      ExtractionResultCache.fetch(@@cache, key, @@mutex) { new(source) }
    end

    def initialize(source : String)
      TS.parse_ruby(source) { |root| collect(root, source, [] of Int32, nil, false) }
    end

    private def collect(node : LibTreeSitter::TSNode, source : String, ancestors : Array(Int32), scope : Int32?, in_method : Bool)
      kind = TS.node_type(node)
      nesting = scope ? @scopes[scope].nesting : [] of String
      owner = nesting.first? || ""
      if kind.in?("class", "module")
        local = AST.field_text(node, "name", source)
        owner = local.starts_with?("::") || owner.empty? ? local.lchop("::") : "#{owner}::#{local}"
        superclass = AST.field_text(node, "superclass", source).lchop('<').strip
        scope = @scopes.size
        @scopes << Scope.new(owner, superclass, [owner] + nesting)
        in_method = false
        if kind == "class"
          superclass = superclass.lchop("::")
          methods = TS.field(node, "body").try { |body| methods_in(body, source) } || [] of Method
          @types << Type.new(owner, superclass, line(node), methods, scope)
        end
      elsif kind.in?("method", "singleton_method")
        in_method = true
      elsif kind == "scope_resolution"
        @constants << TS.node_text(node, source).lchop("::")
      elsif kind == "call"
        args = AST.arguments(node).map { |arg| argument(arg, source) }
        block = TS.field(node, "block")
        body = block.try { |part| TS.field(part, "body") }
        receiver = TS.field(node, "receiver")
        collection = argument(receiver, source) if receiver && TS.node_type(receiver).in?("array", "string_array", "symbol_array", "hash")
        index = @calls.size
        @calls << Call.new(AST.field_text(node, "method", source), TS.field(node, "receiver").try { |part| RubySourceIndex.receiver_name(part, source) }.to_s, args,
          line(node), LibTreeSitter.ts_node_start_byte(node).to_i, LibTreeSitter.ts_node_end_byte(node).to_i,
          body.try { |part| TS.node_text(part, source) }, body.try { |part| line(part) } || line(node), ancestors, owner, parameters(block, source), scope, in_method, !block.nil?, collection)
        ancestors = ancestors + [index]
      elsif kind == "assignment"
        if (right = TS.field(node, "right")) && TS.node_type(right).in?("string", "simple_symbol", "array", "symbol_array", "string_array", "hash")
          @assignments[AST.field_text(node, "left", source)] = argument(right, source)
        end
      elsif kind == "element_reference"
        object = TS.field(node, "object")
        args = [] of Argument
        TS.each_named_child(node) do |child|
          next if object.try(&.id) == child.id || TS.node_type(child) == "comment"
          args << argument(child, source)
        end
        parent = TS.parent(node)
        unless parent && TS.node_type(parent) == "assignment" && TS.field(parent, "left").try(&.id) == node.id
          @reads << Read.new(object.try { |part| RubySourceIndex.receiver_name(part, source) }.to_s, args, line(node))
        end
      end

      TS.each_named_child(node) { |child| collect(child, source, ancestors, scope, in_method) }
    end

    private def parameters(node : LibTreeSitter::TSNode?, source : String) : Array(String)
      names = [] of String
      if node && (params = TS.field(node, "parameters"))
        TS.each_named_child(params) do |child|
          names << TS.node_text(child, source) if TS.node_type(child) == "identifier"
        end
      end
      names
    end

    # Normalize wrapped receiver chains without touching literal contents.
    def self.receiver_name(node : LibTreeSitter::TSNode, source : String) : String
      if TS.node_type(node) == "call" && !TS.field(node, "arguments") && !TS.field(node, "block") && (receiver = TS.field(node, "receiver"))
        return "#{receiver_name(receiver, source)}.#{AST.field_text(node, "method", source)}"
      end
      TS.node_text(node, source)
    end

    def self.literal(node : LibTreeSitter::TSNode, source : String) : String?
      kind = TS.node_type(node)
      text = TS.node_text(node, source)
      value = case kind
              when "string"                                        then AST.quoted(text)
              when "simple_symbol"                                 then text.lchop(':')
              when "bare_symbol", "bare_string", "hash_key_symbol" then text
              end
      if kind == "string"
        TS.each_named_child(node) { |child| value = nil if TS.node_type(child) == "interpolation" }
      end
      value
    end

    private def argument(node : LibTreeSitter::TSNode, source : String) : Argument
      kind = TS.node_type(node)
      text = TS.node_text(node, source)
      value = RubySourceIndex.literal(node, source)
      elements = [] of Argument
      if kind.in?("array", "hash", "pair", "string_array", "symbol_array")
        TS.each_named_child(node) { |child| elements << argument(child, source) unless TS.node_type(child) == "comment" }
      elsif kind == "regex"
        value = String.build do |io|
          TS.each_named_child(node) { |child| io << TS.node_text(child, source) }
        end
      end
      Argument.new(kind, text, value, elements)
    end

    private def methods_in(body : LibTreeSitter::TSNode, source : String) : Array(Method)
      methods = [] of Method
      visibility = "public"
      overrides = {} of String => String
      TS.each_named_child(body) do |item|
        kind = TS.node_type(item)
        if kind == "identifier" && TS.node_text(item, source).in?("private", "protected", "public")
          visibility = TS.node_text(item, source)
        elsif kind == "method"
          methods << method(item, source, visibility)
        elsif kind == "call"
          name = AST.field_text(item, "method", source)
          next unless AST.field_text(item, "receiver", source).empty? && name.in?("private", "protected", "public")
          args = AST.arguments(item)
          if args.empty?
            visibility = name
          else
            args.each do |arg|
              if TS.node_type(arg) == "method"
                methods << method(arg, source, name)
              elsif TS.node_type(arg) == "simple_symbol"
                overrides[TS.node_text(arg, source).lchop(':')] = name
              end
            end
          end
        end
      end
      methods.map do |decl|
        Method.new(decl.name, decl.line, decl.body, decl.body_line, overrides[decl.name]? || decl.visibility, decl.parameters, decl.start_byte)
      end
    end

    private def method(node : LibTreeSitter::TSNode, source : String, visibility : String) : Method
      body = TS.field(node, "body")
      Method.new(AST.field_text(node, "name", source), line(node),
        body.try { |part| TS.node_text(part, source) }.to_s,
        body.try { |part| line(part) } || line(node), visibility, parameters(node, source), LibTreeSitter.ts_node_start_byte(node).to_i)
    end

    private def line(node : LibTreeSitter::TSNode) : Int32
      LibTreeSitter.ts_node_start_point(node).row.to_i + 1
    end
  end
end
