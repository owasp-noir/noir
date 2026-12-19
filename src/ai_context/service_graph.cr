require "digest/sha256"
require "./outbound_request"
require "../utils/route_matcher"

module NoirAIContext::ServiceGraph
  extend self

  def reference(endpoint : Endpoint) : ServiceEndpoint
    ServiceEndpoint.new(endpoint.details.project, endpoint.method, endpoint.url, endpoint.service_variant || variant(endpoint))
  end

  private def variant(endpoint : Endpoint) : String?
    return if endpoint.route_conditions.empty?
    conditions = endpoint.route_conditions.map { |param| {param.name, param.request_type, param.value} }.sort!
    Digest::SHA256.hexdigest(conditions.to_json)
  end

  # A missing key means the provider was never evaluated. An empty array
  # means the graph covered the route but found no direct callers.
  class CallerIndex
    @callers = Hash(ServiceEndpoint, Array(ServiceEdge)).new

    def initialize(baseline : Array(Endpoint), *, evaluated : Bool)
      baseline.each do |endpoint|
        next unless ServiceGraph.provider?(endpoint)
        next if !evaluated && endpoint.called_by.empty?
        key = ServiceGraph.reference(endpoint)
        (@callers[key] ||= [] of ServiceEdge).concat(endpoint.called_by)
      end
      @callers.each_value(&.uniq!)
    end

    def [](provider : ServiceEndpoint) : Array(ServiceEdge)?
      @callers[provider]?
    end
  end

  def provider?(endpoint : Endpoint) : Bool
    !endpoint.details.project.empty? && !endpoint.internal && !endpoint.non_http?
  end

  def apply(endpoints : Array(Endpoint), canonical_urls : Array(String)? = nil) : Array(Endpoint)
    endpoints.each_with_index do |endpoint, index|
      endpoint.service_variant ||= variant(endpoint)
      endpoint.calls.clear
      endpoint.called_by.clear
      endpoints[index] = endpoint
    end
    # Match source route paths, but store the URLs the report will expose
    # after NoirRunner restores a configured -u prefix.
    references = Hash(ServiceEndpoint, ServiceEndpoint).new
    if canonical_urls
      endpoints.each_with_index do |endpoint, index|
        original = reference(endpoint)
        references[original] = ServiceEndpoint.new(original.project, original.method, canonical_urls[index], original.variant)
      end
    end
    served = endpoints.select { |endpoint| provider?(endpoint) }
    cache = Hash({String, String, String?, Bool}, Array(Noir::RouteMatcher::Match)).new
    endpoints.each do |caller|
      caller.ai_context.try(&.sinks).try &.each do |sink|
        next unless sink.kind == "outbound_http"
        targets = OutboundRequest.targets(sink)
        if targets.empty?
          caller.calls << ServiceCall.new(sink)
          next
        end
        targets.each do |target|
          unless url = target.url
            caller.calls << ServiceCall.new(sink)
            next
          end
          edges = [] of ServiceEdge
          unless caller.details.project.empty?
            matches = cache[{caller.details.project, url, target.method, target.template}] ||= begin
              candidates = served.select do |callee|
                callee.details.project != caller.details.project && compatible_hosts?(url, callee.url)
              end
              found = Noir::RouteMatcher.trace(candidates, target.method, url)
              if target.template && (shape = Noir::RouteMatcher.template_shape(url))
                candidates.each do |callee|
                  next unless Noir::RouteMatcher.method_serves?(callee, target.method)
                  next unless Noir::RouteMatcher.template_shape(callee.url) == shape
                  found << Noir::RouteMatcher::Match.new(callee, "template") unless found.any? { |match| reference(match.endpoint) == reference(callee) }
                end
              end
              found
            end
            matches.each do |match|
              nginx_pattern = match.matched_by.in?("pattern", "pattern_ci", "wildcard", "wildcard_ci") && Noir::RouteMatcher.nginx_regex_location?(match.endpoint)
              if match.endpoint.regex_path? || nginx_pattern
                # Regex punctuation is not a literal path anchor. Require a
                # complete literal leading segment before trusting a regex.
                route = Noir::URLPath.strip_regex_anchors(Noir::RouteMatcher.request_path(match.endpoint.url).gsub("\\/", "/"))
                anchor = route.match(%r{\A(/[\p{L}\p{N}_-]+)(?:/|\z)}) || next
                wanted = Noir::RouteMatcher.request_target(url)
                next unless wanted == anchor[1] || wanted.starts_with?("#{anchor[1]}/")
              end
              # An all-path fallback alone is no evidence of a service target.
              if match.matched_by.in?("prefix", "prefix_ci") || Noir::RouteMatcher.specificity(match.endpoint.url)[0] > 0
                next unless Noir::RouteMatcher.literal_anchor?(match.endpoint.url)
              end
              basis = absolute?(url) && absolute?(match.endpoint.url) ? "url" : "path"
              basis += "_#{target.template ? "template" : match.matched_by}"
              callee_ref = reference(match.endpoint)
              caller_ref = reference(caller)
              edges << ServiceEdge.new(references[callee_ref]? || callee_ref, basis, sink.path, sink.line)
              match.endpoint.called_by << ServiceEdge.new(references[caller_ref]? || caller_ref, basis, sink.path, sink.line)
            end
          end
          caller.calls << ServiceCall.new(sink, url, target.method, edges)
        end
      end
    end
    endpoints
  end

  private def absolute?(url : String) : Bool
    url.matches?(NoirAIContext::OutboundRequest::HTTP_URL)
  end

  private def compatible_hosts?(url : String, route : String) : Bool
    return true unless absolute?(url) && absolute?(route)
    left = URI.parse(url)
    right = URI.parse(route)
    left_scheme = left.scheme.try(&.downcase)
    right_scheme = right.scheme.try(&.downcase)
    left_scheme == right_scheme && left.host.try(&.downcase) == right.host.try(&.downcase) &&
      (left.port || (left_scheme == "https" ? 443 : 80)) == (right.port || (right_scheme == "https" ? 443 : 80))
  rescue URI::Error
    false
  end
end
