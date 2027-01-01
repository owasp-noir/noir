require "../models/output_builder"
require "../models/endpoint"
require "../models/openapi_coverage"

@[Noir::OutputFormat(name: "json", description: "JSON", order: 30, structured: true)]
class OutputBuilderJson < OutputBuilder
  # Major version of the published report contract,
  # docs/static/schemas/report-v<N>.schema.json. An added optional field keeps
  # it; removing, renaming or retyping a field raises it (with a new schema
  # file), so a consumer can refuse a report it was not written for instead of
  # misreading it. Reports from before versioning have no `schema_version`.
  SCHEMA_VERSION = 1

  property openapi_coverage : Noir::OpenAPICoverage?

  # Includes detectors with no endpoints, and technologies supplied by --techs.
  property scan_technologies : Array(String)?

  def print(endpoints : Array(Endpoint), passive_results : Array(PassiveScanResult) = [] of PassiveScanResult)
    # `errors` is emitted even when empty. `"errors": []` is the assertion a
    # CI consumer needs — "every analyzer ran" — and an absent key can't make
    # it, since it reads the same as an older Noir that never reported one.
    # First, so a reader can check it before parsing the rest.
    document = {schema_version: SCHEMA_VERSION}.merge(report_document(endpoints, passive_results))
    # A standalone builder may have no scan metadata. In that case no
    # technologies were selected and no OpenAPI analyzer ran.
    coverage = @openapi_coverage || Noir::OpenAPICoverage.new
    print_json_document(document.merge({
      scan_technologies: @scan_technologies.try(&.sort) || [] of String,
      coverage:          {openapi: coverage.summary(analyzer_failures)},
    }), rows: report_rows(endpoints, passive_results))
  end
end
