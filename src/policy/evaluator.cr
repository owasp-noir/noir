require "./document"
require "../models/openapi_coverage"

module Noir::Policy
  record Finding, rule_id : String, severity : String, method : String, url : String,
    path : String?, line : Int32?, reason : String do
    include JSON::Serializable

    def self.for(rule : Rule, endpoint : Endpoint, reason : String) : self
      location = CLI::Inspect.primary_declaration(endpoint)
      new(rule.id, rule.severity, endpoint.method, endpoint.url, location.try(&.path), location.try(&.line), reason)
    end
  end

  record Report, violations : Array(Finding), unevaluated : Array(Finding), scan_errors : Array(AnalyzerFailure),
    unmatched_rules : Array(String) = [] of String do
    include JSON::Serializable

    def incomplete? : Bool
      !unevaluated.empty? || !scan_errors.empty?
    end
  end

  # Policy order first, then route order within a rule. Never reorder
  # the runner's endpoints or discard failures affecting the scan scope.
  module Evaluator
    extend self

    private OPENAPI = CLI::Inspect::Filters.routes(techs: %w[oas2 oas3])
    private SPEC    = CLI::Inspect::Filters.routes(seen_in: [%w[spec]])

    def evaluate(rules : Array(Rule), endpoints : Array(Endpoint), coverage : OpenAPICoverage?,
                 failures = [] of AnalyzerFailure) : Report
      report = Report.new([] of Finding, [] of Finding, failures.sort_by { |error| {error.tech, error.message} })
      status = coverage.try(&.summary(failures)[:status])
      needs_spec = rules.any? { |rule| rule.documentation == "spec" }
      spec_evidence = status == "available" || (needs_spec && endpoints.any? { |endpoint| SPEC.matches?(endpoint) })
      spec_gap = failures.any? do |error|
        error.tech == SkippedFiles::DETECT_SCOPE || NoirTechs.view(error.tech) == "spec"
      end
      # Sort only findings. Most scans pass or select a small subset of
      # the routes, so avoid copying and sorting every endpoint struct.
      order = {} of String => Int32
      rules.each_with_index do |rule, index|
        order[rule.id] = index
        matched = false
        url_filter = rule.required_url.try { |url| CLI::Inspect::Filters.routes(url: url) }
        view = rule.documentation
        matcher = view == "openapi" ? OPENAPI : SPEC
        endpoints.each do |endpoint|
          next unless rule.selection.matches?(endpoint)
          matched = true
          violation = nil
          if url_filter && !url_filter.matches?(endpoint)
            violation = "URL must match #{rule.required_url}"
          end
          if view && !matcher.matches?(endpoint)
            if reason = unavailable(view, endpoint, status, spec_evidence, spec_gap)
              report.unevaluated << Finding.for(rule, endpoint, reason)
            else
              missing = "not seen in #{view}"
              violation = violation ? "#{violation}, #{missing}" : missing
            end
          end
          report.violations << Finding.for(rule, endpoint, violation) if violation
        end
        report.unmatched_rules << rule.id unless matched
      end
      {report.violations, report.unevaluated}.each do |findings|
        findings.sort_by! do |finding|
          {order[finding.rule_id], finding.url, finding.method, finding.path.to_s, finding.line || 0, finding.reason}
        end
      end
      report
    end

    # Positive evidence survives a partial scan. Only infer absence when
    # the corresponding documentation was available for comparison.
    private def unavailable(view : String, endpoint : Endpoint, status : String?, spec_evidence : Bool, spec_gap : Bool) : String?
      return "route has no technology evidence" if CLI::Inspect.technologies(endpoint).empty?
      if view == "spec"
        return "spec analysis incomplete" if spec_gap
        return "no specification evidence" unless spec_evidence
        return
      end
      case status
      when "available"    then nil
      when "disabled"     then "OpenAPI analysis disabled"
      when "no_documents" then "no OpenAPI documents read"
      when "incomplete"   then "OpenAPI analysis incomplete"
      else                     "OpenAPI coverage unavailable"
      end
    end
  end
end
