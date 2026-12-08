require "../../../models/detector"
require "../../../utils/c_comments"
require "../../../utils/json"

module Detector::Javascript
  class Nextjs < Detector
    detector_for "js_nextjs",
      extensions: %w[.js .mjs .cjs .jsx .ts .tsx],
      basenames: %w[package.json]

    CONFIG_BASENAMES     = %w[next.config.js next.config.ts next.config.mjs next.config.cjs]
    ROUTE_BASENAMES      = %w[route.js route.ts route.jsx route.tsx route.mjs route.cjs]
    SOURCE_EXTENSIONS    = %w[.js .jsx .ts .tsx .mjs .cjs]
    PACKAGE_MARKER       = /"next"\s*:/
    PACKAGE_DEP_SECTIONS = %w[dependencies peerDependencies]

    # Single-pass union of the four Next.js import forms (`require("next")`,
    # `require("next/...")`, `from "next"`, `from "next/..."`) — previously
    # four separate whole-file scans per JS/TS source.
    NEXT_IMPORT = /require\(['"]next(?:\/[^'"]+)?['"]\)|from\s+['"]next(?:\/[^'"]+)?['"]/

    # The named HTTP-verb export an App Router `route.{js,ts}` must declare
    # to serve anything, in the forms Next.js accepts: `export async
    # function GET`, `export const POST = ...`, `export { GET }`, and the
    # destructured `export const { POST } = serve(...)` a handler factory
    # returns. Excludes plain primitive constants like `export const GET = "GET"`.
    ROUTE_HANDLER_EXPORT = /\bexport\s+(?:(?:async\s+)?function\s+(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\b|(?:const|let|var)\s+\{?\s*(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\b(?![ \t]*=[ \t]*['"\d])|\{\s*(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\b)/

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # Check for Next.js config files by exact basename so `i18next.config.js`
      # does not match `next.config.js`.
      return true if CONFIG_BASENAMES.includes?(base)

      # Check package.json containing "next" in runtime dependencies.
      if base == "package.json"
        return false unless content_matches?(file_contents, PACKAGE_MARKER)
        root = json_any?(file_contents).try(&.as_h?) || return false
        return PACKAGE_DEP_SECTIONS.any? do |section|
          root[section]?.try(&.as_h?).try(&.has_key?("next")) || false
        end
      end

      return false unless SOURCE_EXTENSIONS.includes?(File.extname(filename))
      relative = base_relative_path(filename)

      # Pages Router API routes: /pages/api/**/*.{js,ts,jsx,tsx,mjs,cjs}
      #
      # Path alone isn't enough — Astro / SvelteKit / etc. can have
      # files under `src/pages/api/` that aren't Next.js. Require a
      # Next.js-specific content signal (`next` import or one of the
      # Next.js API request/response type names) so the same file
      # layout in another framework doesn't misidentify the project.
      if (relative.includes?("/pages/api/") || relative.starts_with?("pages/api/")) &&
         next_js_content_signal?(file_contents)
        return true
      end

      # App Router route handlers: /app/**/route.{js,ts}
      #
      # `app` is an ordinary directory name — the project's own documented
      # Docker command mounts the repo at `-w /app` — so this matches the
      # base-relative path, and demands a content signal the same way the
      # Pages Router branch above does. A bare `route.ts` under some
      # `app/` directory is not on its own a Next.js marker; a route
      # handler additionally exports a named HTTP verb or speaks to the
      # `Next*` request/response types.
      if (relative.includes?("/app/") || relative.starts_with?("app/")) &&
         ROUTE_BASENAMES.includes?(base) &&
         (next_js_content_signal?(file_contents) ||
         content_matches?(file_contents, ROUTE_HANDLER_EXPORT))
        return true
      end

      # Next.js imports in JS/TS source files (ignoring comments).
      if content_matches?(file_contents, NEXT_IMPORT)
        stripped = Noir::CComments.strip(file_contents, quotes: %("'), raw_quotes: "`")
        return content_matches?(stripped, NEXT_IMPORT)
      end

      false
    end

    private def next_js_content_signal?(content : String) : Bool
      content.includes?("from \"next\"") ||
        content.includes?("from 'next'") ||
        content.includes?("from \"next/") ||
        content.includes?("from 'next/") ||
        content.includes?("require(\"next\")") ||
        content.includes?("require('next')") ||
        content.includes?("require(\"next/") ||
        content.includes?("require('next/") ||
        content.includes?("NextApiRequest") ||
        content.includes?("NextApiResponse") ||
        content.includes?("NextRequest") ||
        content.includes?("NextResponse")
    end
  end
end
