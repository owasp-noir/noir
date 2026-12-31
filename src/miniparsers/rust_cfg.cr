require "./rust_code_view"

# Small parser for the boolean expressions accepted by Rust's `cfg` attribute.
# It conservatively identifies predicates that cannot be true when `test` is
# false, with bounded recursion for nested `all` / `any` / `not` expressions.
module Noir::RustCfg
  alias Possibility = NamedTuple(can_be_true: Bool, can_be_false: Bool)

  def self.test_only_attribute?(text : String) : Bool
    return false unless text.includes?("cfg")
    Parser.new(text).test_only_attribute?
  end

  # The region list returned by RustEngine is sorted and non-overlapping.
  # Binary search keeps CFG filtering inexpensive in large AST walks.
  def self.region_contains_byte?(byte : Int32, regions : Array(Tuple(Int32, Int32))) : Bool
    low = 0
    high = regions.size
    while low < high
      middle = (low + high) // 2
      if regions[middle][0] <= byte
        low = middle + 1
      else
        high = middle
      end
    end
    index = low - 1
    index >= 0 && byte < regions[index][1]
  end

  CFG_ATTRIBUTE  = /\#\s*!?\s*\[\s*(?:r#)?cfg\s*\(/
  TRUNCATED_ITEM = -1

  # Sorted, disjoint byte ranges excluded by cfg when `test` is disabled.
  # Mask once, then skip attributes already covered by a parent region. Both
  # nested outer attributes and many disjoint inner attributes stay linear.
  def self.test_regions(source : String, code : String? = nil) : Array(Tuple(Int32, Int32))
    regions = [] of Tuple(Int32, Int32)
    # Avoid masking a whole file just because it uses a variable named
    # cfg. Comments may separate the attribute name and its arguments.
    return regions unless source.includes?('#') && source.matches?(/cfg\s*[(\/]/)
    code ||= RustCodeView.byte_view(source)
    bytes = code.to_slice
    prefix_cursor = 0
    enclosing = [] of Int32
    code.scan(CFG_ATTRIBUTE) do |match|
      start = match.byte_begin
      next if regions.last?.try { |region| start < region[1] }
      open = start + match[0].bytesize - 1
      close = RustCodeView.delimiter_close(bytes, open) || break
      attr_end = close + 1
      while attr_end < bytes.size && bytes[attr_end] <= ' '.ord
        attr_end += 1
      end
      next unless bytes[attr_end]? == ']'.ord
      next unless test_only_attribute?(source.byte_slice(start, attr_end - start + 1))

      finish = if match[0].includes?('!')
                 while prefix_cursor < start
                   case bytes[prefix_cursor]
                   when '{'.ord then enclosing << prefix_cursor
                   when '}'.ord then enclosing.pop?
                   end
                   prefix_cursor += 1
                 end
                 if brace = enclosing.last?
                   RustCodeView.delimiter_close(bytes, brace).try(&.+(1)) || TRUNCATED_ITEM
                 else
                   bytes.size
                 end
               else
                 item_end(bytes, attr_end + 1)
               end
      break if finish == TRUNCATED_ITEM
      if finish
        floor = regions.empty? ? 0 : regions.last[1]
        regions << {attribute_start(bytes, start, floor), finish}
      end
    end
    regions
  end

  # Only complete modules with outer attributes can be removed. An inner
  # #![cfg(test)] region would consume the enclosing item's closing brace.
  private TEST_MODULE = /\G(?:\#\s*\[[^\[\]]*+\]\s*)+mod\s+(?:r#)?\w+\s*[{;]/

  def self.without_test_modules(source : String) : String
    return source unless source.includes?('#') && source.matches?(/cfg\s*[(\/]/)
    code = RustCodeView.byte_view(source)
    bytes = code.to_slice
    limit = bytes.size
    bodies = [] of Tuple(Int32, Int32)
    test_regions(source, code).reverse_each do |start, finish|
      header = TEST_MODULE.match_at_byte_index(code, start) || next
      if bytes[finish...limit].all? { |byte| byte <= ' '.ord }
        limit = start
      elsif finish - header.byte_end > 4096
        bodies << {header.byte_end, finish - 1}
      end
    end
    return limit == bytes.size ? source : source.byte_slice(0, limit) if bodies.empty?

    # Interior modules keep both braces and every byte and line offset.
    String.new(limit) do |buffer|
      output = Slice.new(buffer, limit)
      source.to_slice[0, limit].copy_to(output)
      bodies.each do |first, last|
        (first...last).each do |i|
          output[i] = ' '.ord.to_u8 unless bytes[i].in?('\n'.ord, '\r'.ord)
        end
      end
      {limit, 0}
    end
  end

  # A later cfg gates the entire item, including route attributes before it.
  # Do not look behind a completed region: even malformed attribute chains
  # then cost at most one backwards pass over each gap between regions.
  private def self.attribute_start(bytes : Bytes, from : Int32, floor : Int32) : Int32
    start = from
    loop do
      i = start - 1
      while i >= floor && bytes[i] <= ' '.ord
        i -= 1
      end
      break unless i >= floor && bytes[i] == ']'.ord
      depth = 1
      i -= 1
      while i >= floor && depth > 0
        case bytes[i]
        when ']'.ord then depth += 1
        when '['.ord then depth -= 1
        end
        i -= 1
      end
      break unless depth == 0
      while i >= floor && bytes[i] <= ' '.ord
        i -= 1
      end
      if i >= floor && bytes[i] == '!'.ord
        i -= 1
        while i >= floor && bytes[i] <= ' '.ord
          i -= 1
        end
      end
      break unless i >= floor && bytes[i] == '#'.ord
      start = i
    end
    start
  end

  # nil marks a field/variant; TRUNCATED_ITEM stops classification of an
  # incomplete suffix instead of repeatedly scanning unclosed nested blocks.
  private def self.item_end(bytes : Bytes, from : Int32) : Int32?
    nesting = 0
    angles = 0
    where_clause = false
    i = from
    while i < bytes.size
      case bytes[i]
      when '('.ord, '['.ord then nesting += 1
      when ')'.ord, ']'.ord
        return if nesting == 0
        nesting -= 1
      when '<'.ord then angles += 1 if nesting == 0
      when '>'.ord then angles -= 1 if nesting == 0 && angles > 0 && bytes[i - 1]? != '-'.ord
      when 'w'.ord
        if nesting == 0 && angles == 0 && i + 5 <= bytes.size && bytes[i, 5] == "where".to_slice
          previous = i > 0 ? bytes[i - 1] : ' '.ord.to_u8
          following = bytes[i + 5]?
          preceding_word = previous >= 0x80 || previous.chr.ascii_alphanumeric? || previous.in?('_'.ord, '#'.ord)
          following_word = following && (following >= 0x80 || following.chr.ascii_alphanumeric? || following == '_'.ord)
          where_clause ||= !preceding_word && !following_word
        end
      when '{'.ord
        finish = (RustCodeView.delimiter_close(bytes, i) || return TRUNCATED_ITEM) + 1
        return finish if nesting == 0 && angles == 0
        i = finish
        next
      when '}'.ord
        return
      when ','.ord
        # A field or enum variant ends here, not at a following item's body.
        return if nesting == 0 && angles == 0 && !where_clause
      when ';'.ord
        return i + 1 if nesting == 0
      end
      i += 1
    end
    TRUNCATED_ITEM
  end

  private class Parser
    MAX_DEPTH     = 128
    CFG           = "cfg".to_slice
    ALL           = "all".to_slice
    ANY           = "any".to_slice
    NOT           = "not".to_slice
    TEST          = "test".to_slice
    TRUE_LITERAL  = "true".to_slice
    FALSE_LITERAL = "false".to_slice

    def initialize(source : String)
      @bytes = source.to_slice
      @index = 0
    end

    def test_only_attribute? : Bool
      skip_space
      return false unless consume('#')
      skip_space
      consume('!')
      skip_space
      return false unless consume('[')
      skip_space
      return false unless read_identifier == CFG
      skip_space
      return false unless consume('(')
      predicate = parse_expression(0) || return false
      skip_space
      consume(',')
      skip_space
      return false unless consume(')')
      skip_space
      return false unless consume(']')
      skip_space
      @valid_comments && @index == @bytes.size && !predicate[:can_be_true]
    end

    # Reject malformed syntax as a whole. An unknown feature may be enabled;
    # an invalid expression must never be evidence for discarding source.
    private def parse_expression(depth : Int32) : Possibility?
      return if depth >= MAX_DEPTH
      skip_space
      raw = peek == 'r'.ord && @bytes[@index + 1]? == '#'.ord
      name = read_identifier || return
      skip_space
      if consume('(')
        return unless name.in?(ALL, ANY, NOT)
        count = 0
        can_be_true = name == ALL
        can_be_false = name == ANY
        argument = unknown
        skip_space
        unless consume(')')
          loop do
            argument = parse_expression(depth + 1) || return
            count += 1
            case name
            when ALL
              can_be_true &&= argument[:can_be_true]
              can_be_false ||= argument[:can_be_false]
            when ANY
              can_be_true ||= argument[:can_be_true]
              can_be_false &&= argument[:can_be_false]
            end
            skip_space
            break if consume(')')
            return unless consume(',')
            skip_space
            break if consume(')')
          end
        end
        if name == NOT
          return unless count == 1
          {can_be_true: argument[:can_be_false], can_be_false: argument[:can_be_true]}
        else
          {can_be_true: can_be_true, can_be_false: can_be_false}
        end
      elsif consume('=')
        skip_space
        return unless peek.in?('"'.ord, 'r'.ord)
        @index = RustCodeView.string_literal_end(@bytes, @index) || return
        unknown
      elsif name == TEST || (!raw && name == FALSE_LITERAL)
        {can_be_true: false, can_be_false: true}
      elsif !raw && name == TRUE_LITERAL
        {can_be_true: true, can_be_false: false}
      else
        unknown
      end
    end

    private def unknown : Possibility
      {can_be_true: true, can_be_false: true}
    end

    private def read_identifier : Bytes?
      @index += 2 if peek == 'r'.ord && @bytes[@index + 1]? == '#'.ord
      start = @index
      first = peek || return
      return unless identifier_byte?(first)
      return if ('0'.ord..'9'.ord).includes?(first)
      while byte = peek
        break unless identifier_byte?(byte)
        @index += 1
      end
      @bytes[start, @index - start]
    end

    private def identifier_byte?(byte : UInt8) : Bool
      (byte >= 'a'.ord && byte <= 'z'.ord) ||
        (byte >= 'A'.ord && byte <= 'Z'.ord) ||
        (byte >= '0'.ord && byte <= '9'.ord) || byte == '_'.ord || byte >= 0x80
    end

    private def skip_space
      loop do
        while byte = peek
          break unless byte.in?(' '.ord, '\n'.ord, '\r'.ord, '\t'.ord)
          @index += 1
        end
        if peek == '/'.ord && @bytes[@index + 1]? == '/'.ord
          @index += 2
          while byte = peek
            break if byte.in?('\n'.ord, '\r'.ord)
            @index += 1
          end
        elsif peek == '/'.ord && @bytes[@index + 1]? == '*'.ord
          @index += 2
          nesting = 1
          while @index < @bytes.size && nesting > 0
            if peek == '/'.ord && @bytes[@index + 1]? == '*'.ord
              nesting += 1
              @index += 2
            elsif peek == '*'.ord && @bytes[@index + 1]? == '/'.ord
              nesting -= 1
              @index += 2
            else
              @index += 1
            end
          end
          @valid_comments = false unless nesting == 0
        else
          break
        end
      end
    end

    @valid_comments = true

    private def consume(char : Char) : Bool
      return false unless @valid_comments && peek == char.ord
      @index += 1
      true
    end

    private def peek : UInt8?
      @bytes[@index]?
    end
  end
end
