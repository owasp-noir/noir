require "../utils/js_literal_scanner"

module Noir
  # Whether a module's default export is a Fastify plugin that skips
  # encapsulation (`skip-override`). Fastify registers such a plugin on its
  # parent's context, so the `prefix` option of the `register` call (and the
  # one `@fastify/autoload` passes) does not apply to its routes:
  #
  #   const fp = require('fastify-plugin')
  #   module.exports = fp(async (f) => { f.get('/x', …) }, '5.x')   # true
  #   module.exports = fp(plugin, { encapsulate: true })             # false
  #   plugin[Symbol.for('skip-override')] = true; module.exports = plugin  # true
  #
  # `fp` must be bound to the `fastify-plugin` package in the module. The
  # options argument decides: none, a string or a literal object without
  # `encapsulate: true` skips; any other argument returns nil (unknown), as
  # does a module with no or several default exports.
  module FastifyPluginEncapsulation
    extend self

    IDENT   = %q([A-Za-z_$][\w$]*)
    PACKAGE = %q(\s*['"]fastify-plugin['"]\s*)
    # `const fp = require('fastify-plugin')`, `import fp = require(…)`, `.default`.
    REQUIRE_RE     = /(?<![\w$.])(?:const|let|var|import)\s+(#{IDENT})\s*=\s*require\s*\(#{PACKAGE}\)(?:\s*\.\s*(?:default|fastifyPlugin))?(?!\s*[.(\[])/
    DESTRUCTURE_RE = /(?<![\w$.])(?:const|let|var)\s*\{([^{}]*)\}\s*=\s*require\s*\(#{PACKAGE}\)/
    IMPORT_RE      = /(?<![\w$.])import\s+(?:(#{IDENT})\s*,?\s*)?(?:\{([^{}]*)\})?\s*from#{PACKAGE}/
    NAMED_ENTRY_RE = /\A(?:default|fastifyPlugin)(?:\s*(?::|\s+as\s+)\s*(#{IDENT}))?\z/
    # `module.exports =` / `export default`, read on the blanked text.
    EXPORT_RE = /(?<![\w$.])(?:module\s*\.\s*exports\s*=(?![=>])|export\s+default\b)/
    # The callee of a call at the export: `fp(`, `fp<Opts>(`, `require('fastify-plugin')(`.
    CALL_RE         = /\A\s*(#{IDENT})\s*(?:<[^;()]*>)?\s*\(/
    REQUIRE_CALL_RE = /\A\s*require\s*\(#{PACKAGE}\)\s*\(/
    BARE_NAME_RE    = /\A\s*(#{IDENT})\s*(?:;|\n|\z)/
    FUNCTION_RE     = /\A\s*(?:async\s+)?function\s*\*?\s*(#{IDENT})\s*\(/
    SYMBOL_RE       = /(?<![\w$.])(#{IDENT}(?:\s*\.\s*exports)?)\s*\[\s*Symbol\s*\.\s*for\s*\(\s*['"]skip-override['"]\s*\)\s*\]\s*=\s*true\b/

    # true when the default export skips override, false when it is a
    # `fastify-plugin` wrap with `encapsulate: true`, nil otherwise.
    def skip_override(content : String) : Bool?
      return unless content.includes?("fastify-plugin") || content.includes?("skip-override")
      masked = JSLiteralScanner.blank_literals(content)
      exports = [] of Int32
      masked.scan(EXPORT_RE) { |m| exports << m.byte_end(0) }
      return unless exports.size == 1
      wrappers = plugin_bindings(content, masked)
      at = exports.first
      tail = masked.byte_slice(at)
      decided = wrapped_call(content, masked, at, wrappers)
      return decided unless decided.nil?
      name = tail.match(BARE_NAME_RE).try(&.[1]) || tail.match(FUNCTION_RE).try(&.[1])
      return true if symbol_set?(content, masked, name)
      return unless name
      decls = [] of Int32
      masked.scan(/(?<![\w$.])(?:const|let|var)\s+#{Regex.escape(name)}\s*(?::[^=;]+)?=(?![=>])/) { |m| decls << m.byte_end(0) }
      return unless decls.size == 1
      wrapped_call(content, masked, decls.first, wrappers)
    end

    # Local names bound to the `fastify-plugin` function.
    private def plugin_bindings(content : String, masked : String) : Set(String)
      names = Set(String).new
      each_code_match(content, masked, REQUIRE_RE) { |m| names << m[1] }
      each_code_match(content, masked, DESTRUCTURE_RE) { |m| named_entries(m[1], names) }
      each_code_match(content, masked, IMPORT_RE) do |m|
        m[1]?.try { |default| names << default unless default == "type" }
        m[2]?.try { |list| named_entries(list, names) }
      end
      names
    end

    private def named_entries(list : String, names : Set(String))
      list.split(',').each do |entry|
        m = entry.strip.match(NAMED_ENTRY_RE) || next
        names << (m[1]? || "fastifyPlugin") unless m[0] == "default"
      end
    end

    private def each_code_match(content : String, masked : String, re : Regex, &)
      content.scan(re) do |m|
        yield m unless masked.byte_at(m.byte_begin(0)) == ' '.ord
      end
    end

    # The decision for a `fastify-plugin` call starting at byte `at`; nil
    # when no such call starts there or its options cannot be read.
    private def wrapped_call(content : String, masked : String, at : Int32, wrappers : Set(String)) : Bool?
      tail = content.byte_slice(at)
      m = tail.match(REQUIRE_CALL_RE)
      unless m
        m = masked.byte_slice(at).match(CALL_RE)
        return unless m && wrappers.includes?(m[1])
      end
      open = at + m.byte_end(0) - 1
      close = JSLiteralScanner.find_matching_paren_at_byte(masked, open) || return
      args = top_level_spans(content, masked, open + 1, close)
      options = args[1]? || return true
      options_decision(content, masked, options[0], options[1])
    end

    # The options argument between bytes `from` and `to`.
    private def options_decision(content : String, masked : String, from : Int32, to : Int32) : Bool?
      code = masked.byte_slice(from, to - from).strip
      text = content.byte_slice(from, to - from).strip
      return true if code.empty? && text.size >= 2 && text[0].in?('\'', '"', '`') && text[-1] == text[0]
      return unless code.starts_with?('{') && code.ends_with?('}')
      open = from + (masked.byte_slice(from, to - from).byte_index('{') || return)
      close = JSLiteralScanner.find_matching_brace_at_byte(masked, open) || return
      top_level_spans(content, masked, open + 1, close).each do |start, stop|
        entry = masked.byte_slice(start, stop - start).strip
        next if entry.empty?
        return if entry.starts_with?("...") || entry == "encapsulate"
        colon = entry.index(':') || next
        key = content.byte_slice(start, stop - start).strip
        key = key[0, key.index(':') || key.size].strip.strip("'\"")
        next unless key == "encapsulate"
        case entry[(colon + 1)..].strip
        when "true"  then return false
        when "false" then next
        else              return
        end
      end
      true
    end

    # Exported `name` (or `module.exports`) given `[Symbol.for('skip-override')] = true`.
    private def symbol_set?(content : String, masked : String, name : String?) : Bool
      each_code_match(content, masked, SYMBOL_RE) do |m|
        target = m[1].gsub(/\s+/, "")
        return true if target == name || target == "module.exports"
      end
      false
    end

    # Byte spans of the comma-separated parts of content[from...to] at depth
    # 0, read on the masked text; an empty part (a trailing comma) is dropped.
    private def top_level_spans(content : String, masked : String, from : Int32, to : Int32) : Array(Tuple(Int32, Int32))
      spans = [] of Tuple(Int32, Int32)
      depth = 0
      start = from
      bytes = masked.to_slice
      (from..to).each do |i|
        byte = i == to ? ','.ord.to_u8 : bytes[i]
        case byte
        when '('.ord, '['.ord, '{'.ord then depth += 1
        when ')'.ord, ']'.ord, '}'.ord then depth -= 1
        when ','.ord
          next unless depth == 0 || i == to
          spans << {start, i} unless content.byte_slice(start, i - start).strip.empty?
          start = i + 1
        end
      end
      spans
    end
  end
end
