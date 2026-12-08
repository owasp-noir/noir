require "../../../models/detector"

module Detector::Dart
  class DartFrog < Detector
    detector_for "dart_frog", extensions: %w[.dart], basenames: %w[pubspec.yaml pubspec.lock]

    def detect(filename : String, file_contents : String) : Bool
      base = File.basename(filename)

      # `pubspec.yaml` listing `dart_frog` under dependencies is the
      # canonical project marker; `pubspec.lock` lists it under `packages:`.
      if base == "pubspec.yaml" && pubspec_has_dependency?(file_contents, "dart_frog")
        return true
      end

      if base == "pubspec.lock" && pubspec_lock_has_package?(file_contents, "dart_frog")
        return true
      end

      # Source-side: any Dart file importing `package:dart_frog/...`
      # or living under a `routes/` directory and exporting an
      # `onRequest` handler.
      return false unless filename.ends_with?(".dart")

      if file_contents.includes?("package:dart_frog/")
        return true
      end

      # Scan-base-relative: `routes/` is Dart Frog's project-root
      # convention, not a directory the checkout happens to sit under.
      if base_relative_path(filename).includes?("/routes/") &&
         file_contents.match(/\b(?:Response|Future<Response>|FutureOr<Response>)\s+onRequest\s*\(/)
        return true
      end

      false
    end

    private def pubspec_has_dependency?(content : String, package : String) : Bool
      in_deps = false
      content.each_line do |line|
        stripped = line.lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        indent = line.bytesize - stripped.bytesize
        if indent == 0
          in_deps = stripped.matches?(/^(?:dependencies|dependency_overrides)[ \t]*:/)
        elsif in_deps && stripped.matches?(/^#{Regex.escape(package)}[ \t]*:/)
          return true
        end
      end
      false
    end

    private def pubspec_lock_has_package?(content : String, package : String) : Bool
      in_packages = false
      content.each_line do |line|
        stripped = line.lstrip
        next if stripped.empty? || stripped.starts_with?('#')
        indent = line.bytesize - stripped.bytesize
        if indent == 0
          in_packages = stripped.matches?(/^packages[ \t]*:/)
        elsif in_packages && indent == 2 && stripped.matches?(/^#{Regex.escape(package)}[ \t]*:/)
          return true
        end
      end
      false
    end
  end
end
