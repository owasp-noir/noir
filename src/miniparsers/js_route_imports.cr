require "../utils/js_literal_scanner"

module Noir::JSRouteImports
  # Match one ES import clause at a time. The default binding may be
  # followed by a named list or namespace in the same statement.
  IMPORT = /(?<![\w$.])import(?=\s|[{*])\s*(?:([A-Za-z_$][\w$]*)\s*(?:,\s*(?=[{*])|(?=from\b)))?(?:\{([^{}]*)\}|\*\s*as\s+([A-Za-z_$][\w$]*))?\s*from\s*['"]([^'"\r\n]+)['"]/
  ITEM   = /\A\s*([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?\s*\z/

  def self.each(source : String, &)
    return unless source.includes?("import")
    code = nil.as(String?)
    source.scan(IMPORT) do |m|
      mask = code ||= JSLiteralScanner.blank_literals(source)
      next unless mask.byte_at(m.byte_begin(0)) == 'i'.ord
      specifier = m[4]
      yield m[1], specifier, nil if m[1]?
      yield m[3], specifier, nil if m[3]?
      if names = m[2]?
        names.split(',').each do |item|
          entry = ITEM.match(item) || next
          exported = entry[1]
          yield entry[2]? || exported, specifier, exported == "default" ? nil : exported
        end
      end
    end
  end
end
