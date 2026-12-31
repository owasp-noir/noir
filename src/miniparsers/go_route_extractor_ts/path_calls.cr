require "uri"

# Static route expressions shared by verb, method-first and group calls.
module Noir::TreeSitterGoRouteExtractor
  alias PathAST = Noir::TreeSitter
  MAX_STATIC_STRING_BYTES = 65536
  GO_SPACE                = "\t\n\v\f\r \u0085\u00a0\u1680\u2000\u2001\u2002\u2003\u2004\u2005\u2006\u2007\u2008\u2009\u200a\u2028\u2029\u202f\u205f\u3000"

  PATH_OPERATIONS = {
    "fmt"     => %w[Sprint Sprintf],
    "path"    => %w[Join Clean Base Dir Ext],
    "strings" => %w[Join TrimPrefix TrimSuffix TrimSpace Trim TrimLeft TrimRight ToLower ToUpper ToTitle Repeat Replace ReplaceAll],
    "net/url" => %w[PathEscape QueryEscape],
    "strconv" => %w[Itoa FormatInt FormatUint],
  }
  PATH_OPERATION_NAMES = PATH_OPERATIONS.values.flatten.to_set

  record PathLibraries, aliases : Hash(String, String), hidden : Set(String), dots : Set(String), names : Set(String)
  @@path_libraries = Hash(UInt64, PathLibraries).new
  @@path_libraries_mutex = Mutex.new
  Noir::ExtractionResultCache.register_clearer { @@path_libraries_mutex.synchronize { @@path_libraries.clear } }

  private def path_libraries(function, source)
    key = Noir::ExtractionResultCache.source_fingerprint(source)
    Noir::ExtractionResultCache.fetch(@@path_libraries, key, @@path_libraries_mutex) do
      root = tree_root(function)
      aliases = Noir::GoCalleeExtractor.extract_import_aliases(root, source)
      hidden = Set(String).new
      dots = Set(String).new
      names = Set(String).new
      PathAST.each_named_child(root) do |decl|
        case PathAST.node_type(decl)
        when "import_declaration"
          PathAST.walk(decl) do |spec|
            next unless PathAST.node_type(spec) == "import_spec"
            name = Noir::GoBinding.node_field(spec, "name", source)
            path = PathAST.field(spec, "path").try { |node| decode_string_literal(node, source) }
            next unless path
            hidden << path.rpartition('/').last if name && name != path.rpartition('/').last
            dots << path if name == "."
          end
        when "function_declaration", "type_declaration", "var_declaration", "const_declaration"
          if PathAST.node_type(decl) == "function_declaration"
            names << Noir::GoBinding.node_field(decl, "name", source)
          else
            PathAST.each_named_child(decl) do |spec|
              PathAST.each_named_child(spec) do |id|
                names << PathAST.node_text(id, source) if PathAST.node_type(id).in?("identifier", "type_identifier") && PathAST.field(spec, "type").try(&.id) != id.id
              end
            end
          end
        end
      end
      PathLibraries.new(aliases, hidden, dots, names)
    end
  end

  private def path_operation?(package, name)
    PATH_OPERATIONS[package]?.try(&.includes?(name)) || false
  end

  # Source fragments may omit imports. An explicit alias or a nearer local
  # always takes precedence over the conventional package spelling.
  private def path_library(function, source, name) : String?
    return unless PATH_OPERATION_NAMES.includes?(name)
    libraries = path_libraries(function, source)
    receiver = PathAST.field(function, "operand")
    if receiver.nil?
      return if lexical_binding(function, name, source) || libraries.names.includes?(name)
      candidates = libraries.dots.select { |package| path_operation?(package, name) }
      return candidates.first if candidates.size == 1
      return if candidates.size > 1
      return "fmt" if name == "Sprintf" && !libraries.hidden.includes?("fmt")
      return
    end
    return unless PathAST.node_type(receiver) == "identifier"
    qualifier = PathAST.node_text(receiver, source)
    imported = libraries.aliases[qualifier]?
    return if !imported && libraries.hidden.includes?(qualifier)
    package = imported || qualifier
    package = "net/url" if !imported && qualifier == "url"
    return unless path_operation?(package, name)
    return if lexical_binding(receiver, qualifier, source) || libraries.names.includes?(qualifier)
    package
  end

  private def path_call(package, name, args, source, values, depth) : String?
    return sprintf_format(args, source, values, depth) if package == "fmt" && name == "Sprintf"
    return strconv_call(name, args, source) if package == "strconv"
    if package == "strings" && name == "Join"
      return string_slice_join(args, source, values, depth)
    end
    if package == "strings" && name.in?("Repeat", "Replace", "ReplaceAll")
      return string_count_call(name, args, source, values, depth)
    end

    parts = [] of String
    PathAST.each_named_arg(args) do |arg|
      parts << (string_expr_text(arg, source, values, depth + 1) || return)
    end
    case {package, name}
    when {"fmt", "Sprint"}
      parts.join unless parts.empty?
    when {"path", "Join"}
      joined = parts.reject!(&.empty?).join('/')
      joined.empty? ? joined : Path.posix(joined).normalize.to_s
    when {"path", "Clean"}
      return unless parts.size == 1
      parts[0].empty? ? "." : Path.posix(parts[0]).normalize.to_s
    when {"path", "Base"}
      return unless parts.size == 1
      return "." if parts[0].empty?
      stripped = parts[0].rstrip('/')
      stripped.empty? ? "/" : stripped.rpartition('/').last
    when {"path", "Dir"}
      return unless parts.size == 1
      head, slash, _ = parts[0].rpartition('/')
      return "." if slash.empty?
      head.empty? ? "/" : Path.posix(head).normalize.to_s
    when {"path", "Ext"}
      return unless parts.size == 1
      basename = parts[0].rpartition('/').last
      dot = basename.rindex('.')
      dot ? basename[dot..] : ""
    when {"net/url", "PathEscape"}, {"net/url", "QueryEscape"}
      return unless parts.size == 1
      url_path_escape(parts[0], name == "QueryEscape")
    when {"strings", "TrimPrefix"}
      parts[0].lchop(parts[1]) if parts.size == 2
    when {"strings", "TrimSuffix"}
      parts[0].rchop(parts[1]) if parts.size == 2
    when {"strings", "TrimSpace"}
      parts[0].strip(GO_SPACE) if parts.size == 1 && parts[0].valid_encoding?
    when {"strings", "Trim"}
      parts[0].strip(parts[1]) if parts.size == 2 && parts.all?(&.valid_encoding?)
    when {"strings", "TrimLeft"}
      parts[0].lstrip(parts[1]) if parts.size == 2 && parts.all?(&.valid_encoding?)
    when {"strings", "TrimRight"}
      parts[0].rstrip(parts[1]) if parts.size == 2 && parts.all?(&.valid_encoding?)
    when {"strings", "ToLower"}
      parts[0].downcase if parts.size == 1 && parts[0].ascii_only?
    when {"strings", "ToUpper"}, {"strings", "ToTitle"}
      parts[0].upcase if parts.size == 1 && parts[0].ascii_only?
    end
  end

  private def strconv_call(name, args, source) : String?
    nodes = [] of LibTreeSitter::TSNode
    PathAST.each_named_arg(args) { |node| nodes << node }
    return unless nodes.size == (name == "Itoa" ? 1 : 2)
    base = name == "Itoa" ? 10_i64 : (static_integer(nodes[1], source) || return)
    return unless 2 <= base <= 36
    if name == "FormatUint"
      node = PathAST.unwrap_expression(nodes[0])
      return unless PathAST.node_type(node) == "int_literal"
      text = PathAST.node_text(node, source)
      value = text.to_u64?(underscore: true, prefix: true, leading_zero_is_octal: text.bytesize > 1) || return
    else
      value = static_integer(nodes[0], source) || return
    end
    value.to_s(base.to_i)
  end

  private def url_path_escape(value, query) : String?
    safe = ->(byte : UInt8) { URI.unreserved?(byte) || (!query && ":@&=+$".to_slice.includes?(byte)) }
    extra = value.to_slice.count { |byte| !safe.call(byte) && !(query && byte == 32) }
    return if value.bytesize.to_i64 + extra.to_i64 * 2 > MAX_STATIC_STRING_BYTES
    String.build do |io|
      URI.encode(value, io, space_to_plus: query) { |byte| safe.call(byte) }
    end
  end

  private def builtin_string_call(function, args, source, values, depth) : String?
    return unless PathAST.node_type(function) == "identifier" && PathAST.node_text(function, source) == "string"
    return if lexical_binding(function, "string", source) || path_libraries(function, source).names.includes?("string")
    return unless PathAST.named_arg_count(args) == 1
    arg = PathAST.first_named_arg(args) || return
    if value = string_expr_text(arg, source, values, depth + 1)
      return value
    end
    if number = static_integer(arg, source)
      return "\ufffd" if number < 0 || number > 0x10ffff || (0xd800..0xdfff).includes?(number)
      return number.to_i.chr.to_s
    end
    literal = PathAST.unwrap_expression(arg)
    return unless PathAST.node_type(literal) == "composite_literal"
    type = PathAST.field(literal, "type") || return
    return unless PathAST.node_type(type) == "slice_type" && Noir::GoBinding.node_field(type, "element", source).in?("byte", "uint8")
    body = PathAST.field(literal, "body") || return
    return if PathAST.named_arg_count(body) > MAX_STATIC_STRING_BYTES
    String.build do |io|
      PathAST.each_named_arg(body) do |item|
        return unless PathAST.node_type(item) == "literal_element"
        node = PathAST.first_named_arg(item) || return
        number = static_integer(node, source) || return
        return unless 0 <= number <= 255
        io.write_byte(number.to_u8)
      end
    end
  end

  private def static_integer(node, source, depth = 0) : Int64?
    return if depth > 16
    node = PathAST.unwrap_expression(node)
    case PathAST.node_type(node)
    when "int_literal"
      text = PathAST.node_text(node, source)
      text.to_i64?(underscore: true, prefix: true, leading_zero_is_octal: text.bytesize > 1)
    when "unary_expression"
      operator = Noir::GoBinding.node_field(node, "operator", source)
      return unless operator.in?("+", "-")
      operand = PathAST.field(node, "operand") || return
      value = static_integer(operand, source, depth + 1) || return
      operator == "-" ? -value : value
    end
  end

  private def string_count_call(name, args, source, values, depth) : String?
    nodes = [] of LibTreeSitter::TSNode
    PathAST.each_named_arg(args) { |node| nodes << node }
    expected = name == "Repeat" ? 2 : (name == "Replace" ? 4 : 3)
    return unless nodes.size == expected
    value = string_expr_text(nodes[0], source, values, depth + 1) || return
    return if value.bytesize > MAX_STATIC_STRING_BYTES
    if name == "Repeat"
      count = static_integer(nodes[1], source) || return
      return if count < 0
      return "" if value.empty?
      return if count > MAX_STATIC_STRING_BYTES // value.bytesize
      return value * count.to_i
    end
    old = string_expr_text(nodes[1], source, values, depth + 1) || return
    replacement = string_expr_text(nodes[2], source, values, depth + 1) || return
    count = name == "Replace" ? (static_integer(nodes[3], source) || return) : -1_i64
    return value if count == 0 || old == replacement
    positions = [] of Int32
    if old.empty?
      return unless value.valid_encoding?
      offset = 0
      value.each_char do |char|
        break if count >= 0 && positions.size >= count
        positions << offset
        offset += char.bytesize
      end
      positions << value.bytesize if count < 0 || positions.size < count
    else
      offset = 0
      while position = value.byte_index(old, offset)
        break if count >= 0 && positions.size >= count
        positions << position
        offset = position + old.bytesize
      end
    end
    return value if positions.empty?
    bytes = value.bytesize.to_i64 + (replacement.bytesize.to_i64 - old.bytesize) * positions.size
    return if bytes > MAX_STATIC_STRING_BYTES
    String.build(bytes.to_i) do |io|
      offset = 0
      positions.each do |match_offset|
        io << value.byte_slice(offset, match_offset - offset) << replacement
        offset = match_offset + old.bytesize
      end
      io << value.byte_slice(offset)
    end
  end

  # A keyed element changes the slice layout. Require positional elements
  # and a known separator so a missing element cannot collapse the path.
  private def string_slice_join(args, source, values, depth) : String?
    return unless PathAST.named_arg_count(args) == 2
    parts = [] of String
    first = true
    PathAST.each_named_arg(args) do |arg|
      unless first
        separator = string_expr_text(arg, source, values, depth + 1) || return
        return if parts.size > 1 && separator.bytesize.to_i64 * (parts.size - 1) + parts.sum(0_i64, &.bytesize) > 65536
        return parts.join(separator)
      end
      first = false
      literal = PathAST.unwrap_expression(arg)
      return unless PathAST.node_type(literal) == "composite_literal"
      type = PathAST.field(literal, "type") || return
      return unless PathAST.node_type(type) == "slice_type" && Noir::GoBinding.node_field(type, "element", source) == "string"
      body = PathAST.field(literal, "body") || return
      PathAST.each_named_arg(body) do |item|
        return unless PathAST.node_type(item) == "literal_element"
        expr = PathAST.first_named_arg(item) || return
        parts << (string_expr_text(expr, source, values, depth + 1) || return)
      end
    end
    nil
  end

  # Only fold formats with a known representation. In particular, Go
  # prints diagnostics for wrong argument types and missing arguments.
  # Limit padding and output size for generated source.
  SPRINTF_VERB = /\G%([#+\- 0]*)([0-9]*)(\.[0-9]+)?(?:\[([0-9]+)\])?([vTtbcdoOqxXeEfFgGspU])/

  private def sprintf_format(args, source, values, depth) : String?
    nodes = [] of LibTreeSitter::TSNode
    PathAST.each_named_arg(args) { |arg| nodes << arg }
    format_node = nodes.shift? || return
    format = string_expr_text(format_node, source, values, depth + 1)
    return unless format && format.bytesize <= 65536 && format.includes?('/') && format.valid_encoding?
    seen = Hash(String, Int32).new
    slot = 0
    indexed = false
    offset = 0
    String.build do |io|
      while start = format.byte_index('%', offset)
        io << format.byte_slice(offset, start - offset)
        if format.to_slice[start + 1]? == '%'.ord
          io << '%'
          offset = start + 2
          next
        end
        match = SPRINTF_VERB.match_at_byte_index(format, start) || return
        if index = match[4]?
          number = index.to_i? || return
          return unless number > 0
          slot = number - 1
          indexed = true
        end
        node = nodes[slot]? || return
        width = match[2].empty? ? 0 : (match[2].to_i? || return)
        return if width > 256
        value = sprintf_slot(node, match[5], source, values, depth, seen) || return
        unless value.includes?(UNREAD_PREFIX)
          return if match[3]? || !match[1].in?("", "0")
          value = value.rjust(width, match[1].empty? ? ' ' : '0') if width > 0
        end
        io << value
        return if io.bytesize > 65536
        slot += 1
        offset = match.byte_end(0)
      end
      return unless indexed || slot == nodes.size
      io << format.byte_slice(offset)
      return if io.bytesize > 65536
    end
  end

  private def sprintf_slot(node, verb, source, values, depth, seen) : String?
    node = PathAST.unwrap_expression(node)
    if text = string_expr_text(node, source, values, depth + 1)
      return text if verb.in?("s", "v")
      return
    end
    case PathAST.node_type(node)
    when "int_literal"
      base = case verb
             when "v", "d" then 10
             when "x", "X" then 16
             when "b"      then 2
             when "o"      then 8
             else               return
             end
      literal = PathAST.node_text(node, source)
      number = literal.to_i64?(underscore: true, prefix: true, leading_zero_is_octal: literal.bytesize > 1) || return
      return number.to_s(base, upcase: verb == "X")
    when "true", "false"
      return PathAST.node_text(node, source) if verb.in?("t", "v")
      return
    when "float_literal", "imaginary_literal", "rune_literal", "nil"
      return
    end
    name = safe_placeholder(placeholder_name(node, source))
    n = seen[name]?
    seen[name] = (n || 0) + 1
    "{#{n ? "#{name}#{n + 1}" : name}}#{UNREAD_PREFIX}"
  end
end
