module Noir::GoStringLiteral
  GO_SIMPLE_ESCAPES = {'n' => "\n", 't' => "\t", 'r' => "\r", 'a' => "\a", 'b' => "\b", 'f' => "\f", 'v' => "\v"}

  # Writes what one Go escape sequence (`\\`, `\"`, `\n`, `\x41`, `\u00e9`)
  # stands for to `io`. `\xNN` and octal escapes are single bytes, as in Go
  # (`"\xc3\xa9"` is `é`); `\u`/`\U` are code points.
  def self.decode_escape(text : String, io : IO)
    kind = text[1]?
    if kind.nil?
      io << text
    elsif simple = GO_SIMPLE_ESCAPES[kind]?
      io << simple
    elsif kind == 'x' || kind.ascii_number?
      byte = kind == 'x' ? text[2..].to_u8?(16) : text[1..].to_u8?(8)
      byte ? io.write_byte(byte) : (io << text)
    elsif kind == 'u' || kind == 'U'
      code = text[2..].to_i?(16)
      code && code <= 0x10FFFF && !(0xD800..0xDFFF).includes?(code) ? (io << code.chr) : (io << text)
    else
      io << text[1..] # `\\`, `\"`, `\'`
    end
  end

  ESCAPE = /\\(?:x[\da-fA-F]{2}|[0-7]{3}|u[\da-fA-F]{4}|U[\da-fA-F]{8}|.)/

  # Content of an interpreted string, excluding its quotes.
  def self.decode_content(content : String) : String
    return content unless content.includes?('\\')
    String.build do |io|
      offset = 0
      content.scan(ESCAPE) do |escape|
        io << content.byte_slice(offset, escape.byte_begin(0) - offset)
        decode_escape(escape[0], io)
        offset = escape.byte_end(0)
      end
      io << content.byte_slice(offset)
    end
  end
end
