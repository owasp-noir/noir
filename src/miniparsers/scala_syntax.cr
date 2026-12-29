require "../ext/tree_sitter/tree_sitter"

module Noir
  # Borrowed views. Only use these nodes inside the parse block, where the
  # native tree is alive. Offsets into the original source are UTF-8 bytes.
  struct ScalaSyntax
    alias TS = TreeSitter

    def self.parse(source : String, &)
      TS.parse_scala(source) { |root| yield new(root, source) }
    end

    def initialize(@node : LibTreeSitter::TSNode, @source : String)
    end

    def kind : String
      TS.scala_node_type(@node)
    end

    def text : String
      TS.node_text(@node, @source)
    end

    # Compare a token in place. Materialize strings only for values we keep.
    def text?(expected : String) : Bool
      offset = start
      size = stop - offset
      size == expected.bytesize && @source.to_slice[offset, size] == expected.to_slice
    end

    def row : Int32
      TS.node_start_row(@node)
    end

    def end_row : Int32
      TS.node_end_row(@node)
    end

    def start : Int32
      LibTreeSitter.ts_node_start_byte(@node).to_i
    end

    def stop : Int32
      LibTreeSitter.ts_node_end_byte(@node).to_i
    end

    def field(name : String) : ScalaSyntax?
      TS.field(@node, name).try { |node| ScalaSyntax.new(node, @source) }
    end

    def parent : ScalaSyntax?
      node = LibTreeSitter.ts_node_parent(@node)
      ScalaSyntax.new(node, @source) unless LibTreeSitter.ts_node_is_null(node)
    end

    def ancestor(*kinds : String) : ScalaSyntax?
      current = parent
      while node = current
        return node if kinds.includes?(node.kind)
        current = node.parent
      end
    end

    def binding : String?
      declaration = ancestor("val_definition", "var_definition", "function_definition") || return
      (declaration.field("pattern") || declaration.field("name")).try(&.text)
    end

    def each_child(& : ScalaSyntax ->) : Nil
      TS.each_named_child(@node) do |child|
        next if TS.scala_node_type(child).in?("comment", "block_comment")
        yield ScalaSyntax.new(child, @source)
      end
    end

    def first_child : ScalaSyntax?
      each_child { |child| return child }
      nil
    end

    def unwrapped : ScalaSyntax
      node = self
      while node.kind == "parenthesized_expression"
        node = node.first_child || break
      end
      node
    end

    def children : Array(ScalaSyntax)
      result = [] of ScalaSyntax
      each_child { |child| result << child }
      result
    end

    def each(*kinds : String, &block : ScalaSyntax ->) : Nil
      TS.walk(@node) do |node|
        block.call(ScalaSyntax.new(node, @source)) if kinds.includes?(TS.scala_node_type(node))
      end
    end

    # Visit the scope of an existing binding. A nested lambda may capture
    # it, or hide it with a parameter of its own. The caller supplies the
    # declaring scope, so only descendants can shadow it.
    def each_in_scope(binding : String?, *kinds : String, &block : ScalaSyntax ->) : Nil
      walk_scope(binding) { |node| block.call(node) if kinds.includes?(node.kind) }
    end

    protected def walk_scope(binding : String?, &block : ScalaSyntax ->) : Nil
      block.call(self)
      TS.each_named_child(@node) do |child|
        node = ScalaSyntax.new(child, @source)
        next if binding && node.shadows?(binding)
        node.walk_scope(binding, &block)
      end
    end

    protected def shadows?(binding : String) : Bool
      params = case kind
               when "lambda_expression" then field("parameters")
               when "colon_argument"    then field("lambda_start")
               end
      return false unless params
      return params.text?(binding) if params.kind == "identifier"
      params.each_child { |param| return true if param.field("name").try(&.text?(binding)) }
      false
    end

    def each_call(&block : ScalaSyntax ->) : Nil
      each("call_expression") do |call|
        next if call.parent.try { |parent| parent.field("function").try(&.start) == call.start }
        block.call(call)
      end
    end

    def string_value : String?
      value = case kind
              when "string" then text
              when "interpolated_string_expression"
                return unless text.starts_with?(%(s"))
                text[1..]
              else return
              end
      if value.starts_with?(%("""))
        value[3...-3] if value.size >= 6 && value.ends_with?(%("""))
      elsif value.size >= 2 && value.ends_with?('"')
        value[1...-1]
      end
    end

    # Request keys must be known literals. Interpolated routes use
    # string_value separately to preserve their dynamic segments.
    def literal_key : String?
      return string_value if kind == "string"
      return unless kind == "interpolated_string_expression"
      value = string_value || return
      value unless value.includes?('$')
    end

    def unwrap_pattern : ScalaSyntax
      node = self
      while node.kind == "tuple_pattern"
        parts = node.children
        break unless parts.size == 1
        node = parts.first
      end
      node
    end

    def operator : String?
      field("operator").try(&.text)
    end

    # Strip type applications and curried argument lists. Keep receivers
    # intact so a DSL adapter can distinguish get from collection.get.
    def function : ScalaSyntax
      node = self
      while node.kind.in?("call_expression", "generic_function")
        node = node.field("function") || break
      end
      node
    end

    # Outermost receiver chain, stopping at a surrounding argument list.
    def chain : ScalaSyntax
      node = self
      while outer = node.parent
        break unless outer.kind.in?("call_expression", "generic_function", "field_expression")
        break unless outer.start == start
        node = outer
      end
      node
    end

    def name : String
      fn = function
      (fn.field("field") || fn).text
    end

    # A type argument may itself have nested brackets and commas.
    def type_argument : String?
      field("type_arguments").try(&.text[1...-1].strip)
    end

    def receiver : ScalaSyntax?
      field("value") if kind == "field_expression"
    end

    # Match the whole reference, including an optional explicit this.
    # Do not let a suffix like other.request pass for request.
    def reference?(identifier : String) : Bool
      return text?(identifier) if kind == "identifier"
      return false unless field("field").try(&.text?(identifier))
      receiver.try(&.text?("this")) || false
    end

    # The immediate argument list only. Do not borrow an argument from
    # an earlier call when the current application is a block.
    def first_arg : ScalaSyntax?
      args = field("arguments") || return
      args.first_child if args.kind == "arguments"
    end

    # Walk applications on this receiver in source order. The argument
    # subtrees (callbacks, examples, etc.) are separate expressions.
    def each_chained_call(& : ScalaSyntax ->) : Nil
      node = self
      while outer = node.parent
        unless outer.kind == "parenthesized_expression"
          break unless outer.start == node.start
          break unless outer.kind.in?("call_expression", "generic_function", "field_expression")
          yield outer if outer.kind == "call_expression"
        end
        node = outer
      end
    end

    def args : Array(ScalaSyntax)
      node = self
      while node.kind == "call_expression"
        args = node.field("arguments")
        return args.children if args && args.kind == "arguments"
        node = node.field("function") || break
      end
      [] of ScalaSyntax
    end

    def body : ScalaSyntax?
      args = field("arguments") || return
      return args.children.last? if args.kind == "colon_argument"
      args if args.kind.in?("block", "case_block", "indented_block")
    end

    def lambda_params : Array(String)
      if start = field("arguments").try(&.field("lambda_start"))
        return [start.text] if start.kind == "identifier"
        return start.children.map { |binding| (binding.field("name") || binding).text }
      end
      lambda = body.try(&.children.first?) || return [] of String
      return [] of String unless lambda.kind == "lambda_expression"
      params = lambda.field("parameters") || return [] of String
      return [params.text] if params.kind == "identifier"
      params.children.map { |param| (param.field("name") || param).text }
    end

    # Flatten just the requested operator. Parentheses and other operators
    # still delimit subexpressions in a composed directive.
    def operands(op : String) : Array(ScalaSyntax)
      pending = [self]
      result = [] of ScalaSyntax
      while node = pending.pop?
        if node.kind == "parenthesized_expression" && (inner = node.first_child)
          pending << inner
        elsif node.field("operator").try(&.text?(op)) && (left = node.field("left")) && (right = node.field("right"))
          pending << right << left
        else
          result << node
        end
      end
      result
    end
  end
end
