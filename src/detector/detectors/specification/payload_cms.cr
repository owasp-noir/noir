require "../../../models/detector"
require "../../../models/code_locator"

module Detector::Specification
  # Payload CMS generates a REST surface from its collection and global
  # configs: `/api/<slug>` for collections, `/api/globals/<slug>` for
  # globals, plus whatever `endpoints: [...]` declares.
  #
  # `CollectionConfig` / `GlobalConfig` are types exported by the
  # `payload` package and appear essentially nowhere else, which is what
  # separates a Payload config from the many unrelated TS files that also
  # carry `slug:` and `fields:` (Astro content collections, Sanity
  # schemas, Keystone lists).
  #
  # The deliberate cost is plain-JS configs with no type annotation.
  # Matching bare `slug:` + `fields:` would trip on all three of the
  # above, so that gap is accepted.
  class PayloadCms < Detector
    # Registers every collection, global and config path in `CodeLocator`.
    detector_for "payload_cms", idempotent: false

    CONFIG_EXTENSIONS = {".ts", ".tsx", ".js", ".mjs", ".cjs", ".mts", ".cts"}

    # Single combined gate, checked before anything else. This detector is
    # applicable to every JS/TS file in the tree and is non-idempotent, so
    # `detect` runs on all of them for the whole scan — and vendored
    # bundles (`compiled/*.min.js`) can be megabytes each. Running the
    # individual markers unconditionally meant three full scans per file
    # and cost ~4x the total scan time on a large TS monorepo.
    PAYLOAD_MARKER = /\bCollectionConfig\b|\bGlobalConfig\b|\bbuildConfig\s*\(/

    COLLECTION_MARKER = /\bCollectionConfig\b/
    GLOBAL_MARKER     = /\bGlobalConfig\b/
    BUILD_CONFIG      = /\bbuildConfig\s*\(/
    # `buildConfig` is a common function name (Superset's websocket config,
    # Discourse's rolldown config), so it only counts when the file imports
    # from `payload` (v3) or `payload/config` (v2).
    PAYLOAD_IMPORT = /(?:\bfrom|\brequire\s*\()\s*['"]payload(?:\/config)?['"]/

    # A config object always declares both.
    SLUG_MARKER   = /\bslug\s*:\s*['"]/
    FIELDS_MARKER = /\bfields\s*:\s*\[/

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless content_matches?(file_contents, PAYLOAD_MARKER)

      detected = false

      if content_matches?(file_contents, COLLECTION_MARKER) &&
         content_matches?(file_contents, SLUG_MARKER) && content_matches?(file_contents, FIELDS_MARKER)
        CodeLocator.instance.push(Noir::LocatorKeys::PAYLOAD_COLLECTION, filename)
        detected = true
      end

      if content_matches?(file_contents, GLOBAL_MARKER) &&
         content_matches?(file_contents, SLUG_MARKER) && content_matches?(file_contents, FIELDS_MARKER)
        CodeLocator.instance.push(Noir::LocatorKeys::PAYLOAD_GLOBAL, filename)
        detected = true
      end

      if content_matches?(file_contents, BUILD_CONFIG) && content_matches?(file_contents, PAYLOAD_IMPORT)
        CodeLocator.instance.push(Noir::LocatorKeys::PAYLOAD_CONFIG, filename)
        detected = true
      end

      detected
    end

    def applicable?(filename : String) : Bool
      base = File.basename(filename.gsub('\\', '/')).downcase
      # Declaration files carry the type without ever declaring a config,
      # and test files describe configs they do not serve. Check only the
      # basename so a parent directory containing `.test.` or `.spec.` does
      # not drop real configs beneath it.
      return false if base.ends_with?(".d.ts") || base.ends_with?(".d.mts") || base.ends_with?(".d.cts")
      return false if base.includes?(".test.") || base.includes?(".spec.")

      CONFIG_EXTENSIONS.includes?(File.extname(base))
    end
  end
end
