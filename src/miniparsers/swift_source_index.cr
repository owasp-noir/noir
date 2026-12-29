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
      return unless text.starts_with?('"') || text.starts_with?('#')
      if text.starts_with?('"') && text.ends_with?('"') && text.bytesize >= 2
        inner = text.byte_slice(1, text.bytesize - 2)
        return inner unless inner.includes?('"') || inner.includes?('\\') || inner.includes?('\n') || inner.includes?('\r')
      end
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

      # Router annotations must belong to an actual parameter, never a
      # tuple member, a default argument, or text inside a default string.
      def router_parameters(pattern : Regex) : Array(String)
        args.compact_map do |arg|
          declaration = if label = arg.label
                          "#{label}: #{arg.text}"
                        else
                          arg.text.sub(/\A\w+\s+(?=\w+\s*:)/, "")
                        end
          match = declaration.match(pattern)
          match[1] if match && match.byte_begin == 0
        end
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
        args.map do |arg|
          arg.label || arg.text.match(/\A(?:\w+\s+)?(\w+)\s*:/).try(&.[1]) || "_"
        end
      end

      def matches_labels?(labels : Array(String)) : Bool
        return false unless args.size == labels.size
        args.each_with_index.all? do |arg, i|
          external = arg.label || arg.text.match(/\A(\w+)\s+\w+\s*:/).try(&.[1])
          external == labels[i]
        end
      end

      def argument(label : String) : String?
        args.find { |arg| arg.label == label }.try(&.text)
      end
    end

    getter calls = [] of Call
    getter parents = {} of Int32 => Int32?
    getter types = {} of Int32 => String
    getter extensions = {} of Int32 => String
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
        when '\r' then @rows << i + 1 unless @masked[i + 1]? == '\n'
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
      @lexer.scan_syntax(/\b(?:struct|class|actor|enum|(extension))\s+(?!(?:func|var|let)\b)((?!\d)\w+)((?:\.\w+)*)(?=\s*(?:[<.:{]|\bwhere\b))[^{};]*\{/) do |match, _, finish|
        @types[finish - 1] = match[2]
        @extensions[finish - 1] = match[2] + match[3] if match[1]?
      end
      @lexer.scan_syntax(/\b([A-Za-z_]\w*)\s*(?:<[^{};()]*>\s*)?[(\{]/) do |match, start, finish|
        name = match[1]
        next if name.in?("if", "guard", "for", "switch", "while", "catch", "else", "do", "in")
        read_call(name, start, finish - 1)
      end
    end

    def code_slice(start : Int32, finish : Int32) : String
      @lexer.code_slice(start, finish)
    end

    def masked_slice(start : Int32, finish : Int32) : String
      @lexer.masked_slice(start, finish)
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
      {code_slice(open + 1, finish), row(open) + 1}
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
        @lexer.scan_syntax(/\b(?:(if|while)\s+)?(?:let|var)\s+([A-Za-z_]\w*)/) do |match, start, finish|
          if match[1]?
            if open = condition_body(finish)
              variables[{open, match[2]}] = open
            end
          else
            key = {scope_at(start), match[2]}
            variables[key] ||= binding_end(finish, skips)
          end
        end
        @lexer.scan_syntax(/\bfor\s+([A-Za-z_]\w*)\s+in\b/) do |match, _, finish|
          if open = condition_body(finish)
            variables[{open, match[1]}] = open
          end
        end
        RequestBindings.new(variables, functions, closures)
      end
    end

    private def condition_body(start : Int32) : Int32?
      i = start
      while i < @masked.size
        case @masked[i]
        when '{'      then return i
        when '}', ';' then return
        when '(', '[' then i = @close[i]? || return
        end
        i += 1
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

    MAX_REFERENCE_HOPS = 32

    @reference_lookup : Hash(Tuple(Int32?, String), Reference)?

    private def reference_lookup
      @reference_lookup ||= references.index_by { |ref| {ref.scope, ref.name} }
    end

    def request_parameter_visible?(name : String, root : Int32, offset : Int32) : Bool
      !request_origin(name, root, offset, [name]).nil?
    end

    # Resolve immutable aliases at the initializer, before a later local
    # can shadow their target. Each hop moves to an earlier source offset.
    def request_origin(name : String, root : Int32, offset : Int32, parameters : Array(String)) : Tuple(Int32, String)?
      closure_parameters(root)
      bindings = request_bindings
      prefix = ""
      MAX_REFERENCE_HOPS.times do
        return if name == "_" || offset < (@closure_header_ends[root]? || root + 1)
        scope = scope_at(offset)
        while scope
          if (finish = bindings.variables[{scope, name}]?) && finish < offset
            ref = reference_lookup[{scope, name}]? || return
            return if ref.offset >= offset
            name, _, path = ref.target.partition('.')
            prefix = "#{path}.#{prefix}" unless path.empty?
            offset = ref.offset
            break
          end
          if scope == root
            position = parameters.index(name) || return
            return {position, prefix}
          end
          return if bindings.functions[scope]?.try(&.includes?(name))
          return if closure_parameters(scope).includes?(name)
          if name.starts_with?('$')
            previous = previous_token(scope - 1)
            return if bindings.closures.includes?(scope) ||
                      (previous >= 0 && @masked[previous].in?('=', '[', ',', '(', ':'))
          end
          scope = parents[scope]?
        end
        return unless scope
      end
      nil
    end

    def subscript_text(open : Int32) : String?
      return unless @masked[open]? == '['
      finish = @close[open]? || return
      code_slice(open + 1, finish).strip
    end

    def qualified_at?(start : Int32) : Bool
      previous = previous_token(start - 1)
      previous >= 0 && @masked[previous] == '.'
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
        match = suffix.match(/\A\s*(?:async\s+)?(?:throws\b(?:\s*\([^(){};]*\))?\s*)?(?:->[^{};]*?)?\s*\bin\b/) || return [] of String
        @closure_header_ends[open] = finish + 1 + match.end
        return SwiftSourceIndex.arguments(code_slice(start + 1, finish)).map do |arg|
          arg.label || arg.text.match(/\A_\s+(\w+)\s*:/).try(&.[1]) || arg.text.strip
        end
      end
      first = @masked[start]? || return [] of String
      return [] of String unless name_char?(first)
      finish = start
      limit = Math.min(start + 256, @masked.size)
      while finish < limit && !@masked[finish].in?('{', '}', ';')
        finish += 1
      end
      header = masked_slice(start, finish)
      if match = header.match(/\A([\w$]+(?:\s*,\s*[\w$]+)*)\s*(?:async\s+)?(?:throws\b(?:\s*\([^(){};]*\))?\s*)?(?:->[^{};]*?)?\s*\bin\b/)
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
      masked_slice(Math.max(0, open - 160), open)
    end

    record Reference, name : String, target : String, scope : Int32?, offset : Int32, type : String?

    # Only complete immutable references. A following dot on a continuation
    # line belongs to a call chain and must be handled by the call walker.
    @references : Array(Reference)?

    def references : Array(Reference)
      @references ||= read_references
    end

    private def read_references : Array(Reference)
      result = [] of Reference
      @lexer.scan_syntax(/\blet\s+([a-zA-Z_]\w*)(?:\s*:\s*([\w.]+))?\s*=\s*([\w$]+(?:\s*\.\s*[\w$]+)*)[ \t]*(?=;|\}|\r?\n(?!\s*\.)|\z)/) do |match, start, finish|
        target = match[3]
        target = target.gsub(/\s+/, "") if target.each_char.any?(&.whitespace?)
        result << Reference.new(match[1], target, scope_at(start), finish, match[2]?)
      end
      result
    end

    record Property, wrapper : String, arguments : String, name : String, scope : Int32?, row : Int32, type : String?

    PROPERTY = /\G\s*(?:(?:public|(?:private|fileprivate|internal|package)(?:\s*\(\s*set\s*\))?|final|lazy)\s+)*var\s+`?(\w+)`?(?:\s*:\s*(\w+(?:\.\w+)*))?/

    # Property wrappers can span many lines. Only bind the immediately
    # following declaration and keep the enclosing type's scope.
    def properties : Array(Property)
      result = [] of Property
      syntax = @lexer.syntax_source
      # Validate once. Every subsequent match starts on a character
      # boundary computed from the same immutable syntax buffer.
      return result unless syntax.valid_encoding?
      ascii = syntax.bytesize == @masked.size
      @lexer.scan_syntax(/@(?:ArgumentParser\s*\.\s*)?(\w+)\s*(\()?/) do |match, start, stop|
        finish = match[2]? ? (@close[stop - 1]? || next) + 1 : stop
        # Regex offsets count bytes. Advance only across this wrapper's
        # arguments, even in files with multibyte identifiers.
        byte = finish
        unless ascii
          byte = match.byte_end
          (stop...finish).each { |i| byte += @masked[i].bytesize }
        end
        member = PROPERTY.match_at_byte_index(syntax, byte, options: Regex::MatchOptions::NO_UTF_CHECK) || next
        args = match[2]? ? code_slice(stop, finish - 1) : ""
        length = member.byte_begin(1) - byte
        offset = ascii ? length : syntax.byte_slice(byte, length).size
        result << Property.new(match[1], args, member[1], scope_at(start), row(finish + offset), member[2]?)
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
      if name.ends_with?(')')
        suffix = name.match(/\(\s*((?:\w+\s*:\s*)+)\)\z/) || return
        labels = suffix[1].strip.rchop(':').split(':').map!(&.strip)
        name = name.byte_slice(0, suffix.byte_begin).rstrip
      end
      return unless name.matches?(/\A(?:[A-Za-z_]\w*\s*\.\s*)*[A-Za-z_]\w*\z/)
      reference = name.each_char.any?(&.whitespace?) ? name.gsub(/\s+/, "") : name
      if reference.starts_with?("self.") || reference.starts_with?("Self.")
        owner = enclosing_type(scope) || return
        reference = "#{owner}.#{reference.byte_slice(5)}"
      end
      handlers = index_handlers
      if reference.includes?('.')
        candidates = handlers.qualified[reference]? || return
        return unique_handler(candidates, labels)
      end
      loop do
        if candidates = handlers.scoped[{scope, reference}]?
          return unique_handler(candidates, labels)
        end
        break unless scope
        scope = parents[scope]?
      end
      nil
    end

    private def unique_handler(candidates : Array(Call), labels : Array(String)?) : Call?
      return candidates.size == 1 ? candidates.first : nil unless labels
      found = nil
      candidates.each do |candidate|
        next unless candidate.matches_labels?(labels)
        return if found
        found = candidate
      end
      found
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

    private def name_char?(char : Char) : Bool
      char.ascii_alphanumeric? || char.in?('_', '$') || char.ord >= 128
    end

    # Follow the entire member chain backwards. Never treat a suffix as
    # a standalone router when a long comment separates two members.
    private def read_receiver(last : Int32) : Tuple(String, Int32)
      finish = last + 1
      i = last
      loop do
        i -= 1 if i >= 0 && @masked[i].in?('?', '!')
        return {".", -1} if i < 0 || !name_char?(@masked[i])
        while i >= 0 && name_char?(@masked[i])
          i -= 1
        end
        start = i + 1
        i = previous_token(i)
        unless i >= 0 && @masked[i] == '.'
          name = code_slice(start, finish)
          name = name.gsub(/[\s?!]+/, "") if name.includes?('.') || name.ends_with?('?') || name.ends_with?('!')
          return {name, i}
        end
        i = previous_token(i - 1)
      end
    end

    private def read_call(name : String, start : Int32, open : Int32) : Nil
      close = @close[open]? || return
      receiver = ""
      previous = nil
      pos = previous_token(start - 1)
      declaration = pos >= 3 && @masked[pos] == 'c' && masked_slice(pos - 3, pos + 1) == "func" &&
                    (pos == 3 || !name_char?(@masked[pos - 4]))
      before = pos
      if pos >= 0 && @masked[pos] == '.'
        end_at = previous_token(pos - 1)
        previous = @by_end[end_at]?
        unless previous
          receiver, before = read_receiver(end_at)
          before = end_at if receiver == "." && end_at >= 0 && @masked[end_at] == '='
        end
      end
      binding = if before >= 0 && @masked[before].in?('=', 'y', 't', '?', '!')
                  masked_slice(Math.max(0, before - 250), before + 1).match(/\b(?:let|var)\s+(\w+)(?:\s*:\s*([^;={}]+))?\s*=\s*(?:(?:try[?!]?|await)\s*)*\z/)
                end
      arguments_start = arguments_finish = close
      if @masked[open] == '{'
        block = open
      else
        arguments_start = open + 1
        arguments_finish = close
        after = close + 1
        if declaration
          while after < @masked.size && !@masked[after].in?('{', '}', ';')
            if @masked[after] == '\n'
              next_token = after + 1
              while next_token < @code.size && @code[next_token].whitespace?
                next_token += 1
              end
              break if next_token >= @code.size
              break if masked_slice(next_token, Math.min(next_token + 24, @code.size)).matches?(/\A(?:@|(?:var|let|func|init|subscript|associatedtype|static|class|typealias)\b)/)
              after = next_token
              next
            end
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
      # Only a following member access can consult this call by its end.
      following = finish + 1
      while following < @code.size && @code[following].whitespace?
        following += 1
      end
      @by_end[finish] = calls.size if @masked[following]? == '.'
      calls << Call.new(name, receiver, start, row(start), scope_at(start), previous, binding.try(&.[1]),
        self, arguments_start, arguments_finish, block, finish, declaration, binding.try { |match| match[2]?.try(&.strip) })
    end

    ARGUMENTS = TopLevelSplit::Rules.new(
      nest: TopLevelSplit::Nest::Paren | TopLevelSplit::Nest::Bracket |
            TopLevelSplit::Nest::Brace | TopLevelSplit::Nest::Angle,
      per_kind: true, clamp: true)

    def self.arguments(text : String, mask : String? = nil) : Array(Argument)
      return [] of Argument if text.empty?
      unless mask
        lexer = SwiftLexer.for(text)
        text = lexer.code_source
        mask = lexer.masked_source
      end
      unless mask.includes?(',')
        item = argument(text, 0)
        return item ? [item] : [] of Argument
      end
      # The lexer has already hidden literal commas. Flat ASCII masks
      # need no depth tracking, and offsets also index ASCII code bytes.
      if text.bytesize == text.size && !mask.matches?(/[({\[<]/)
        result = Array(Argument).new(2)
        start = 0
        loop do
          finish = mask.byte_index(',', start) || mask.bytesize
          while start < finish && mask.byte_at(start).chr.whitespace?
            start += 1
          end
          if item = argument(text.byte_slice(start, finish - start), start)
            result << item
          end
          break if finish == mask.bytesize
          start = finish + 1
        end
        return result
      end
      chars = text.chars if text.bytesize != text.size
      TopLevelSplit.split_spans(mask, ',', ARGUMENTS).compact_map do |part, start|
        raw = chars ? chars[start, part.size].join : text.byte_slice(start, part.size)
        argument(raw, start)
      end
    end

    private def self.argument(raw : String, start : Int32) : Argument?
      stripped = raw.lstrip
      return if stripped.empty?
      first = start + raw.size - stripped.size
      source = stripped.rstrip
      if source.includes?(':') && (match = source.match(/\A(\w+)\s*:\s*/))
        Argument.new(match[1], source[match.end..], first + match.end)
      else
        Argument.new(nil, source, first)
      end
    end
  end
end
