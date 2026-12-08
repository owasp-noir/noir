require "../../../models/detector"
require "../../../utils/json"
require "../../../models/code_locator"

module Detector::Specification
  class Vercel < Detector
    # Registers Vercel config paths in `CodeLocator`.
    # Memo safety: `applicable?` consults the path
    # (root-placement check via File.dirname), not just the basename.
    detector_for "vercel", idempotent: false, path_sensitive: true

    CONFIG_FILES = {"vercel.json", "now.json"}
    @expanded_base_paths : Array(String)?

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)

      begin
        parse_json_lenient(file_contents)
      rescue e
        record_unparsable_document(filename, e)
        return false
      end

      CodeLocator.instance.push(Noir::LocatorKeys::VERCEL_SPEC, filename)
      true
    end

    def applicable?(filename : String) : Bool
      base = File.basename(filename)
      return false unless CONFIG_FILES.includes?(base)

      parent = File.dirname(filename)
      return true if parent == "." || parent.empty?

      absolute = Noir::PathScope.expand(filename)
      expanded_base_paths.any? do |base_path|
        File.join(base_path, base) == absolute
      end
    end

    private def expanded_base_paths : Array(String)
      @expanded_base_paths ||= @base_paths.map { |base_path| Noir::PathScope.expand(base_path) }
    end
  end
end
