# Static route expressions shared by verb, method-first and group calls.
module Noir::TreeSitterGoRouteExtractor
  alias PathAST = Noir::TreeSitter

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
    case package
    when "fmt"     then name.in?("Sprint", "Sprintf")
    when "path"    then name.in?("Join", "Clean")
    when "strings" then name.in?("Join", "TrimPrefix", "TrimSuffix", "TrimSpace", "ToLower", "ToUpper")
    else                false
    end
  end

  # Source fragments may omit imports. An explicit alias or a nearer local
  # always takes precedence over the conventional package spelling.
  private def path_library(function, source, name) : String?
    case name
    when "Join", "Clean", "Sprint", "Sprintf", "TrimPrefix", "TrimSuffix", "TrimSpace", "ToLower", "ToUpper"
    else
      return
    end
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
    return unless path_operation?(package, name)
    return if lexical_binding(receiver, qualifier, source) || libraries.names.includes?(qualifier)
    package
  end

  private def path_call(package, name, args, source, values, depth) : String?
    return sprintf_format(args, source, values, depth) if package == "fmt" && name == "Sprintf"
    if package == "strings" && name == "Join"
      return string_slice_join(args, source, values, depth)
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
    when {"strings", "TrimPrefix"}
      parts[0].lchop(parts[1]) if parts.size == 2
    when {"strings", "TrimSuffix"}
      parts[0].rchop(parts[1]) if parts.size == 2
    when {"strings", "TrimSpace"}
      parts[0].strip if parts.size == 1
    when {"strings", "ToLower"}
      parts[0].downcase if parts.size == 1 && parts[0].ascii_only?
    when {"strings", "ToUpper"}
      parts[0].upcase if parts.size == 1 && parts[0].ascii_only?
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
      return unless PathAST.node_type(literal) == "composite_literal" && Noir::GoBinding.node_field(literal, "type", source) == "[]string"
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
