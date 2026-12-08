require "../../../models/detector"
require "../../../utils/json"
require "../../../utils/yaml"
require "../../../models/code_locator"

module Detector::Specification
  class ZapSitesTree < Detector
    # Extension only. A `*sites*` basename gate looks tempting, but ZAP
    # export filenames are chosen by the user at export time — an export
    # saved as `zap_export.yaml` or `target.yaml` would be dropped with
    # no diagnostic. The expensive work (`yaml_any?`) is already gated
    # in `detect` by the `SITES_MARKER` content guard, so the name
    # gate only saved a substring scan and bought that at the price of a
    # silent false negative.
    # Registers ZAP sites-tree paths in `CodeLocator`.
    detector_for "zap_sites_tree", extensions: %w[.yaml .yml], idempotent: false

    # Every `.yaml`/`.yml` in the tree reaches this guard.
    SITES_MARKER = /Sites/

    def detect(filename : String, file_contents : String) : Bool
      # The accepted shape requires a root "node" equal to "Sites", so
      # the literal must appear in the raw document — guard before the full
      # parse (this detector is non-idempotent and previously parsed every
      # YAML file of the scan twice).
      return false unless applicable?(filename) && content_matches?(file_contents, SITES_MARKER)
      return false unless data = yaml_any?(file_contents)

      first = data.as_a?.try(&.first?).try(&.as_h?)
      if first && first[YAML::Any.new("node")]?.try(&.as_s?) == "Sites"
        CodeLocator.instance.push(Noir::LocatorKeys::ZAP_SITES_TREE, filename)
        return true
      end

      false
    end
  end
end
