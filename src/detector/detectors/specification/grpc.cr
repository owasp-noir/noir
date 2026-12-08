require "../../../models/detector"
require "../../../models/code_locator"
require "../../../utils/c_comments"

module Detector::Specification
  class Grpc < Detector
    # Records every matching `.proto` path in `CodeLocator` for the
    # analyzer pass. Must keep running after the first match so all
    # service files get registered.
    detector_for "grpc", extensions: %w[.proto], idempotent: false

    # A gRPC service is defined by a `service Name { ... }` block. Matching that
    # structural marker — rather than the bare substrings "service"/"rpc", which
    # also occur in ordinary field names like `service_url` or `rpc_timeout` —
    # keeps message-only and config `.proto` files from being mislabeled as gRPC.
    SERVICE_BLOCK = /\bservice\s+\w+\s*\{/

    def detect(filename : String, file_contents : String) : Bool
      return false unless filename.ends_with?(".proto")
      return false unless content_matches?(file_contents, SERVICE_BLOCK)
      return false unless content_matches?(Noir::CComments.strip(file_contents), SERVICE_BLOCK)

      CodeLocator.instance.push(Noir::LocatorKeys::GRPC_PROTO, filename)
      true
    end
  end
end
