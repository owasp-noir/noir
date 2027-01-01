require "json"

# Report and diff tables share the model's JSON field names, omissions and
# serialization hooks. Read one record at a time, without a JSON::Any tree
# or an intermediate TOML string for every nested value.
module OutputBuilderTomlSerializer
  private def write_toml_tables(io : IO, name : String, entries) : Nil
    return if entries.empty?

    buffer = IO::Memory.new
    json = JSON::Builder.new(buffer)
    entries.each do |entry|
      buffer.clear
      json.document { entry.to_json(json) }
      io << "\n[[" << name << "]]\n"
      write_table_content(io, JSON::PullParser.new(buffer.to_s))
    end
  end

  private def write_table_content(io : IO, pull : JSON::PullParser) : Nil
    pull.read_object do |key|
      next if pull.read_null?
      write_toml_key(io, key)
      write_toml_value(io, pull)
      io << '\n'
    end
  end

  # TOML bare keys allow only [A-Za-z0-9_-]. A key with a dot, space, or
  # quote would otherwise be read as a dotted table path (config.file →
  # [config].file) and corrupt the document, so quote anything non-bare.
  private def bare_toml_key?(key : String) : Bool
    key.each_byte do |byte|
      return false unless byte.unsafe_chr.ascii_alphanumeric? || byte == '_'.ord || byte == '-'.ord
    end
    !key.empty?
  end

  private def write_toml_key(io : IO, key : String) : Nil
    if bare_toml_key?(key)
      io << key
    else
      write_toml_string(io, key)
    end
    io << " = "
  end

  # Only ASCII bytes require escaping. Copy the spans between them intact,
  # including any multibyte characters, without allocating substrings.
  private def write_toml_string(io : IO, text : String) : Nil
    io << '"'
    bytes = text.to_slice
    start = 0
    bytes.each_with_index do |byte, i|
      next if byte >= 0x20 && byte != 0x7f && byte != '\\'.ord && byte != '"'.ord
      io.write(bytes[start...i]) if i > start
      case byte
      when '\\' then io << "\\\\"
      when '"'  then io << "\\\""
      when '\b' then io << "\\b"
      when '\t' then io << "\\t"
      when '\n' then io << "\\n"
      when '\f' then io << "\\f"
      when '\r' then io << "\\r"
      else
        io << "\\u" << byte.to_s(16, upcase: true).rjust(4, '0')
      end
      start = i + 1
    end
    io.write(bytes[start..]) if start < bytes.size
    io << '"'
  end

  private def write_toml_value(io : IO, pull : JSON::PullParser) : Nil
    case pull.kind
    when .string?
      write_toml_string(io, pull.read_string)
    when .int?
      io << pull.read_int
    when .float?
      io << pull.read_float
    when .bool?
      io << pull.read_bool
    when .null?
      # Top-level null fields are omitted. Inside containers keep their slot.
      pull.read_null
      io << %("")
    when .begin_array?
      io << '['
      first = true
      pull.read_array do
        io << ", " unless first
        first = false
        write_toml_value(io, pull)
      end
      io << ']'
    when .begin_object?
      io << "{ "
      first = true
      pull.read_object do |key|
        io << ", " unless first
        first = false
        write_toml_key(io, key)
        write_toml_value(io, pull)
      end
      io << " }"
    else
      raise "Expected a TOML value, got #{pull.kind}"
    end
  end
end
