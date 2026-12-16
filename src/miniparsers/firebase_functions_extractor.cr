require "./js_route_extractor"

module Noir
  # Firebase / Cloud Functions HTTPS functions declared with
  # `firebase-functions`: v1 `functions.https.onRequest(...)` /
  # `.onCall(...)` (optionally behind `.region(...)` / `.runWith(...)`) and
  # v2 `onRequest(...)` / `onCall(...)` from `firebase-functions/v2/https`.
  # The deployed function is named after its export, so the export name is
  # the route.
  module FirebaseFunctionsExtractor
    extend self

    # `kind` is the trigger: `onRequest`, `onCall` or `onCallGenkit`.
    # `args` is the call's argument text, handler included.
    record Trigger, name : String, kind : String, args : String, line : Int32

    # `exports.api =` / `module.exports.api =` / `export const api: T =`,
    # then a call chain ending in the trigger. Chain segments may carry one
    # level of nested parens: `.region(defineString("REGION"))`.
    EXPORT        = /(?:\b(?:module\.)?exports\.([A-Za-z_$][\w$]*)|\bexport\s+(?:const|let|var)\s+([A-Za-z_$][\w$]*)(?:\s*:[^=;\n]+)?)\s*=\s*(?:[A-Za-z_$][\w$]*(?:\s*\([^()]*(?:\([^()]*\)[^()]*)*\))?\s*\.\s*)*(onRequest|onCall|onCallGenkit)\s*\(/
    NAMED_EXPORT  = /\bexport\s*\{([^}]+)\}(?!\s*from\b)/
    EXPORT_NAME   = /\A\s*([A-Za-z_$][\w$]*)(?:\s+as\s+([A-Za-z_$][\w$]*))?\s*\z/
    LOCAL_TRIGGER = /\b(?:const|let|var)\s+([A-Za-z_$][\w$]*)(?:\s*:[^=;\n]+)?\s*=\s*(?:[A-Za-z_$][\w$]*(?:\s*\([^()]*(?:\([^()]*\)[^()]*)*\))?\s*\.\s*)*(onRequest|onCall|onCallGenkit)\s*\(/

    def extract(content : String) : Array(Trigger)
      return [] of Trigger unless content.includes?("firebase-functions")

      code = JSRouteExtractor.strip_js_comments(content)
      triggers = [] of Trigger
      # Byte offsets throughout: char-indexed matching and slicing rescan
      # the file per trigger once it holds one non-ASCII char.
      offsets = JSRouteExtractor::ByteOffsets.new(code)
      code.scan(EXPORT) do |m|
        open = m.byte_end(0) - 1
        close = JSLiteralScanner.find_matching_paren_at_byte(code, open) || next
        name = m[1]? || m[2]
        triggers << Trigger.new(name, m[3], code.byte_slice(open + 1, close - open - 1), offsets.line(m.byte_begin(0)))
      end

      # `const local = onRequest(...); export { local as publicName };`
      # is common in ESM modules. Only scan local declarations when a named
      # export exists; unexported triggers are not deployed HTTP functions.
      return triggers unless code.matches?(NAMED_EXPORT)

      visible = JSLiteralScanner.blank_literals(code)
      exported_names = {} of String => Array(String)
      visible.scan(NAMED_EXPORT) do |export_match|
        export_match[1].split(',').each do |entry|
          next unless name_match = entry.match(EXPORT_NAME)
          (exported_names[name_match[1]] ||= [] of String) << (name_match[2]? || name_match[1])
        end
      end

      seen = triggers.map { |trigger| {trigger.name, trigger.line} }.to_set
      code.scan(LOCAL_TRIGGER) do |m|
        next if visible.to_slice[m.byte_begin(0)] == ' '.ord.to_u8
        names = exported_names[m[1]]? || next
        open = m.byte_end(0) - 1
        close = JSLiteralScanner.find_matching_paren_at_byte(code, open) || next
        line = offsets.line(m.byte_begin(0))
        args = code.byte_slice(open + 1, close - open - 1)
        names.each do |name|
          triggers << Trigger.new(name, m[2], args, line) if seen.add?({name, line})
        end
      end
      triggers
    end
  end
end
