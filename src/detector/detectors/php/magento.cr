require "../../../models/detector"

module Detector::Php
  class Magento < Detector
    detector_for "php_magento", extensions: %w[.php .xml], basenames: %w[composer.json composer.lock]

    COMPOSER_PACKAGES = %w[
      magento/product-community-edition
      magento/product-enterprise-edition
      magento/magento2-base
      magento/framework
      magento/magento-cloud-metapackage
    ]
    PHP_NAMESPACE_RE = /(?:^|\n|<\?php\s)[ \t]*(?:use|namespace)\s+\\?Magento\\/

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # composer.json / composer.lock requiring a Magento distribution / framework.
      if base == "composer.json" || base == "composer.lock"
        return COMPOSER_PACKAGES.any? { |pkg| composer_dependency?(filename, file_contents, pkg) }
      end

      # Module registration entrypoint.
      if base == "registration.php" && file_contents.includes?("ComponentRegistrar")
        return true
      end

      # Module declaration: etc/module.xml with a Magento module node.
      if base == "module.xml" && file_contents.includes?("Magento\\Framework\\Module")
        return true
      end
      if base == "module.xml" && file_contents.includes?("<module") &&
         (file_contents.includes?("Magento_") || base_relative_path(filename).includes?("/Magento/"))
        return true
      end

      # Magento Web API declaration.
      if base == "webapi.xml" && file_contents.includes?("<route") && file_contents.includes?("url=")
        return true
      end

      # Magento frontController route declaration.
      if base == "routes.xml" &&
         (file_contents.includes?("frontName=") || file_contents.includes?("urn:magento:"))
        return true
      end

      # PHP source in the Magento namespace.
      if Noir::FileExtension.fold(filename).ends_with?(".php") &&
         content_matches?(file_contents, PHP_NAMESPACE_RE)
        return true
      end

      false
    end
  end
end
