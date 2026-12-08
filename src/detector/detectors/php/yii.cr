require "../../../models/detector"

module Detector::Php
  class Yii < Detector
    detector_for "php_yii", extensions: %w[.php], basenames: %w[composer.json composer.lock]

    YII_CLASS_RE  = /(?:^|\n|<\?php\s)[ \t]*(?:final\s+|abstract\s+)?class\s+Yii\b/
    YII_IMPORT_RE = /(?:^|\n|<\?php\s)[ \t]*use\s+\\?(?:yii\\[^;\n]*|Yii\s*);/i
    YII_EXTEND_RE = /\bextends\s+\\?yii\\(?:web|rest)\\(?:Active)?Controller\b/i

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # Check for composer.json / composer.lock with Yii2 dependency
      if base == "composer.json" || base == "composer.lock"
        return composer_dependency?(filename, file_contents, "yiisoft/yii2")
      end

      return false unless Noir::FileExtension.fold(filename).ends_with?(".php")

      # Check for Yii2 vendor path. Scan-base-relative: a `vendor/yiisoft/`
      # directory above the base belongs to some other checkout.
      relative = base_relative_path(filename)
      if relative.includes?("/vendor/yiisoft/") || relative.starts_with?("vendor/yiisoft/")
        return true
      end

      # Check for Yii.php bootstrap file
      if base == "Yii.php" && content_matches?(file_contents, YII_CLASS_RE)
        return true
      end

      content_matches?(file_contents, YII_IMPORT_RE) || content_matches?(file_contents, YII_EXTEND_RE)
    end
  end
end
