require "set"
require "../minilexers/swift_lexer"
require "../utils/top_level_split"

module Noir
  # A call may own both a parenthesized argument list and a trailing
  # closure. Index them by character position in SwiftLexer's aligned views
  # so a chain can continue after either closing delimiter.
  class SwiftSourceIndex
    MAX_MEMO_ENTRIES = 128
    MAX_MEMO_BYTES   = 2 * 1024 * 1024
    @@memo = {} of UInt64 => SwiftSourceIndex
    @@memo_bytes = 0_i64
    @@memo_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@memo_mutex.synchronize do
        @@memo.clear
        @@memo_bytes = 0_i64
      end
    end

    # Reuse structural parsing across framework passes, with explicit bounds
    # on retained source size and entries for large monorepos.
    def self.for(source : String) : SwiftSourceIndex
      return new(source) if source.bytesize > MAX_MEMO_BYTES
      key = ExtractionResultCache.source_fingerprint(source)
      @@memo_mutex.synchronize do
        if (hit = @@memo[key]?) && hit.lexer.source == source
          return hit
        end
      end
      value = new(source)
      @@memo_mutex.synchronize do
        if hit = @@memo[key]?
          return hit if hit.lexer.source == source
          @@memo_bytes -= hit.lexer.source.bytesize
          @@memo.delete(key)
        end
        while @@memo.size >= MAX_MEMO_ENTRIES || @@memo_bytes + source.bytesize > MAX_MEMO_BYTES
          _, oldest = @@memo.shift
          @@memo_bytes -= oldest.lexer.source.bytesize
        end
        @@memo[key] = value
        @@memo_bytes += source.bytesize
      end
      value
    end

    record Argument, label : String?, text : String, offset : Int32 = 0 do
      def literal : String?
        SwiftSourceIndex.string_literal(text)
      end
    end

    # Accept one complete literal only. Concatenation, interpolation and
    # malformed endings cannot supply a statically known path or key.
    def self.string_literal(text : String) : String?
      chars = text.chars
      hashes = 0
      while chars[hashes]? == '#'
        hashes += 1
      end
      return unless chars[hashes]? == '"'
      return if chars[hashes + 1]? == '"' && chars[hashes + 2]? == '"'

      result = String::Builder.new
      i = hashes + 1
      while i < chars.size
        char = chars[i]
        return if char.in?('\n', '\r')
        if char == '"' && literal_hashes?(chars, i + 1, hashes)
          return i + hashes + 1 == chars.size ? result.to_s : nil
        elsif char == '\\' && literal_hashes?(chars, i + 1, hashes)
          target = i + hashes + 1
          escaped = chars[target]? || return
          return if escaped == '(' || escaped.in?('\n', '\r')
          if escaped == 'u'
            return unless chars[target + 1]? == '{'
            finish = target + 2
            while finish < chars.size && finish < target + 11 && chars[finish] != '}'
              finish += 1
            end
            hex = chars[(target + 2)...finish].join
            return unless chars[finish]? == '}' && hex.matches?(/\A[0-9a-fA-F]{1,8}\z/)
            scalar = hex.to_u32?(16) || return
            return if scalar > 0x10ffff || (0xd800..0xdfff).includes?(scalar)
            result << scalar.chr
            i = finish + 1
            next
          end
          decoded = case escaped
                    when '0'             then '\0'
                    when 't'             then '\t'
                    when 'n'             then '\n'
                    when 'r'             then '\r'
                    when '"', '\\', '\'' then escaped
                    else                      return
                    end
          result << decoded
          i = target + 1
        else
          result << char
          i += 1
        end
      end
      nil
    end

    private def self.literal_hashes?(chars : Array(Char), start : Int32, count : Int32) : Bool
      count.times { |offset| return false unless chars[start + offset]? == '#' }
      count == 0 || chars[start + count]? != '#'
    end

    class Call
      getter name : String, receiver : String, start : Int32, row : Int32, scope : Int32?,
        previous : Int32?, assignment : String?, assignment_type : String?,
        body : Int32?, finish : Int32
      getter? declaration : Bool
      @arguments : String?
      @args : Array(Argument)?

      def initialize(@name : String, @receiver : String, @start : Int32, @row : Int32, @scope : Int32?,
                     @previous : Int32?, @assignment : String?, @index : SwiftSourceIndex,
                     @arguments_start : Int32, @arguments_finish : Int32,
                     @body : Int32?, @finish : Int32, @declaration : Bool, @assignment_type : String? = nil)
      end

      # Most Swift calls are unrelated to routing. Split only the argument
      # lists a consumer actually requests, once per call.
      def arguments : String
        @arguments ||= @index.code_slice(@arguments_start, @arguments_finish)
      end

      def args : Array(Argument)
        @args ||= SwiftSourceIndex.arguments(arguments, @index.masked_slice(@arguments_start, @arguments_finish))
      end

      def argument_body(label : String) : Int32?
        arg = args.find { |item| item.label == label } || return
        return unless arg.text.starts_with?('{') && arg.text.ends_with?('}')
        @index.closure_at(@arguments_start + arg.offset, arg.text.size)
      end

      def parameter_names : Array(String)
        args.compact_map do |arg|
          arg.label || arg.text.match(/\A(?:\w+\s+)?(\w+)\s*:/).try(&.[1])
        end
      end

      def argument(label : String) : String?
        args.find { |arg| arg.label == label }.try(&.text)
      end
    end

    getter calls = [] of Call
    getter parents = {} of Int32 => Int32?
    getter types = {} of Int32 => String
    getter lexer : SwiftLexer
    @code : Array(Char)
    @masked : Array(Char)
    @rows = [0]
    @close = {} of Int32 => Int32
    @by_end = {} of Int32 => Int32
    @scopes = [] of Int32
    record HandlerIndex, scoped : Hash(Tuple(Int32?, String), Array(Call)), qualified : Hash(String, Array(Call))
    @handler_index : HandlerIndex?
    @closure_parameters = {} of Int32 => Array(String)
    @closure_header_ends = {} of Int32 => Int32
    record RequestBindings, variables : Hash(Tuple(Int32?, String), Int32),
      functions : Hash(Int32, Array(String)), closures : Set(Int32)
    @request_bindings : RequestBindings?

    def initialize(source : String)
      @lexer = SwiftLexer.for(source)
      @masked = @lexer.masked
      @code = @lexer.code_chars
      openings = [] of Int32
      scope = nil.as(Int32?)
      @masked.each_with_index do |char, i|
        case char
        when '\n' then @rows << i + 1
        when '(', '[', '{'
          openings << i
          if char == '{'
            @parents[i] = scope
            scope = i
            @scopes << i
          end
        when ')', ']', '}'
          if start = openings.pop?
            @close[start] = i
            scope = @parents[start]? if char == '}'
          end
        end
      end
      @lexer.masked_source.scan(/\b(?:struct|class|actor|enum|extension)\s+(?!(?:func|var|let)\b)([A-Za-z_]\w*)(?=\s*(?:[<.:{]|\bwhere\b))[^{};]*\{/) do |match|
        @types[match.end - 1] = match[1]
      end
      @lexer.masked_source.scan(/\b([A-Za-z_]\w*)\s*(?:<[^{};()]*>\s*)?[(\{]/) do |match|
        name = match[1]
        next if name.in?("if", "guard", "for", "switch", "while", "catch", "else", "do", "in")
        read_call(name, match.begin, match.end - 1)
      end
    end

    def code_slice(start : Int32, finish : Int32) : String
      @code[start...finish].join
    end

    def masked_slice(start : Int32, finish : Int32) : String
      @masked[start...finish].join
    end

    def row(offset : Int32) : Int32
      (@rows.bsearch_index { |start| start > offset } || @rows.size) - 1
    end

    def scope_at(offset : Int32) : Int32?
      i = (@scopes.bsearch_index { |start| start >= offset } || @scopes.size) - 1
      return if i < 0
      scope = @scopes[i].as(Int32?)
      while scope && (@close[scope]? || @code.size) < offset
        scope = parents[scope]?
      end
      scope
    end

    def enclosing_type(scope : Int32?) : String?
      while scope
        if name = types[scope]?
          return name
        end
        scope = parents[scope]?
      end
    end

    def body(open : Int32) : Tuple(String, Int32)
      finish = @close[open]? || @code.size
      {@code[(open + 1)...finish].join, row(open) + 1}
    end

    private def request_bindings : RequestBindings
      @request_bindings ||= begin
        variables = {} of Tuple(Int32?, String) => Int32
        functions = {} of Int32 => Array(String)
        closures = Set(Int32).new
        calls.each do |call|
          next unless open = call.body
          if call.declaration?
            functions[open] = call.parameter_names
          else
            closures << open
          end
        end
        skips = {} of Int32 => Tuple(Symbol, Int32)
        @lexer.spans.each { |kind, start, finish| skips[start] = {kind, finish} }
        @lexer.code_source.scan(/\b(?:let|var)\s+([A-Za-z_]\w*)/) do |match|
          next unless @masked[match.begin]? == @code[match.begin]?
          key = {scope_at(match.begin), match[1]}
          variables[key] ||= binding_end(match.end, skips)
        end
        RequestBindings.new(variables, functions, closures)
      end
    end

    # A local name takes effect after its initializer. Skip whole literals,
    # comments and balanced expressions, including multiline initializers.
    private def binding_end(start : Int32, skips : Hash(Int32, Tuple(Symbol, Int32))) : Int32
      i = start
      previous = '\0'
      while i < @masked.size
        if skip = skips[i]?
          kind, finish = skip
          if kind != :comment
            previous = '"'
            finish = (@close[finish - 1]? || finish - 1) + 1 if @masked[finish - 1]? == '('
          end
          i = finish
          next
        end
        char = @masked[i]
        if char.in?('(', '[', '{') && (finish = @close[i]?)
          previous = @masked[finish]
          i = finish + 1
          next
        end
        return i if char.in?(';', '}')
        if char == '\n' && !previous.in?('=', '.', ',', '+', '-', '*', '/', '?', ':', '&', '|')
          return i
        end
        previous = char unless char.whitespace?
        i += 1
      end
      i
    end

    def request_parameter_visible?(name : String, root : Int32, offset : Int32) : Bool
      closure_parameters(root)
      return false if offset < (@closure_header_ends[root]? || root + 1)
      bindings = request_bindings
      scope = scope_at(offset)
      loop do
        if finish = bindings.variables[{scope, name}]?
          return false if finish < offset
        end
        if scope && scope != root
          return false if bindings.functions[scope]?.try(&.includes?(name))
          return false if closure_parameters(scope).includes?(name)
          previous = previous_token(scope - 1)
          implicit = bindings.closures.includes?(scope) ||
                     (previous >= 0 && @masked[previous].in?('=', '[', ',', '(', ':'))
          return false if name.starts_with?('$') && implicit
        end
        break if scope == root || scope.nil?
        scope = parents[scope]?
      end
      true
    end

    def closure_at(open : Int32, length : Int32) : Int32?
      open if @masked[open]? == '{' && @close[open]? == open + length - 1
    end

    def closure_parameters(open : Int32) : Array(String)
      @closure_parameters[open] ||= read_closure_parameters(open)
    end

    private def read_closure_parameters(open : Int32) : Array(String)
      start = open + 1
      loop do
        while @code[start]?.try(&.whitespace?)
          start += 1
        end
        if @masked[start]? == '['
          start = (@close[start]? || return [] of String) + 1
        elsif @masked[start]? == '@'
          name_start = start + 1
          finish = name_start
          while (char = @code[finish]?) && (char.ascii_alphanumeric? || char.in?('_', '.'))
            finish += 1
          end
          return [] of String if finish == name_start
          attribute = code_slice(name_start, finish)
          start = finish
          if attribute.in?("isolated", "convention") && @masked[start]? == '('
            start = (@close[start]? || return [] of String) + 1
          end
        else
          break
        end
      end
      if @masked[start]? == '('
        finish = @close[start]? || return [] of String
        suffix = masked_slice(finish + 1, Math.min(finish + 257, @masked.size))
        match = suffix.match(/\A\s*(?:async\s+)?(?:throws\s+)?(?:->[^{};]*?)?\s*in\b/) || return [] of String
        @closure_header_ends[open] = finish + 1 + match.end
        return SwiftSourceIndex.arguments(code_slice(start + 1, finish)).map do |arg|
          arg.label || arg.text.strip
        end
      end
      header = @masked[start, Math.min(256, @masked.size - start)].join
      if match = header.match(/\A([\w$]+(?:\s*,\s*[\w$]+)*)\s*(?:async\s+)?(?:throws\s+)?(?:->[^{};]*?)?\s*in\b/)
        @closure_header_ends[open] = start + match.end
        match[1].split(',').map(&.strip)
      else
        [] of String
      end
    end

    def closure_param(open : Int32) : String
      closure_parameters(open).first? || "$0"
    end

    def header(open : Int32) : String
      @masked[Math.max(0, open - 160)...open].join
    end

    record Property, wrapper : String, arguments : String, name : String, scope : Int32?, row : Int32

    # Property wrappers can span many lines. Only bind the immediately
    # following declaration and keep the enclosing type's scope.
    def properties : Array(Property)
      result = [] of Property
      @lexer.masked_source.scan(/@(\w+)\s*(\()?/) do |match|
        finish = if match[2]?
                   (@close[match.end - 1]? || next) + 1
                 else
                   match.end
                 end
        text = @masked[finish, Math.min(@masked.size - finish, 256)].join
        member = text.match(/\A\s*(?:(?:public|private|fileprivate|internal|static|final|lazy)\s+)*var\s+(\w+)/) || next
        args = match[2]? ? @code[match.end...(finish - 1)].join : ""
        result << Property.new(match[1], args, member[1], scope_at(match.begin), row(finish + member.begin(1)))
      end
      result
    end

    # Index declaration locations only; bodies remain lazy. A bare name
    # resolves in lexical scope, while a qualified name must match its owner.
    private def index_handlers : HandlerIndex
      @handler_index ||= begin
        scoped = {} of Tuple(Int32?, String) => Array(Call)
        qualified = {} of String => Array(Call)
        calls.each do |call|
          next unless call.declaration? && call.body
          (scoped[{call.scope, call.name}] ||= [] of Call) << call
          if (scope = call.scope) && (owner = types[scope]?)
            (qualified["#{owner}.#{call.name}"] ||= [] of Call) << call
          end
        end
        HandlerIndex.new(scoped, qualified)
      end
    end

    def handler(name : String, scope : Int32? = nil) : Call?
      return unless name.matches?(/\A(?:[A-Za-z_]\w*\s*\.\s*)*[A-Za-z_]\w*\z/)
      reference = name.gsub(/\s+/, "")
      if reference.starts_with?("self.")
        owner = enclosing_type(scope) || return
        reference = "#{owner}.#{reference.lchop("self.")}"
      end
      handlers = index_handlers
      if reference.includes?('.')
        candidates = handlers.qualified[reference]? || return
        return candidates.size == 1 ? candidates.first : nil
      end
      loop do
        if candidates = handlers.scoped[{scope, reference}]?
          return candidates.size == 1 ? candidates.first : nil
        end
        break unless scope
        scope = parents[scope]?
      end
      nil
    end

    def handlers : Hash(String, Tuple(String, Int32))
      handlers = {} of String => Tuple(String, Int32)
      calls.each do |call|
        next unless call.declaration? && (open = call.body)
        value = body(open)
        handlers[call.name] ||= value
        if type = enclosing_type(call.scope)
          handlers["#{type}.#{call.name}"] = value
        end
      end
      handlers
    end

    private def previous_token(i : Int32) : Int32
      while i >= 0 && @code[i].whitespace?
        i -= 1
      end
      i
    end

    private def read_call(name : String, start : Int32, open : Int32) : Nil
      close = @close[open]? || return
      receiver = ""
      previous = nil
      pos = previous_token(start - 1)
      prefix = @code[Math.max(0, start - 250)...start].join
      declaration = prefix.matches?(/\bfunc\s+\z/)
      if pos >= 0 && @masked[pos] == '.'
        end_at = previous_token(pos - 1)
        previous = @by_end[end_at]?
        unless previous
          receiver = prefix.match(/([\w$]+(?:[?!]?\s*\.\s*[\w$]+)*)[?!]?\s*\.\s*\z/).try(&.[1]).try(&.gsub(/[\s?!]+/, "")) || "."
        end
      end
      binding = prefix.match(/\b(?:let|var)\s+(\w+)(?:\s*:\s*([^;={}]+))?\s*=\s*(?:(?:try[?!]?|await)\s+)*(?:[\w$]+\s*\.\s*)*\z/)
      arguments_start = arguments_finish = close
      if @masked[open] == '{'
        block = open
      else
        arguments_start = open + 1
        arguments_finish = close
        after = close + 1
        if declaration
          while after < @masked.size && !@masked[after].in?('{', '}', ';')
            after += 1
          end
        else
          while after < @code.size && @code[after].whitespace?
            after += 1
          end
        end
        block = after if @masked[after]? == '{'
      end
      finish = block.try { |b| @close[b]? } || close
      @by_end[finish] = calls.size
      calls << Call.new(name, receiver, start, row(start), scope_at(start), previous, binding.try(&.[1]),
        self, arguments_start, arguments_finish, block, finish, declaration, binding.try { |match| match[2]?.try(&.strip) })
    end

    ARGUMENTS = TopLevelSplit::Rules.new(
      nest: TopLevelSplit::Nest::Paren | TopLevelSplit::Nest::Bracket |
            TopLevelSplit::Nest::Brace | TopLevelSplit::Nest::Angle,
      per_kind: true, clamp: true)

    def self.arguments(text : String, mask : String? = nil) : Array(Argument)
      return [] of Argument if text.empty?
      chars, effective_mask = if mask
                                {text.chars, mask}
                              else
                                lexer = SwiftLexer.for(text)
                                {lexer.code_chars, lexer.masked_source}
                              end
      TopLevelSplit.split_spans(effective_mask, ',', ARGUMENTS).compact_map do |part, start|
        raw = chars[start, part.size].join
        leading = raw.size - raw.lstrip.size
        source = raw.strip
        next if source.empty?
        if match = source.match(/\A(\w+)\s*:/)
          tail = source[match.end..]
          offset = start + leading + match.end + tail.size - tail.lstrip.size
          Argument.new(match[1], tail.strip, offset)
        else
          Argument.new(nil, source, start + leading)
        end
      end
    end
  end
end
