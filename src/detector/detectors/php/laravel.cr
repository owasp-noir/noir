require "../../../models/detector"

module Detector::Php
  class Laravel < Detector
    detector_for "php_laravel",
      extensions: %w[.php],
      basenames: %w[artisan composer.json composer.lock]

    # Bootstrap markers every real `artisan` carries: the `LARAVEL_START`
    # timestamp (Laravel 5 through 12) or the console-kernel resolution
    # that precedes it in the pre-11 skeleton. `artisan` is a common
    # enough word to need one.
    ARTISAN_BOOTSTRAP = /\bLARAVEL_START\b|Illuminate\\(?:Foundation\\Application|Contracts\\Console\\Kernel)/

    # Laravel-framework namespaces rather than standalone Illuminate components
    # (`Illuminate\Database`, `Illuminate\Support\Collection`, etc.) widely used
    # inside Slim, WordPress, and Symfony apps, or `Laravel\SerializableClosure`.
    FRAMEWORK_IMPORT_RE = /(?:^|\n|<\?php\s)[ \t]*(?:use|namespace)\s+\\?(?:Illuminate\\(?:Foundation|Http|Routing|Console|Support\\Facades)\\|Laravel\\(?!SerializableClosure\\))/

    BOOTSTRAP_APP_RE = /Illuminate\\Foundation\\Application|Laravel\\Lumen\\Application|Application::configure\s*\(/
    CONFIG_APP_RE    = /\benv\s*\(\s*['"]APP_NAME['"]|Illuminate\\|ServiceProvider\b/

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # Check for composer.json / composer.lock with Laravel framework dependency
      if base == "composer.json" || base == "composer.lock"
        return composer_dependency?(filename, file_contents, "laravel/framework")
      end

      # Laravel's extension-less console entrypoint. Compared on the
      # basename: `filename` is a path (`./artisan`, `app/artisan`), so
      # the old `filename == "artisan"` could never be true.
      if base == "artisan"
        return content_matches?(file_contents, ARTISAN_BOOTSTRAP)
      end

      return false unless Noir::FileExtension.fold(filename).ends_with?(".php")
      relative = base_relative_path(filename)

      # Route files. `routes/web.php` and `routes/api.php` are conventions
      # Slim, hand-rolled routers and plain PHP share, so the filename
      # alone proves nothing — require a Laravel routing symbol too.
      # Matched base-relative so a `routes/` directory *above* the scan
      # base cannot claim the file either.
      if (relative.includes?("/routes/web.php") || relative.starts_with?("routes/web.php") ||
         relative.includes?("/routes/api.php") || relative.starts_with?("routes/api.php")) &&
         (file_contents.includes?("Route::") || file_contents.includes?("Illuminate\\"))
        return true
      end

      if (relative.ends_with?("/bootstrap/app.php") || relative == "bootstrap/app.php") &&
         content_matches?(file_contents, BOOTSTRAP_APP_RE)
        return true
      end

      # Check for Laravel-framework namespaces in PHP files
      if content_matches?(file_contents, FRAMEWORK_IMPORT_RE)
        return true
      end

      # Check for Laravel controller structure. Base-relative for the same
      # reason as the route files above.
      if relative.includes?("/app/Http/Controllers/") &&
         (file_contents.includes?("use Illuminate\\") || file_contents.includes?("Controller"))
        return true
      end

      # Check for Laravel config/app.php with Laravel config markers (not bare prose).
      if (relative.ends_with?("/config/app.php") || relative == "config/app.php") &&
         content_matches?(file_contents, CONFIG_APP_RE)
        return true
      end

      false
    end
  end
end
