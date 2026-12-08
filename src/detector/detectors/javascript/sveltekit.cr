require "../../../models/detector"
require "../../../utils/json"

module Detector::Javascript
  class Sveltekit < Detector
    detector_for "js_sveltekit",
      extensions: %w[.js .mjs .cjs .jsx .ts .tsx],
      basenames: %w[package.json]

    CONFIG_BASENAMES     = %w[svelte.config.js svelte.config.ts svelte.config.mjs svelte.config.cjs]
    CONFIG_KIT_MARKER    = /@sveltejs\/(?:kit|adapter-)|\bkit\s*:/
    PACKAGE_MARKER       = /"(?:@sveltejs\/kit|svelte-kit)"\s*:/
    PACKAGE_DEP_SECTIONS = %w[dependencies devDependencies peerDependencies]
    ROUTE_BASENAME_RE    = /\A\+(?:server|page(?:\.server)?)\.[cm]?[jt]s\z/

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # Plain Vite+Svelte and Astro+Svelte projects also ship `svelte.config.*`
      # (with `preprocess: vitePreprocess()`), so require a SvelteKit-specific
      # marker (`kit:` config or a `@sveltejs/kit` / `@sveltejs/adapter-*` import).
      if CONFIG_BASENAMES.includes?(base)
        return content_matches?(file_contents, CONFIG_KIT_MARKER)
      end

      # `package.json` listing the kit dependency — `@sveltejs/kit`
      # is the canonical name; the legacy `svelte-kit` form is rare
      # but harmless to also accept.
      if base == "package.json"
        return false unless content_matches?(file_contents, PACKAGE_MARKER)
        root = json_any?(file_contents).try(&.as_h?) || return false
        return PACKAGE_DEP_SECTIONS.any? do |section|
          deps = root[section]?.try(&.as_h?) || next false
          deps.has_key?("@sveltejs/kit") || deps.has_key?("svelte-kit")
        end
      end

      # `+server.{js,ts,mjs,cjs}` / `+page.{js,ts,mjs,cjs}` / `+page.server.*`
      # files under a scan-base-relative `routes/` directory pin the project as
      # SvelteKit. Excludes colocated tests such as `+server.test.ts`.
      relative = base_relative_path(filename)
      if base.matches?(ROUTE_BASENAME_RE) &&
         (relative.includes?("/routes/") || relative.starts_with?("routes/"))
        return true
      end

      false
    end
  end
end
