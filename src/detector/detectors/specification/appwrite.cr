require "../../../models/detector"
require "../../../utils/json"
require "../../../models/code_locator"

module Detector::Specification
  # Appwrite projects declare their databases, collections/tables,
  # functions and storage buckets in `appwrite.json` (the CLI writes
  # `appwrite.config.json` from v6). The server generates the whole
  # REST surface from that file, so it is the only thing to read.
  class Appwrite < Detector
    # Registers each config path in `CodeLocator`. Pinned to the two
    # CLI-generated filenames: nothing else in a project tree is named
    # this, so the detector never reads an unrelated `.json`.
    detector_for "appwrite", idempotent: false,
      basenames: %w[appwrite.json appwrite.config.json]

    # `projectId` is mandatory in every Appwrite config and is the
    # cheap gate before paying for a JSON parse.
    PROJECT_ID_MARKER = /"projectId"\s*:/

    # At least one resource family has to be present for the file to
    # describe any surface at all. `tables`/`tablesDB` are the >=1.6
    # names for `collections`.
    RESOURCE_KEYS = {"collections", "tables", "tablesDB", "databases", "functions", "buckets"}

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless content_matches?(file_contents, PROJECT_ID_MARKER)

      data = begin
        parse_json_lenient(file_contents)
      rescue e
        record_unparsable_document(filename, e)
        return false
      end
      root = data.as_h?
      return false unless root

      return false unless root["projectId"]?.try(&.as_s?)
      return false unless RESOURCE_KEYS.any? { |key| root.has_key?(key) }

      CodeLocator.instance.push(Noir::LocatorKeys::APPWRITE_CONFIG, filename)
      true
    end
  end
end
