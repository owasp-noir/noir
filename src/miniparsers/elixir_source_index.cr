require "../ext/tree_sitter/tree_sitter"
require "./extraction_result_cache"

module Noir
  # The Elixir grammar represents definitions, aliases and DSL declarations
  # as calls. Keep the lexical owner of a do-block separate from ordinary
  # argument nesting, including the keyword form `scope ..., do: ...`.
  class ElixirSourceIndex
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode

    record ListItem, name : String, options : Hash(String, String)? = nil, args : Array(String)? = nil
    record Argument, text : String, kind : String, literal : String?, keys : Array(String),
      items : Array(ListItem)? = nil do
      # Only direct atoms count. Comments, calls and nested lists can all
      # contain atom-looking text that is unrelated to the option.
      def atoms : Array(String)
        return [text.lchop(':')] if kind == "atom"
        items.try(&.compact_map { |item| item.name.lchop(':') if !item.args && !item.options && item.name.starts_with?(':') }) || [] of String
      end
    end

    record Read, target : String, key : String, row : Int32, owner : Int32?
    record Binding, name : String, value : String, row : Int32, owner : Int32?
    record Call, id : Int32, target : String, args : Array(Argument), options : Hash(String, Argument),
      row : Int32, end_row : Int32, owner : Int32?, nested : Bool, block : Bool, inline : Bool, body : String, body_row : Int32,
      pipe_input : String? = nil do
      def first_input : String?
        pipe_input || value(0)
      end

      def arity : Int32
        args.size + (pipe_input ? 1 : 0) + (options.empty? && !inline ? 0 : 1)
      end

      def name : String
        target.rpartition('.').last
      end

      def value(index : Int32) : String?
        args[index]?.try(&.text)
      end

      def literal(index : Int32) : String?
        args[index]?.try(&.literal)
      end

      def definition_name : String?
        value(0).try(&.match(/\A([a-z_]\w*[!?]?)/)).try(&.[1])
      end

      # A single normalized call head for DSL-specific value interpreters.
      def header : String
        parts = args.map(&.text)
        options.each { |key, value| parts << "#{key}: #{value.text}" }
        line = parts.empty? ? target : "#{target} #{parts.join(", ")}"
        block ? "#{line} do" : line
      end
    end

    getter calls = [] of Call
    getter reads = [] of Read
    getter bindings = [] of Binding
    getter children = {} of Int32 => Array(Call)

    # Calls and reads are appended in preorder. Record the spans after
    # visiting the arguments so the body excludes guards and DSL options,
    # even for multiple inline blocks on the same line.
    private record Body, calls : Range(Int32, Int32), reads : Range(Int32, Int32)
    @bodies = {} of Int32 => Body

    # A quote nested inside a handler produces syntax, not a request read.
    # Stop at the requested body so a macro's own quoted routes still work.
    private def quoted?(owner : Int32?, body : Int32) : Bool
      while owner && owner != body
        enclosing = @calls[owner]
        return true if enclosing.target == "quote"
        owner = enclosing.owner
      end
      false
    end

    def each_body_call(call : Call, & : Call ->) : Nil
      body = @bodies[call.id]? || return
      body.calls.each do |i|
        item = @calls[i]
        yield item unless quoted?(item.owner, call.id)
      end
    end

    def each_body_read(call : Call, & : Read ->) : Nil
      body = @bodies[call.id]? || return
      body.reads.each do |i|
        item = @reads[i]
        yield item unless quoted?(item.owner, call.id)
      end
    end

    @@cache = Hash(UInt64, ElixirSourceIndex).new
    @@mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@mutex.synchronize { @@cache.clear }
    end

    def self.parse(source : String) : ElixirSourceIndex
      key = ExtractionResultCache.source_fingerprint(source)
      ExtractionResultCache.fetch(@@cache, key, @@mutex) { new(source) }
    end

    def initialize(source : String)
      TS.parse_elixir(source) { |root| visit(root, source, nil, false) }
    end

    def owner(call : Call, names : Array(String)) : Call?
      current = call.owner
      while current
        enclosing = calls[current]
        return enclosing if names.includes?(enclosing.target)
        current = enclosing.owner
      end
    end

    # The head of a def or defmacro is the first nested call. Guards
    # and default arguments follow it in preorder.
    def head(call : Call) : Call?
      first = calls[call.id + 1]? || return
      first if first.nested && first.target == call.definition_name
    end

    private def visit(node : Node, source : String, owner : Int32?, nested : Bool, pipe_input : String? = nil) : Nil
      kind = TS.elixir_node_type(node)
      case kind
      when "comment"
        return
      when "string", "charlist", "sigil"
        # Interpolations are executable expressions, including inside ~s.
        # The grammar leaves raw sigils and literal example text opaque.
        TS.each_named_child(node) do |child|
          visit(child, source, owner, true) if TS.node_type?(child, "interpolation")
        end
        return
      when "call"
        visit_call(node, source, owner, nested, pipe_input)
        return
      when "access_call"
        if (target = TS.field(node, "target")) && (key = TS.field(node, "key")) && (name = literal(key, source))
          @reads << Read.new(TS.node_text(target, source), name, TS.node_start_row(node), owner)
        end
      when "binary_operator"
        if (op = TS.field(node, "operator")) && (left = TS.field(node, "left")) && (right = TS.field(node, "right"))
          case TS.node_text(op, source)
          when "="
            @bindings << Binding.new(TS.node_text(left, source), TS.node_text(right, source), TS.node_start_row(node), owner)
          when "|>"
            # A pipe supplies the first argument to the immediate RHS only.
            # Don't copy the growing left subtree of a long pipeline.
            input = TS.elixir_node_type(left).in?("identifier", "call") ? TS.node_text(left, source) : ""
            TS.each_named_arg(node) do |child|
              visit(child, source, owner, true, child.id == right.id ? input : nil)
            end
            return
          end
        end
      when "unary_operator"
        if (operand = TS.field(node, "operand")) && TS.node_text(node, source).starts_with?('@')
          @bindings << Binding.new("@", TS.node_text(operand, source), TS.node_start_row(node), owner)
          nested = true
        end
      end
      TS.each_named_child(node) do |child|
        if kind.in?("source", "do_block") && TS.elixir_node_type(child) == "identifier"
          # A bare identifier in statement position can invoke a zero-arity macro.
          row = TS.node_start_row(child)
          @calls << Call.new(@calls.size, TS.node_text(child, source), [] of Argument, {} of String => Argument,
            row, row, owner, nested, false, false, "", row)
        else
          visit(child, source, owner, nested)
        end
      end
    end

    private def visit_call(node : Node, source : String, owner : Int32?, nested : Bool, pipe_input : String? = nil) : Nil
      target = TS.field(node, "target") || return
      args = [] of Argument
      options = {} of String => Argument
      inner = [] of Node
      block = nil.as(Node?)
      inline = false
      TS.each_named_child(node) do |child|
        case TS.elixir_node_type(child)
        when "do_block"
          block = child
        when "arguments"
          TS.each_named_child(child) do |arg|
            next if TS.elixir_node_type(arg) == "comment"
            if TS.elixir_node_type(arg) == "keywords"
              TS.each_named_child(arg) do |pair|
                key = keyword(pair, source) || next
                value = TS.field(pair, "value") || next
                if key == "do"
                  block = value
                  inline = true
                else
                  options[key] = argument(value, source, list_option: true)
                  inner << value
                end
              end
            else
              args << argument(arg, source)
              inner << arg
            end
          end
        end
      end
      row = TS.node_start_row(node)
      body = block.try { |part| TS.node_text(part, source) } || ""
      body_row = block.try { |part| TS.node_start_row(part) } || row
      call = Call.new(@calls.size, TS.node_text(target, source), args, options, row, TS.node_end_row(node),
        owner, nested, !block.nil?, inline, body, body_row, pipe_input)
      @calls << call
      (@children[owner] ||= [] of Call) << call if owner && !nested
      inner.each { |arg| visit(arg, source, owner, true) }
      if part = block
        first_call = @calls.size
        first_read = @reads.size
        visit(part, source, call.id, false)
        @bodies[call.id] = Body.new(first_call...@calls.size, first_read...@reads.size)
      end
    end

    private def keyword(pair : Node, source : String) : String?
      key = TS.field(pair, "key") || return
      TS.node_text(key, source).strip.rchop(':')
    end

    # Keep the immediate entries of list-valued DSL options. Nested
    # calls and keys inside descriptions or schemas do not declare entries.
    private def argument(node : Node, source : String, list_option : Bool = false) : Argument
      keys = [] of String
      if TS.elixir_node_type(node) == "list"
        entries = [] of ListItem if list_option
        TS.each_named_arg(node) do |item|
          case TS.elixir_node_type(item)
          when "keywords"
            TS.each_named_arg(item) do |pair|
              key = keyword(pair, source) || next
              keys << key
              next unless entries && (value = TS.field(pair, "value")) && TS.elixir_node_type(value) == "list"
              opts = {} of String => String
              TS.each_named_arg(value) do |group|
                next unless TS.elixir_node_type(group) == "keywords"
                TS.each_named_arg(group) do |option|
                  name = keyword(option, source) || next
                  atom = TS.field(option, "value") || next
                  opts[name] = TS.node_text(atom, source) if TS.elixir_node_type(atom) == "atom"
                end
              end
              entries << ListItem.new(key, options: opts)
            end
          when "atom"
            entries << ListItem.new(TS.node_text(item, source)) if entries
          when "call"
            next unless entries && (target = TS.field(item, "target"))
            args = [] of String
            TS.each_named_arg(item) do |part|
              next unless TS.elixir_node_type(part) == "arguments"
              TS.each_named_arg(part) { |arg| args << TS.node_text(arg, source) }
            end
            entries << ListItem.new(TS.node_text(target, source), args: args)
          end
        end
      end
      Argument.new(TS.node_text(node, source), TS.elixir_node_type(node), literal(node, source), keys, entries)
    end

    private def literal(node : Node, source : String) : String?
      if TS.elixir_node_type(node) == "sigil"
        sigil = TS.node_text(node, source)
        return unless sigil.size >= 4 && (sigil.starts_with?("~s") || sigil.starts_with?("~S"))
        return if sigil.starts_with?("~s") && sigil.includes?(%q(#{))
        delimiter = sigil[2]
        closing = case delimiter
                  when '(' then ')'
                  when '[' then ']'
                  when '{' then '}'
                  when '<' then '>'
                  else          delimiter
                  end
        return unless sigil.ends_with?(closing)
        return if sigil[2, 3] == delimiter.to_s * 3
        return sigil[3...-1]
      end
      return unless TS.elixir_node_type(node).in?("string", "charlist")
      value = TS.node_text(node, source)
      return if value.size < 2 || value.includes?(%q(#{)) || value.starts_with?("\"\"\"")
      value[1...-1]
    end
  end
end
