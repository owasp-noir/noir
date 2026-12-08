require "../../../models/detector"
require "../../../utils/json"

module Detector::Php
  class Wordpress < Detector
    detector_for "php_wordpress", extensions: %w[.php], basenames: %w[composer.json]

    # Strong, WordPress-specific source markers. Function markers require call
    # syntax and exclude `->` / `::` method calls so unrelated OOP methods
    # like `$this->get_template_directory()` do not false-positive.
    WP_SOURCE_MARKER_RE = /(?<![\w>:])(?:register_rest_route|add_shortcode|register_activation_hook|register_deactivation_hook|wp_enqueue_script|wp_enqueue_style|add_menu_page|add_submenu_page|get_template_directory|wp_insert_post|wp_get_current_user)\s*\(|\bWP_REST_(?:Server|Controller)\b/

    # Plugin / theme file headers (`Plugin Name:` / `Theme Name:`) must sit
    # inside a leading PHP comment header, not HTML labels or echo strings.
    WP_HEADER_COMMENT_RE = /\A\s*<\?php\b[\s\S]{0,4096}?\/\*[\s\S]*?^[ \t]*\*?[ \t]*(?:Plugin|Theme) Name:[ \t]*\S/m

    WP_COMPOSER_PACKAGES = %w[johnpbloch/wordpress roots/wordpress]
    WP_COMPOSER_PREFIXES = %w[wpackagist-plugin/ wpackagist-theme/]
    WP_COMPOSER_TYPES    = %w[wordpress-plugin wordpress-theme]

    # WordPress core bootstrap files. Their presence is unambiguous.
    WP_CORE_FILES = [
      "wp-config.php",
      "wp-load.php",
      "wp-settings.php",
      "wp-blog-header.php",
      "wp-cron.php",
    ]

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # composer.json referencing a WordPress distribution / packagist mirror
      if base == "composer.json"
        return wp_composer_manifest?(file_contents)
      end

      # WordPress core bootstrap files
      return true if WP_CORE_FILES.includes?(base)

      return false unless Noir::FileExtension.fold(filename).ends_with?(".php")

      # Core directory layout, matched on the scan-base-relative path so
      # the leading `/` covers a repo-root `wp-content/` too. On the
      # absolute path a checkout that merely lived under a `wp-content/`
      # directory made every `.php` file in it look like WordPress.
      relative = base_relative_path(filename)
      if relative.includes?("/wp-content/") ||
         relative.includes?("/wp-includes/") ||
         relative.includes?("/wp-admin/")
        return true
      end

      # Plugin / theme file headers in the leading docblock.
      if (file_contents.includes?("Plugin Name:") || file_contents.includes?("Theme Name:")) &&
         content_matches?(file_contents, WP_HEADER_COMMENT_RE)
        return true
      end

      # Strong WordPress source markers inside PHP files.
      return true if content_matches?(file_contents, WP_SOURCE_MARKER_RE)

      # Hook-name prefixes (`wp_ajax_`, `admin_post_`) are only
      # WordPress-specific inside an add_action() call — a bare
      # `admin_post_` substring also occurs in Symfony/Laravel route
      # names like `admin_post_edit`, so anchor to the call syntax
      # rather than matching the prefix anywhere in the file.
      content_matches?(file_contents, /(?<![\w>:])add_action\s*\(\s*['"](?:wp_ajax_|admin_post_)/)
    end

    private def wp_composer_manifest?(file_contents : String) : Bool
      return false unless file_contents.includes?("wordpress") || file_contents.includes?("wpackagist-")
      root = json_any?(file_contents).try(&.as_h?) || return false
      if (pkg_type = root["type"]?.try(&.as_s?)) && WP_COMPOSER_TYPES.includes?(pkg_type)
        return true
      end
      {"require", "require-dev"}.any? do |section|
        deps = root[section]?.try(&.as_h?) || next false
        deps.each_key.any? do |pkg|
          WP_COMPOSER_PACKAGES.includes?(pkg) || WP_COMPOSER_PREFIXES.any? { |prefix| pkg.starts_with?(prefix) }
        end
      end
    end
  end
end
