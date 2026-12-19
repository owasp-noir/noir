# Small parser for the boolean expressions accepted by Rust's `cfg` attribute.
# It conservatively identifies predicates that cannot be true when `test` is
# false, including arbitrarily nested `all` / `any` / `not` expressions.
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

  private class Parser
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
      return false unless read_identifier == "cfg"
      skip_space
      return false unless consume('(')

      predicate = parse_expression
      skip_space
      return false unless consume(')')
      skip_space
      return false unless consume(']')
      !predicate[:can_be_true]
    rescue
      false
    end

    private def parse_expression : Possibility
      skip_space
      name = read_identifier
      return unknown unless name

      skip_space
      if consume('(')
        arguments = [] of Possibility
        skip_space
        unless consume(')')
          loop do
            arguments << parse_expression
            skip_space
            break if consume(')')
            unless consume(',')
              skip_to_delimiter
              break unless consume(')')
              break
            end
          end
        end
        evaluate_call(name, arguments)
      else
        if consume('=')
          skip_to_delimiter
          unknown
        elsif name == "test"
          {can_be_true: false, can_be_false: true}
        else
          unknown
        end
      end
    end

    private def evaluate_call(name : String, arguments : Array(Possibility)) : Possibility
      case name
      when "all"
        {can_be_true:  arguments.all? { |arg| arg[:can_be_true] },
         can_be_false: arguments.any? { |arg| arg[:can_be_false] }}
      when "any"
        {can_be_true:  arguments.any? { |arg| arg[:can_be_true] },
         can_be_false: arguments.all? { |arg| arg[:can_be_false] }}
      when "not"
        return unknown unless arguments.size == 1
        {can_be_true: arguments[0][:can_be_false], can_be_false: arguments[0][:can_be_true]}
      else
        unknown
      end
    end

    private def unknown : Possibility
      {can_be_true: true, can_be_false: true}
    end

    private def read_identifier : String?
      start = @index
      while byte = peek
        break unless identifier_byte?(byte)
        @index += 1
      end
      return if @index == start
      String.new(@bytes[start, @index - start])
    end

    private def identifier_byte?(byte : UInt8) : Bool
      (byte >= 'a'.ord && byte <= 'z'.ord) ||
        (byte >= 'A'.ord && byte <= 'Z'.ord) ||
        (byte >= '0'.ord && byte <= '9'.ord) || byte == '_'.ord
    end

    private def skip_space
      loop do
        while byte = peek
          break if byte > ' '.ord
          @index += 1
        end

        if peek == '/'.ord && @bytes[@index + 1]? == '/'.ord
          skip_line_comment
        elsif peek == '/'.ord && @bytes[@index + 1]? == '*'.ord
          skip_block_comment
        else
          break
        end
      end
    end

    private def skip_line_comment
      @index += 2
      while byte = peek
        break if byte == '\n'.ord
        @index += 1
      end
    end

    private def skip_block_comment
      @index += 2
      depth = 1
      while @index + 1 < @bytes.size && depth > 0
        if @bytes[@index] == '/'.ord && @bytes[@index + 1] == '*'.ord
          depth += 1
          @index += 2
        elsif @bytes[@index] == '*'.ord && @bytes[@index + 1] == '/'.ord
          depth -= 1
          @index += 2
        else
          @index += 1
        end
      end
      @index = @bytes.size if depth > 0
    end

    private def consume(char : Char) : Bool
      return false unless peek == char.ord
      @index += 1
      true
    end

    # Skip malformed or key/value content without treating commas and closing
    # parentheses inside quoted strings as cfg-expression delimiters.
    private def skip_to_delimiter
      depth = 0
      quoted = false
      escaped = false
      while byte = peek
        unless quoted
          if byte == '/'.ord && @bytes[@index + 1]? == '/'.ord
            skip_line_comment
            next
          elsif byte == '/'.ord && @bytes[@index + 1]? == '*'.ord
            skip_block_comment
            next
          end
        end

        if quoted
          if escaped
            escaped = false
          elsif byte == '\\'.ord
            escaped = true
          elsif byte == '"'.ord
            quoted = false
          end
        else
          case byte
          when '"'.ord then quoted = true
          when '('.ord then depth += 1
          when ')'.ord
            break if depth == 0
            depth -= 1
          when ','.ord
            break if depth == 0
          end
        end
        @index += 1
      end
    end

    private def peek : UInt8?
      @bytes[@index]?
    end
  end
end
