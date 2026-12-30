require "../ext/tree_sitter/tree_sitter"
require "./extraction_result_cache"

module Noir
  # The Elixir grammar represents definitions, aliases and DSL declarations
  # as calls. Keep the lexical owner of a do-block separate from ordinary
  # argument nesting, including the keyword form `scope ..., do: ...`.
  class ElixirSourceIndex
    alias TS = TreeSitter
    alias Node = LibTreeSitter::TSNode

    {% for name in %w[target key value left right operator] %}
      private FIELD_{{ name.upcase.id }} = TS.field_id(LibTreeSitter.tree_sitter_elixir, {{ name }})
    {% end %}

    record ListItem, name : String, options : Hash(String, String)? = nil, args : Array(String)? = nil

    # A dynamic value alternates decoded text and unevaluated expression
    # source, beginning and ending with text (possibly empty).
    alias StringValue = (String | Array(String))?

    record Argument, text : String, kind : String, string_value : StringValue, list_keys : Array(String)?,
      items : Array(ListItem)? = nil do
      def literal : String?
        string_value.as?(String)
      end

      def interpolate(& : String -> String) : String?
        value = string_value
        return value unless value.is_a?(Array(String))
        String.build do |io|
          value.each_with_index { |part, i| io << (i.odd? ? yield(part) : part) }
        end
      end

      def keys : Array(String)
        list_keys || [] of String
      end

      # Only direct atoms count. Comments, calls and nested lists can all
      # contain atom-looking text that is unrelated to the option.
      def atoms : Array(String)
        return [text.lchop(':')] if kind == "atom"
        items.try(&.compact_map { |item| item.name.lchop(':') if !item.args && !item.options && item.name.starts_with?(':') }) || [] of String
      end
    end

    record Read, target : String, key : String, row : Int32, owner : Int32?

    # Keep immutable source bytes, never tree-sitter nodes. Copying every
    # enclosing block's full text makes long nested files quadratic in space.
    record BodyText, source : String, start : Int32, length : Int32 do
      def self.from(node : Node, source : String) : self
        start = LibTreeSitter.ts_node_start_byte(node).to_i
        new(source, start, LibTreeSitter.ts_node_end_byte(node).to_i - start)
      end

      def text : String
        source.byte_slice(start, length)
      end
    end

    record Call, id : Int32, target : String, args : Array(Argument), options : Hash(String, Argument),
      row : Int32, end_row : Int32, owner : Int32?, nested : Bool, block : Bool, inline : Bool, body_text : BodyText?, body_row : Int32,
      pipe_input : String? = nil do
      def body : String
        body_text.try(&.text) || ""
      end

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

    # Calls and reads are appended in preorder. Record the spans after
    # visiting the arguments so the body excludes guards and DSL options,
    # even for multiple inline blocks on the same line.
    private record Body, calls : Range(Int32, Int32), reads : Range(Int32, Int32)
    @bodies = {} of Int32 => Body

    # Preorder already places direct children in source order. Jump over
    # each child's block rather than storing a second copy of every call.
    def each_child(call : Call, & : Call ->) : Nil
      body = @bodies[call.id]? || return
      i = body.calls.begin
      while i < body.calls.end
        child = @calls[i]
        yield child if !child.nested && child.owner == call.id
        i = @bodies[i]?.try(&.calls.end) || i + 1
      end
    end

    # A quoted example can contain entire modules. Skip its preorder
    # span in one step, including declarations inside those modules.
    def each_unquoted_call(& : Call ->) : Nil
      i = 0
      while i < calls.size
        call = calls[i]
        if call.target == "quote" && (body = @bodies[i]?)
          # Options such as bind_quoted: are evaluated outside the
          # quoted body. Their own nested quotes are still syntax.
          (i + 1...body.calls.begin).each do |j|
            arg = calls[j]
            yield arg unless quoted?(arg.owner, call.owner)
          end
          i = body.calls.end
        else
          yield call
          i += 1
        end
      end
    end

    def self.option_parser?(target : String) : Bool
      target.lchop("Elixir.").in?("OptionParser.parse", "OptionParser.parse!", "OptionParser.parse_head",
        "OptionParser.parse_head!", "OptionParser.next")
    end

    # A quote nested inside a handler produces syntax, not a request read.
    # Stop at the requested body so a macro's own quoted routes still work.
    private def quoted?(owner : Int32?, body : Int32?) : Bool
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
      first if first.nested && first.owner == call.owner && first.target == call.definition_name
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
        if (target = TS.field(node, FIELD_TARGET)) && (key = TS.field(node, FIELD_KEY)) && (name = string_value(key, source).as?(String))
          @reads << Read.new(TS.node_text(target, source), name, TS.node_start_row(node), owner)
        end
      when "binary_operator"
        if (op = TS.field(node, FIELD_OPERATOR)) && TS.node_type?(op, "|>") &&
           (left = TS.field(node, FIELD_LEFT)) && (right = TS.field(node, FIELD_RIGHT))
          # A pipe supplies the first argument to the immediate RHS only.
          # Don't copy the growing left subtree of a long pipeline.
          input = TS.elixir_node_type(left).in?("identifier", "call") ? TS.node_text(left, source) : ""
          TS.each_named_arg(node) do |child|
            visit(child, source, owner, true, child.id == right.id ? input : nil)
          end
          return
        end
      when "unary_operator"
        if source.byte_at?(LibTreeSitter.ts_node_start_byte(node)) == '@'.ord
          # An attribute assignment wraps a call. An attribute read wraps
          # an identifier and must not replace the previous declaration.
          if !nested && owner && calls[owner].target == "defmodule" &&
             (operand = TS.first_named_arg(node)) && TS.node_type?(operand, "call")
            visit_call(operand, source, owner, true, attribute: true)
            return
          end
          nested = true
        end
      end
      TS.each_named_child(node) do |child|
        if kind.in?("source", "do_block") && TS.elixir_node_type(child) == "identifier"
          # A bare identifier in statement position can invoke a zero-arity macro.
          row = TS.node_start_row(child)
          @calls << Call.new(@calls.size, TS.node_text(child, source), [] of Argument, {} of String => Argument,
            row, row, owner, nested, false, false, nil, row)
        else
          visit(child, source, owner, nested)
        end
      end
    end

    private def visit_call(node : Node, source : String, owner : Int32?, nested : Bool, pipe_input : String? = nil, attribute : Bool = false) : Nil
      target = TS.node_text(TS.field(node, FIELD_TARGET) || return, source)
      target = "@#{target}" if attribute
      args = nil
      options = {} of String => Argument
      inner = nil
      block = nil.as(Node?)
      inline = false
      TS.each_named_child(node) do |child|
        case TS.elixir_node_type(child)
        when "do_block"
          block = child
        when "arguments"
          TS.each_named_child(child) do |arg|
            kind = TS.elixir_node_type(arg)
            next if kind == "comment"
            # An explicit options list is the second OptionParser input,
            # or the sole value of a module attribute like @opts [strict: ...].
            if kind == "list"
              position = (args.try(&.size) || 0) + (pipe_input ? 1 : 0)
              unwrap = (attribute && position == 0) || (position == 1 && ElixirSourceIndex.option_parser?(target))
              if unwrap && (group = TS.first_named_arg(arg)) && TS.node_type?(group, "keywords")
                arg = group
                kind = "keywords"
              end
            end
            if kind == "keywords"
              list_items = !attribute && !ElixirSourceIndex.option_parser?(target)
              TS.each_named_child(arg) do |pair|
                key = keyword(pair, source) || next
                value = TS.field(pair, FIELD_VALUE) || next
                if key == "do" && !attribute
                  block = value
                  inline = true
                else
                  option = argument(value, source, list_option: list_items)
                  # Keyword.get/3 reads the first occurrence. Still visit
                  # expressions in later entries, which Elixir evaluates.
                  options[key] = option if list_items || !options.has_key?(key)
                  (inner ||= [] of Node) << value if descend?(value, option)
                end
              end
            else
              item = argument(arg, source)
              args ||= Array(Argument).new(LibTreeSitter.ts_node_named_child_count(child))
              args << item
              (inner ||= [] of Node) << arg if descend?(arg, item)
            end
          end
        end
      end
      row = TS.node_start_row(node)
      body = block.try { |part| BodyText.from(part, source) }
      body_row = block.try { |part| TS.node_start_row(part) } || row
      call = Call.new(@calls.size, target, args || [] of Argument, options, row, TS.node_end_row(node),
        owner, nested, !block.nil?, inline, body, body_row, pipe_input)
      @calls << call
      inner.try &.each { |arg| visit(arg, source, owner, true) }
      if part = block
        first_call = @calls.size
        first_read = @reads.size
        visit(part, source, call.id, false)
        @bodies[call.id] = Body.new(first_call...@calls.size, first_read...@reads.size)
      end
    end

    # Most arguments are leaves or plain literals. Only keep nodes for
    # the second walk when they can actually contain an expression.
    private def descend?(node : Node, arg : Argument) : Bool
      !arg.literal && LibTreeSitter.ts_node_named_child_count(node) > 0
    end

    private def keyword(pair : Node, source : String) : String?
      key = TS.field(pair, FIELD_KEY) || return
      # The grammar includes the colon and trailing whitespace. Slice
      # unquoted names once instead of copying the whole token and trimming.
      if TS.node_type?(key, "keyword")
        start = LibTreeSitter.ts_node_start_byte(key).to_i
        length = LibTreeSitter.ts_node_end_byte(key).to_i - start
        if colon = source.to_slice[start, length].rindex(':'.ord.to_u8)
          return source.byte_slice(start, colon)
        end
      end
      name = TS.node_text(key, source).strip.rchop(':')
      return name unless TS.node_type?(key, "quoted_keyword")
      return if name.bytesize < 2 || TS.node_has_error?(key)
      TS.each_named_child(key) { |child| return if TS.node_type?(child, "interpolation") }
      decode_escapes(name.to_slice[1, name.bytesize - 2])
    end

    # Keep the immediate entries of list-valued DSL options. Nested
    # calls and keys inside descriptions or schemas do not declare entries.
    private def argument(node : Node, source : String, list_option : Bool = false) : Argument
      kind = TS.elixir_node_type(node)
      if kind == "list"
        keys = nil
        entries = [] of ListItem if list_option
        TS.each_named_arg(node) do |item|
          case TS.elixir_node_type(item)
          when "keywords"
            keys ||= Array(String).new(LibTreeSitter.ts_node_named_child_count(item))
            TS.each_named_arg(item) do |pair|
              key = keyword(pair, source) || next
              keys << key
              next unless entries && (value = TS.field(pair, FIELD_VALUE)) && TS.elixir_node_type(value) == "list"
              opts = {} of String => String
              TS.each_named_arg(value) do |group|
                next unless TS.elixir_node_type(group) == "keywords"
                TS.each_named_arg(group) do |option|
                  name = keyword(option, source) || next
                  atom = TS.field(option, FIELD_VALUE) || next
                  opts[name] = TS.node_text(atom, source) if TS.elixir_node_type(atom) == "atom"
                end
              end
              entries << ListItem.new(key, options: opts)
            end
          when "tuple"
            # A keyword list can also spell an entry as {:name, value}.
            next unless TS.named_arg_count(item) == 2 && (key = TS.first_named_arg(item)) && TS.node_type?(key, "atom")
            (keys ||= [] of String) << TS.node_text(key, source).lchop(':')
          when "atom"
            entries << ListItem.new(TS.node_text(item, source)) if entries
          when "call"
            next unless entries && (target = TS.field(item, FIELD_TARGET))
            args = [] of String
            TS.each_named_arg(item) do |part|
              next unless TS.elixir_node_type(part) == "arguments"
              TS.each_named_arg(part) { |arg| args << TS.node_text(arg, source) }
            end
            entries << ListItem.new(TS.node_text(target, source), args: args)
          end
        end
      end
      text = TS.node_text(node, source)
      Argument.new(text, kind, string_value(node, source, kind, text), keys, entries)
    end

    private def string_value(node : Node, source : String, kind : String = TS.elixir_node_type(node), text : String? = nil) : StringValue
      return unless kind.in?("string", "charlist", "sigil")
      return if TS.node_has_error?(node)
      value = text || TS.node_text(node, source)
      return if kind == "sigil" && !value.starts_with?("~s") && !value.starts_with?("~S")
      start = kind == "sigil" ? 2 : 0
      return if value.bytesize < start + 2
      delimiter = value.byte_at(start).chr
      closing = case delimiter
                when '('                 then ')'
                when '['                 then ']'
                when '{'                 then '}'
                when '<'                 then '>'
                when '/', '|', '"', '\'' then delimiter
                else                          return
                end
      return unless value.ends_with?(closing)
      # Skip heredocs, whose values depend on the closing indentation.
      return if delimiter.in?('"', '\'') && value.byte_at(start + 1) == delimiter.ord && value.byte_at?(start + 2) == delimiter.ord

      body = value.to_slice[start + 1, value.bytesize - start - 2]
      if value.starts_with?("~S")
        raw = String.new(body)
        return raw unless raw.includes?('\\')
        return raw.gsub("\\#{closing}", closing.to_s)
      end
      # An escaped interpolation marker is literal text. Use the grammar
      # to distinguish it from an expression after an escaped backslash.
      brace_sigil = delimiter == '{'
      return decode_escapes(body, brace_sigil) unless value.includes?(%q(#{))

      offset = LibTreeSitter.ts_node_start_byte(node).to_i + start + 1
      parts = [] of String
      cursor = 0
      TS.each_named_child(node) do |child|
        next unless TS.node_type?(child, "interpolation")
        from = LibTreeSitter.ts_node_start_byte(child).to_i - offset
        to = LibTreeSitter.ts_node_end_byte(child).to_i - offset
        parts << (decode_escapes(body[cursor, from - cursor], brace_sigil) || return)
        parts << String.new(body[from + 2, to - from - 3])
        cursor = to
      end
      tail = decode_escapes(body[cursor..], brace_sigil) || return
      parts.empty? ? tail : parts << tail
    end

    # Copy literal runs and emit escapes into one buffer. Consecutive
    # \xHH bytes can form a single UTF-8 character, so validate at the end.
    private def decode_escapes(body : Bytes, brace_sigil : Bool = false) : String?
      slash = body.index('\\'.ord)
      return String.new(body) unless slash
      decoded = String.build(body.size) do |io|
        cursor = 0
        while pos = slash
          io.write(body[cursor, pos - cursor])
          byte = body[pos + 1]? || return
          cursor = pos + 2
          case char = byte.chr
          when 'u', 'x'
            cursor = write_hex_escape(io, body, cursor, char, brace_sigil) || return
          when '\n'
            # Line continuation.
          when '\r'
            if body[cursor]? == '\n'.ord
              cursor += 1
            else
              io.write_byte(byte)
            end
          else
            io.write_byte(escaped_byte(byte))
          end
          slash = body.index('\\'.ord, cursor)
        end
        io.write(body[cursor..])
      end
      decoded if decoded.valid_encoding?
    end

    private def escaped_byte(byte : UInt8) : UInt8
      char = case byte.chr
             when '0' then '\0'
             when 'a' then '\a'
             when 'b' then '\b'
             when 'd' then '\u007f'
             when 'e' then '\e'
             when 'f' then '\f'
             when 'n' then '\n'
             when 'r' then '\r'
             when 's' then ' '
             when 't' then '\t'
             when 'v' then '\v'
             else          return byte
             end
      char.ord.to_u8
    end

    # Return the first unread byte. Elixir still accepts the legacy
    # single-digit \xH and braced \x{...} codepoint forms.
    private def write_hex_escape(io : IO, body : Bytes, start : Int32, kind : Char, brace_sigil : Bool) : Int32?
      braced = body[start]? == '{'.ord
      first = braced ? start + 1 : start
      limit = braced ? 6 : (kind == 'u' ? 4 : 2)
      cursor = first
      code = 0
      while cursor - first < limit && (digit = body[cursor]?.try(&.chr.to_i?(16)))
        code = code * 16 + digit
        cursor += 1
      end
      return if cursor == first
      if braced
        # In ~s{...} the tokenizer consumes the backslash protecting the
        # closing brace before the sigil interprets the codepoint.
        if brace_sigil
          return unless body[cursor]? == '\\'.ord
          cursor += 1
        end
        return unless body[cursor]? == '}'.ord
        cursor += 1
      elsif kind == 'x'
        io.write_byte(code.to_u8)
        return cursor
      elsif cursor - first != 4
        return
      end
      return if code > Char::MAX_CODEPOINT || (0xD800..0xDFFF).includes?(code)
      io << code.chr
      cursor
    end
  end
end
