require "../../../models/detector"
require "../../../utils/c_comments"
require "../../../utils/json"

module Detector::Javascript
  class Remix < Detector
    detector_for "js_remix",
      extensions: %w[.js .mjs .cjs .jsx .ts .tsx],
      basenames: %w[package.json]

    CONFIG_BASENAMES  = %w[remix.config.js remix.config.ts remix.config.mjs remix.config.cjs]
    SOURCE_EXTENSIONS = %w[.ts .tsx .js .jsx .mjs .cjs]
    DEPENDENCY_KEYS   = %w[dependencies devDependencies peerDependencies]

    # Remix v2's own packages. The `@remix-run/` scope alone is not a Remix
    # app: React Router and Remix 3 publish utilities under it
    # (`@remix-run/node-fetch-server`, `@remix-run/router`), and React
    # Router v7 apps that pull one in read as Remix.
    PACKAGE_NAME_RE = /\A@remix-run\/(?:dev|react|node|serve|server-runtime|cloudflare|cloudflare-pages|cloudflare-workers|deno|express|architect)\z/
    IMPORT_MARKER   = /(?:from\s+|require\s*\(\s*|import\s*\(\s*)['"]@remix-run\/(?:dev|react|node|serve|server-runtime|cloudflare|cloudflare-pages|cloudflare-workers|deno|express|architect)(?:\/[^'"]*)?['"]/

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # Remix project markers — `remix.config.{js,ts,mjs,cjs}`.
      return true if CONFIG_BASENAMES.includes?(base)
      return false unless file_contents.includes?("@remix-run/")

      if base == "package.json"
        root = json_any?(file_contents).try(&.as_h?) || return false
        return DEPENDENCY_KEYS.any? do |section|
          deps = root[section]?.try(&.as_h?) || next false
          deps.each_key.any?(&.matches?(PACKAGE_NAME_RE))
        end
      end

      return false unless SOURCE_EXTENSIONS.includes?(File.extname(filename))
      return false unless content_matches?(file_contents, IMPORT_MARKER)

      stripped = Noir::CComments.strip(file_contents, quotes: %("'), raw_quotes: "`")
      content_matches?(stripped, IMPORT_MARKER)
    end
  end
end
