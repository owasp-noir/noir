require "../../../models/detector"
require "../../../utils/c_comments"
require "../../../utils/json"

module Detector::Javascript
  # React Router v7 framework mode (the Remix successor). Every
  # `@react-router/*` package — `dev`, `node`, `serve`, `fs-routes` — is
  # framework-mode tooling; library mode ships as plain `react-router` /
  # `react-router-dom`, which is a client-side SPA and serves no endpoints.
  class ReactRouter < Detector
    detector_for "js_react_router",
      extensions: %w[.js .mjs .cjs .jsx .ts .tsx],
      basenames: %w[package.json]

    DEPENDENCY_KEYS = %w[dependencies devDependencies peerDependencies]
    IMPORT_MARKER   = /(?:from\s+|require\s*\(\s*|import\s*\(\s*)['"]@react-router\//

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)
      return true if base.starts_with?("react-router.config.")
      return false unless file_contents.includes?("@react-router/")

      if base == "package.json"
        root = json_any?(file_contents).try(&.as_h?) || return false
        return DEPENDENCY_KEYS.any? do |section|
          deps = root[section]?.try(&.as_h?) || next false
          deps.each_key.any?(&.starts_with?("@react-router/"))
        end
      end

      return false unless content_matches?(file_contents, IMPORT_MARKER)
      stripped = Noir::CComments.strip(file_contents, quotes: %("'), raw_quotes: "`")
      content_matches?(stripped, IMPORT_MARKER)
    end
  end
end
