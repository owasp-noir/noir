require "../minilexers/php_lexer"

# Class-name resolution shared by the PHP analyzers and miniparsers.
module Noir::PhpNames
  extend self

  # Short name (or alias) => FQCN for every `use` import in `content`.
  def imports(content : String) : Hash(String, String)
    imports = {} of String => String
    content = PhpLexer.new(content, php_mode: !content.includes?("<?")).masked.join

    # Plain imports: `use App\Http\Controllers\FooController;` (optional alias).
    content.scan(/(?:\A|(?<=[;\n{]))\s*use\s+([^;{}]+);/i) do |declaration|
      declaration[1].split(',').each do |entry|
        next unless match = entry.strip.match(/\A((?:[A-Za-z_\\]|[^\x00-\x7f])(?:[\w\\]|[^\x00-\x7f])*)(?:\s+as\s+((?:[A-Za-z_]|[^\x00-\x7f])(?:\w|[^\x00-\x7f])*))?\z/i)
        fqcn = match[1]
        short = match[2]? || fqcn.split('\\').last
        imports[short] = fqcn unless short.empty?
      end
    end

    # Grouped imports: `use App\Http\Controllers\{FooController, BarController as Bar};`
    content.scan(/(?:\A|(?<=[;\n{]))\s*use\s+((?:[A-Za-z_\\]|[^\x00-\x7f])(?:[\w\\]|[^\x00-\x7f])*\\)\{([^}]+)\}/i) do |match|
      prefix = match[1]
      match[2].split(',').each do |entry|
        item = entry.strip
        next if item.empty?
        next unless m = item.match(/\A((?:[A-Za-z_\\]|[^\x00-\x7f])(?:[\w\\]|[^\x00-\x7f])*)(?:\s+as\s+((?:[A-Za-z_]|[^\x00-\x7f])(?:\w|[^\x00-\x7f])*))?\z/i)
        fqcn = prefix + m[1]
        short = m[2]? || m[1].split('\\').last
        imports[short] = fqcn unless short.empty?
      end
    end

    imports
  end

  # `ref` as a fully-qualified class name, resolved through `imports` and
  # the file's `namespace` the way PHP resolves a class reference.
  def qualify(ref : String, imports : Hash(String, String), namespace : String?) : String
    return ref.lchop('\\') if ref.starts_with?('\\')
    if ref.starts_with?("namespace\\")
      local = ref.byte_slice(10)
      return namespace && !namespace.empty? ? "#{namespace}\\#{local}" : local
    end
    head, _, rest = ref.partition('\\')
    if mapped = imports[head]? || imports.find { |key, _| key.compare(head, case_insensitive: true) == 0 }.try(&.[1])
      mapped = mapped.lchop('\\')
      return rest.empty? ? mapped : "#{mapped}\\#{rest}"
    end
    namespace && !namespace.empty? ? "#{namespace}\\#{ref}" : ref
  end
end
