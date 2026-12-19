require "../utils/route_matcher"
require "../utils/url_path"

module Noir::Compare
  record Location, path : String, line : Int32? do
    include JSON::Serializable
  end

  record Route, method : String, path : String, locations : Array(Location) do
    include JSON::Serializable
  end

  # No mutable field or enum array is shared with the optimizer or a caller.
  record Declaration, route : Route, params : Array(Param), shape : String, names : Array(String) do
    def self.from(endpoint : Endpoint)
      path = URLPath.route_pattern(RouteMatcher.request_path(endpoint.url))
      shape, names = RouteMatcher.contract_template(path)
      locations = endpoint.details.code_paths.map { |p| Location.new(p.path, p.line) }
      locations.sort_by! { |loc| {loc.path, loc.line || 0} }
      route = Route.new(endpoint.method.upcase, path, locations)
      new(route, endpoint.params.map(&.detached_copy), shape, names)
    end
  end

  record Ambiguity, code : Array(Route), spec : Array(Route) do
    include JSON::Serializable
  end

  record Pair, code : Declaration, spec : Declaration do
    def path_parameters
      code.names.zip(spec.names).to_h
    end
  end

  record Matches, pairs : Array(Pair), code_only : Array(Route), spec_only : Array(Route), ambiguous : Array(Ambiguity)

  module Routes
    extend self

    def match(code : Array(Endpoint), spec : Array(Endpoint)) : Matches
      result = Matches.new([] of Pair, [] of Route, [] of Route, [] of Ambiguity)
      left = declarations(code)
      right = declarations(spec)
      # Reserve exact matches globally before pairing the remaining templates.
      pair(left, right, result, exact: true)
      pair(left, right, result, exact: false)
      result.code_only.concat(left.map(&.route))
      result.spec_only.concat(right.map(&.route))
      result
    end

    private def declarations(endpoints)
      endpoints.map { |ep| Declaration.from(ep) }.sort_by! do |d|
        {d.route.method, d.route.path, d.route.locations.to_json}
      end
    end

    private def pair(left, right, result, *, exact)
      key = ->(d : Declaration) { {d.route.method, exact ? d.route.path : d.shape} }
      code = left.group_by(&key)
      spec = right.group_by(&key)
      common = (code.keys & spec.keys).to_set
      common.each do |id|
        a, b = code[id], spec[id]
        if a.size == 1 && b.size == 1
          result.pairs << Pair.new(a.first, b.first)
        else
          result.ambiguous << Ambiguity.new(a.map(&.route), b.map(&.route))
        end
      end
      left.reject! { |d| common.includes?(key.call(d)) }
      right.reject! { |d| common.includes?(key.call(d)) }
    end
  end
end
