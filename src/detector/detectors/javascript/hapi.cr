require "../../../models/detector"
require "../../../utils/c_comments"

module Detector::Javascript
  class Hapi < Detector
    detector_for "js_hapi", extensions: %w[.js .mjs .cjs .ts .mts .cts], basenames: %w[package.json]

    SOURCE_EXTENSIONS = %w[.js .mjs .cjs .ts .mts .cts]
    MARKERS           = Regex.union(
      "require('@hapi/hapi')", "require(\"@hapi/hapi\")",
      "from '@hapi/hapi'", "from \"@hapi/hapi\"",
      "require('hapi')", "require(\"hapi\")",
      "from 'hapi'", "from \"hapi\"",
    )
    # A Glue or haute-couture app never imports hapi in code; its
    # package.json still depends on it at runtime (not as a dev tool).
    PACKAGE_MARKER          = /"(?:@hapi\/hapi|hapi)"\s*:/
    RUNTIME_DEPENDENCY_KEYS = %w[dependencies peerDependencies]

    def detect(filename : String, file_contents : String) : Bool
      if File.basename(filename) == "package.json"
        return false unless content_matches?(file_contents, PACKAGE_MARKER)
        deps = JSON.parse(file_contents).as_h? || return false
        return RUNTIME_DEPENDENCY_KEYS.any? do |key|
          deps[key]?.try(&.as_h?).try { |h| h.has_key?("hapi") || h.has_key?("@hapi/hapi") } || false
        end
      end
      return false unless SOURCE_EXTENSIONS.includes?(File.extname(filename))
      # Necessary condition for every marker below, which all spell `hapi`
      # literally; a memchr scan is far cheaper than the alternation regex.
      return false unless file_contents.includes?("hapi")
      return false unless content_matches?(file_contents, MARKERS)

      stripped = Noir::CComments.strip(file_contents, quotes: %("'), raw_quotes: "`")
      content_matches?(stripped, MARKERS)
    rescue JSON::ParseException
      false
    end
  end
end
