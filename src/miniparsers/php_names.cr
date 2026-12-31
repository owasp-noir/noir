require "../minilexers/php_lexer"
require "../utils/char_offsets"

# Class-name resolution shared by the PHP analyzers and miniparsers.
module Noir::PhpNames
  extend self

  # Short name (or alias) => FQCN for every `use` import in `content`.
  def imports(content : String) : Hash(String, String)
    imports = {} of String => String
    return imports unless content.matches?(/\buse\b/i)
    chars = nil.as(Array(Char)?)
    offsets = nil.as(CharOffsets?)
    namespace_opens = Set(Int32).new
    if plain = plain_import_code(content)
      content = plain
    else
      lexer = PhpLexer.new(content, php_mode: !content.includes?("<?"))
      chars = lexer.masked
      content = chars.join
      offsets = CharOffsets.new(content) unless content.ascii_only?
      content.scan(/\bnamespace\s*(?:[\w\\\x{80}-\x{10ffff}]+\s*)?\{/i) do |match|
        namespace_opens << (offsets ? offsets.end(match) : match.byte_end(0)) - 1
      end
    end
    scopes = [] of Bool
    blocked = 0
    cursor = 0
    content.scan(/(?:\A|(?<=[;\n{}]))\s*use\s+(?:((?:[A-Za-z_\\]|[^\x00-\x7f])(?:[\w\\]|[^\x00-\x7f])*)(?:\s+as\s+((?:[A-Za-z_]|[^\x00-\x7f])(?:\w|[^\x00-\x7f])*))?\s*;|((?:[^;{}]|\{[^{}]*\})+);)/i) do |declaration|
      if chars
        start = offsets ? offsets.begin(declaration) : declaration.byte_begin(0)
        while cursor < start
          case chars[cursor]
          when '{'
            allowed = namespace_opens.includes?(cursor)
            scopes << allowed
            blocked += 1 unless allowed
          when '}'
            blocked -= 1 if scopes.pop? == false
          end
          cursor += 1
        end
      end
      next if blocked > 0
      if name = declaration[1]?
        imports[declaration[2]? || short_name(name)] = name
        next
      end
      # A comma separates imports only outside a grouped prefix.
      first = 0
      depth = 0
      body = declaration[3]
      body.each_char_with_index do |char, index|
        depth += 1 if char == '{'
        depth -= 1 if char == '}'
        if char == ',' && depth == 0
          import_entry(imports, body[first...index])
          first = index + 1
        end
      end
      import_entry(imports, body[first..])
    end

    imports
  end

  # Headers without strings, comments, markup or blocks cannot contain an
  # inert use or a trait inclusion. Avoid a character buffer for this case.
  private def plain_import_code(content : String) : String?
    if content.byte_slice(0, 5).compare("<?php", case_insensitive: true) == 0
      after = content.byte_at?(5)
      return if after && !after.unsafe_chr.ascii_whitespace?
      content = content.byte_slice(5)
    end
    return if content.matches?(/['"`\/#\{\}<>?]/)
    content
  end

  private def import_entry(imports : Hash(String, String), entry : String, prefix : String = "") : Nil
    entry = entry.strip
    if open = entry.index('{')
      base = entry[0...open].strip
      return unless base.ends_with?('\\') && (close = entry.rindex('}'))
      entry[(open + 1)...close].split(',').each { |part| import_entry(imports, part, base) }
      return
    end
    match = entry.match(/\A((?:[A-Za-z_\\]|[^\x00-\x7f])(?:[\w\\]|[^\x00-\x7f])*)(?:\s+as\s+((?:[A-Za-z_]|[^\x00-\x7f])(?:\w|[^\x00-\x7f])*))?\z/i) || return
    fqcn = prefix + match[1]
    short = match[2]? || short_name(match[1])
    imports[short] = fqcn unless short.empty?
  end

  private def short_name(name : String) : String
    if separator = name.to_slice.rindex(92_u8)
      name.byte_slice(separator + 1)
    else
      name
    end
  end

  # `ref` as a fully-qualified class name, resolved through `imports` and
  # the file's `namespace` the way PHP resolves a class reference.
  def qualify(ref : String, imports : Hash(String, String), namespace : String?) : String
    return ref.lchop('\\') if ref.starts_with?('\\')
    if ref.byte_slice(0, 10).compare("namespace\\", case_insensitive: true) == 0
      local = ref.byte_slice(10)
      return namespace && !namespace.empty? ? "#{namespace}\\#{local}" : local
    end
    head, _, rest = ref.partition('\\')
    if mapped = imports[head]? || imports.find { |key, _| key.compare(head, case_insensitive: true, options: :ascii) == 0 }.try(&.[1])
      mapped = mapped.lchop('\\')
      return rest.empty? ? mapped : "#{mapped}\\#{rest}"
    end
    namespace && !namespace.empty? ? "#{namespace}\\#{ref}" : ref
  end
end
