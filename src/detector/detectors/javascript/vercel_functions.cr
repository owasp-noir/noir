require "../../../models/detector"
require "../../../miniparsers/js_handler_table"
require "../../../utils/serverless_layout"

module Detector::Javascript
  # A Vercel Function: a Node.js module under a project's root `api/`
  # directory exporting a handler, in a Vercel project (`vercel.json` /
  # `now.json`, an `@vercel/node` / `@vercel/functions` dependency) or
  # importing those packages itself. The root anchoring and the Vercel
  # signal keep Next.js `pages/api/` and Nuxt `server/api/` out.
  class VercelFunctions < Detector
    detector_for "js_vercel_functions", path_sensitive: true

    EXTENSIONS = {".js", ".mjs", ".ts", ".tsx"}

    # Cheap gate before parsing: include aliases and CommonJS method exports.
    HANDLER_EXPORT = /(?:^|[^\w$.])export\s+default\b|(?:^|[^\w$.])module\s*\.\s*exports\s*=(?!=)|(?:^|[^\w$.])export\s+(?:(?:async\s+)?function\s+|(?:const|let|var)\s+)(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\b|(?:^|[^\w$.])export\s*\{[^}]*\b(?:default|GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\b[^}]*\}|(?:^|[^\w$.])(?:module\s*\.\s*)?exports\s*\.\s*(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s*=/m

    def applicable?(filename : String) : Bool
      return false unless EXTENSIONS.any? { |ext| filename.ends_with?(ext) }
      filename.includes?("api/") || filename.includes?("api\\")
    end

    def requires_scan_files? : Bool
      true
    end

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false if Noir::ServerlessLayout.non_handler_file?(filename)

      relative = base_relative_path(filename).gsub('\\', '/')
      root, segments = Noir::ServerlessLayout.routing_remainder(filename, relative, "api") || return false
      return false if Noir::ServerlessLayout.private_segment?(segments)
      return false unless content_matches?(file_contents, HANDLER_EXPORT)
      return false unless content_matches?(file_contents, Noir::ServerlessLayout::VERCEL_IMPORT) || Noir::ServerlessLayout.vercel_project?(root)

      handlers = Noir::JSHandlerTable.for(file_contents, filename)
      !handlers.default.nil? || Noir::JSHandlerTable::KNOWN_METHODS.any? { |method| handlers.exports.has_key?(method) }
    end
  end
end
