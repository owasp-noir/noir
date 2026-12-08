require "../../../models/detector"
require "../../../utils/c_comments"
require "../../../utils/json"

module Detector::Javascript
  class Elysia < Detector
    detector_for "js_elysia",
      extensions: %w[.js .mjs .cjs .jsx .ts .mts .cts .tsx],
      basenames: %w[package.json]

    PACKAGE_MARKER          = /"elysia"\s*:/
    RUNTIME_DEPENDENCY_KEYS = %w[dependencies peerDependencies]
    SOURCE_MARKERS          = Regex.union(
      "from 'elysia'", "from \"elysia\"",
      "require('elysia')", "require(\"elysia\")",
    )
    SOURCE_EXTENSIONS = %w[.js .mjs .cjs .jsx .ts .mts .cts .tsx]

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # `package.json` listing elysia as a runtime dependency.
      if base == "package.json"
        return false unless content_matches?(file_contents, PACKAGE_MARKER)
        root = json_any?(file_contents).try(&.as_h?) || return false
        return RUNTIME_DEPENDENCY_KEYS.any? do |key|
          root[key]?.try(&.as_h?).try(&.has_key?("elysia")) || false
        end
      end

      # Source-side markers — Elysia handlers always import from
      # `elysia`. Bun's TS-first toolchain means `.ts` is the
      # dominant extension; `.js` / `.mjs` are also valid.
      return false unless SOURCE_EXTENSIONS.includes?(File.extname(filename))

      # Necessary condition for every marker below, which all spell `elysia`
      # literally; a memchr scan is far cheaper than the alternation regex.
      return false unless file_contents.includes?("elysia")
      return false unless content_matches?(file_contents, SOURCE_MARKERS)

      stripped = Noir::CComments.strip(file_contents, quotes: %("'), raw_quotes: "`")
      content_matches?(stripped, SOURCE_MARKERS)
    end
  end
end
