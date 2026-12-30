module Noir
  # Shared lexer for Perl statement boundaries and expressions.
  module PerlLiterals
    # In a file, keep both views byte-aligned for slicing. In an expression
    # keep character positions for regex matches against the original text.
    # Comments, POD and heredocs are blanked in both views. Replacing each character
    # there with one space preserves the public offsets even for UTF-8.
    def self.views(text : String, file : Bool = false) : Tuple(String, String)
      cursor = plain_start = 0
      plain = nil.as(String::Builder?)
      mask = nil.as(String::Builder?)
      limit = each_span(text, documents: file) do |start, finish, comment|
        output = mask ||= String::Builder.new(text.bytesize)
        output.write(text.to_slice[cursor...start])
        if comment
          builder = plain ||= String::Builder.new(text.bytesize)
          builder.write(text.to_slice[plain_start...start])
          text.byte_slice(start...finish).each_char do |ch|
            blank = ch == '\n' ? '\n' : ' '
            output << blank
            builder << blank
          end
          plain_start = finish
        elsif file
          # A literal's bytes are intact in the statement text.
          text.to_slice[start...finish].each { |byte| output << (byte == '\n'.ord ? '\n' : ' ') }
        else
          text.byte_slice(start...finish).each_char { |ch| output << (ch == '\n' ? '\n' : ' ') }
        end
        cursor = finish
      end
      if output = mask
        output.write(text.to_slice[cursor...limit])
      end
      if builder = plain
        builder.write(text.to_slice[plain_start...limit])
        text = builder.to_s
      elsif limit < text.bytesize
        text = text.byte_slice(0, limit)
      end
      {text, mask.try(&.to_s) || text}
    end

    # A hash inside a string, regex, or $#array is not a comment.
    # Return the byte offset where code ends, before any data section.
    def self.each_span(line : String, documents : Bool = false, &) : Int32
      size = line.bytesize
      body_start = -1
      body_end = 0
      utf = nil
      i = 0
      while i < size
        start = i
        byte = line.byte_at(i)
        if i == body_start
          yield i, body_end, true
          i = body_end
          body_start = -1
          body_end = 0
          next
        elsif documents && byte == '<'.ord && i + 1 < size && line.byte_at(i + 1) == '<'.ord
          options = utf ||= line.valid_encoding? ? Regex::MatchOptions::NO_UTF_CHECK : Regex::MatchOptions::None
          if marker = heredoc_at(line, i, body_end, options)
            i, first, body_end = marker
            body_start = first if body_start < 0
            yield start, i, true
            next
          end
        elsif documents && byte == '='.ord && i + 1 < size && line.byte_at(i + 1).unsafe_chr.ascii_letter? && line_start?(line, i)
          i = pod_end(line, i)
          yield start, i, true
          next
        elsif documents && byte == '_'.ord && line_start?(line, i) && data_marker?(line, i)
          return i
        elsif byte == '"'.ord || byte == '\''.ord || byte == '`'.ord
          # Perl special scalars such as $" and $` do not open strings.
          if i > 0 && line.byte_at(i - 1) == '$'.ord
            i += 1
            next
          end
          i = skip_perl_delimited(line, i + 1, byte, 0_u8, 1)
          yield start, i, false
          next
        elsif byte == '/'.ord && perl_regex_start?(line, i)
          i = skip_perl_delimited(line, i + 1, byte, 0_u8, 1)
          yield start, i, false
          next
        elsif perl_word_start?(line, i)
          k = i
          while k < size && (line.byte_at(k).unsafe_chr.ascii_alphanumeric? || line.byte_at(k) == '_'.ord)
            k += 1
          end
          if k - i <= 2 && (parts = PERL_QUOTE_LIKE_PARTS[line.byte_slice(i, k - i)]?) &&
             (d = perl_quote_delimiter(line, i, k)) && !sub_name?(line, i)
            delimiter = line.byte_at(d)
            closer = PERL_DELIMITER_CLOSERS[delimiter]? || delimiter
            i = skip_perl_delimited(line, d + 1, closer, closer == delimiter ? 0_u8 : delimiter, parts)
            yield start, i, false
          else
            i = k
          end
          next
        elsif byte == '#'.ord && !(i > 0 && line.byte_at(i - 1) == '$'.ord)
          i = line.byte_index('\n'.ord, i) || size
          yield start, i, true
          next
        end
        i += 1
      end
      size
    end

    # Quoted labels can contain spaces and punctuation, or be empty.
    # Only quoted labels permit whitespace after the operator.
    HEREDOC = /\G<<(~)?(?:[ \t]*(["'`])([^\r\n]*?)\2|(\\?)([A-Za-z_]\w*))/

    # Keep shifts such as 1<<MAX and $mask<<BITS out of the terminator
    # search. An output handle before << is not the left operand of a shift.
    private def self.shift_operand?(text : String, index : Int32) : Bool
      i = index - 1
      while i >= 0 && {' ', '\t'}.includes?(text.byte_at(i).unsafe_chr)
        i -= 1
      end
      return false if i < 0
      last = text.byte_at(i).unsafe_chr
      return true if {')', ']', '"', '\'', '`'}.includes?(last)
      if last == '}'
        while i >= 0 && !{'{', '\n'}.includes?(text.byte_at(i).unsafe_chr)
          i -= 1
        end
      else
        return false unless last.ascii_alphanumeric? || last == '_'
        while i >= 0 && (text.byte_at(i).unsafe_chr.ascii_alphanumeric? || text.byte_at(i) == '_'.ord)
          i -= 1
        end
        return true if text.byte_at(i + 1).unsafe_chr.ascii_number?
        return false unless i >= 0 && {'$', '@', '%'}.includes?(text.byte_at(i).unsafe_chr)
      end
      return true if i <= 0
      # print $fh <<END and say {$fh} <<END
      i -= 1
      while i >= 0 && {' ', '\t'}.includes?(text.byte_at(i).unsafe_chr)
        i -= 1
      end
      finish = i + 1
      while i >= 0 && text.byte_at(i).unsafe_chr.ascii_letter?
        i -= 1
      end
      !{"print", "printf", "say"}.includes?(text.byte_slice(i + 1...finish))
    end

    private def self.heredoc_at(text : String, index : Int32, pending_end : Int32, utf : Regex::MatchOptions) : Tuple(Int32, Int32, Int32)?
      return if shift_operand?(text, index)
      return unless marker = HEREDOC.match_at_byte_index(text, index, utf)
      token_end = marker.byte_end(0)
      # Subsequent labels on the same line start after the previous body.
      start = pending_end > 0 ? pending_end : (text.byte_index('\n'.ord, token_end) || return) + 1
      indented = !!marker[1]?
      quoted = marker[3]?
      tag = (quoted || marker[5]).to_slice
      cursor = start
      while cursor < text.bytesize
        finish = text.byte_index('\n'.ord, cursor) || text.bytesize
        following = finish < text.bytesize ? finish + 1 : finish
        finish -= 1 if finish > cursor && text.byte_at(finish - 1) == '\r'.ord
        if indented
          while cursor < finish && {' ', '\t'}.includes?(text.byte_at(cursor).unsafe_chr)
            cursor += 1
          end
        end
        return {token_end, start, following} if text.to_slice[cursor...finish] == tag
        cursor = following
      end
      # A bare name without a terminator may be a shift by a constant.
      return unless quoted || indented || marker[4]? == "\\"
      {token_end, start, text.bytesize}
    end

    # Check directives only between tokens. Text such as __END__ or =pod
    # on a continuation line inside a string is part of that string.
    private def self.line_start?(text : String, index : Int32) : Bool
      while index > 0
        byte = text.byte_at(index - 1)
        return true if byte == '\n'.ord
        return false unless byte == ' '.ord || byte == '\t'.ord
        index -= 1
      end
      true
    end

    private def self.data_marker?(text : String, index : Int32) : Bool
      tail = text.to_slice[index..]
      size = if tail.size >= 7 && tail[0, 7] == "__END__".to_slice
               7
             elsif tail.size >= 8 && tail[0, 8] == "__DATA__".to_slice
               8
             else
               return false
             end
      return true if tail.size == size
      char = tail[size].unsafe_chr
      char != '_' && !char.ascii_alphanumeric?
    end

    private def self.pod_end(text : String, index : Int32) : Int32
      loop do
        finish = text.byte_index('\n'.ord, index) || text.bytesize
        if finish - index >= 4 && text.to_slice[index, 4] == "=cut".to_slice &&
           (index + 4 == finish || text.byte_at(index + 4).unsafe_chr.ascii_whitespace?)
          return finish
        end
        return finish if finish == text.bytesize
        index = finish + 1
        while index < text.bytesize && (text.byte_at(index) == ' '.ord || text.byte_at(index) == '\t'.ord)
          index += 1
        end
      end
    end

    # Quote-like operators and how many delimited parts follow them.
    PERL_QUOTE_LIKE_PARTS = {
      "q" => 1, "qq" => 1, "qw" => 1, "qr" => 1, "qx" => 1, "m" => 1,
      "s" => 2, "tr" => 2, "y" => 2,
    }
    PERL_DELIMITER_CLOSERS = {'('.ord.to_u8 => ')'.ord.to_u8, '['.ord.to_u8 => ']'.ord.to_u8,
                              '{'.ord.to_u8 => '}'.ord.to_u8, '<'.ord.to_u8 => '>'.ord.to_u8}

    # A bareword, not part of a name, a variable (`$s`, `@m`) or a method
    # (`->s(...)`, `Foo::q`).
    private def self.perl_word_start?(line : String, index : Int32) : Bool
      return false unless line.byte_at(index).unsafe_chr.ascii_letter?
      return true if index == 0
      prev = line.byte_at(index - 1).unsafe_chr
      return false if prev.ascii_alphanumeric? || {'_', '$', '@', '%', '&', ':', '>'}.includes?(prev)
      true
    end

    # A declaration such as `sub q { ... }` has a body, not a quoted
    # string. Look back only over the whitespace and the keyword.
    private def self.sub_name?(line : String, index : Int32) : Bool
      cursor = index
      while cursor > 0 && line.byte_at(cursor - 1).unsafe_chr.ascii_whitespace?
        cursor -= 1
      end
      cursor >= 3 && cursor < index && line.byte_slice(cursor - 3, 3) == "sub" && perl_word_start?(line, cursor - 3)
    end

    # Offset of the opening delimiter after a quote-like word ending at
    # `index`, or nil when the word is a plain name (`s => 1`, `y;`). A `#`
    # delimiter must follow immediately; brackets and `/` may follow spaces.
    private def self.perl_quote_delimiter(line : String, start : Int32, index : Int32) : Int32?
      return if index >= line.bytesize
      char = line.byte_at(index).unsafe_chr
      if char.ascii_whitespace?
        k = index
        while k < line.bytesize && line.byte_at(k).unsafe_chr.ascii_whitespace?
          k += 1
        end
        return if k >= line.bytesize
        return {'(', '[', '{', '<', '/'}.includes?(line.byte_at(k).unsafe_chr) ? k : nil
      end
      # Punctuation immediately after a q operator may delimit a string.
      # Keep the fat comma in hash pairs such as (q => 1) as code.
      if line.byte_at(start) == 'q'.ord && {',', ';', '='}.includes?(char)
        return if char == '=' && index + 1 < line.bytesize && line.byte_at(index + 1) == '>'.ord
        return index
      end
      return if char.ascii_alphanumeric? || line.byte_at(index) >= 0x80 ||
                {'_', '=', ',', ';', ')', ']', '}', '>'}.includes?(char)
      index
    end

    # A `/` opens a match when the previous non-blank byte cannot end an
    # operand, or follows a keyword that expects an expression.
    private def self.perl_regex_start?(line : String, index : Int32) : Bool
      k = index - 1
      while k >= 0 && line.byte_at(k).unsafe_chr.ascii_whitespace?
        k -= 1
      end
      return true if k < 0 || {'(', ',', '=', '~', '!', ';', '{', '[', '|', '&', '?', ':'}.includes?(line.byte_at(k).unsafe_chr)
      finish = k + 1
      while k >= 0 && line.byte_at(k).unsafe_chr.ascii_letter?
        k -= 1
      end
      start = k + 1
      return false unless start < finish && perl_word_start?(line, start)
      {"if", "unless", "while", "until", "return", "split", "grep"}.includes?(line.byte_slice(start...finish))
    end

    # Offset just past `parts` delimited sections starting at `index` (just
    # inside the first one). Bracket delimiters nest; for `s{a}{b}` the next
    # section opens with its own bracket after optional blanks, while
    # `s#a#b#` reuses the closer as the next opener. An unclosed section runs
    # to the end of the line.
    private def self.skip_perl_delimited(line : String, index : Int32, closer : UInt8, opener : UInt8, parts : Int32) : Int32
      size = line.bytesize
      depth = 0
      i = index
      while i < size
        byte = line.byte_at(i)
        if byte == '\\'.ord
          i += 2
          next
        elsif opener != 0 && byte == opener
          depth += 1
        elsif byte == closer
          if depth > 0
            depth -= 1
          else
            parts -= 1
            return i + 1 if parts == 0
            if opener != 0
              k = i + 1
              while k < size && line.byte_at(k).unsafe_chr.ascii_whitespace?
                k += 1
              end
              return k if k >= size
              opener = line.byte_at(k)
              closer = PERL_DELIMITER_CLOSERS[opener]? || opener
              opener = 0_u8 if closer == opener
              i = k
            end
          end
        end
        i += 1
      end
      size
    end
  end
end
