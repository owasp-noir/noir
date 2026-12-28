require "../../../models/detector"
require "../../../miniparsers/js_handler_table"
require "../../../utils/serverless_layout"

module Detector::Javascript
  class GatsbyFunctions < Detector
    detector_for "js_gatsby_functions", path_sensitive: true

    def applicable?(filename : String) : Bool
      (filename.ends_with?(".js") || filename.ends_with?(".ts")) &&
        (filename.includes?("src/api/") || filename.includes?("src\\api\\"))
    end

    def requires_scan_files? : Bool
      true
    end

    def detect(filename : String, file_contents : String) : Bool
      return false unless applicable?(filename)
      return false unless Noir::ServerlessLayout.gatsby_route(filename, base_relative_path(filename))
      !Noir::JSHandlerTable.for(file_contents, filename).default.nil?
    end
  end
end
