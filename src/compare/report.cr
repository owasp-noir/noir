require "./fields"
require "../utils/control_chars"

module Noir::Compare
  record Comparison, code : Route, spec : Route, path_parameters : Hash(String, String), differences : Array(Difference) do
    include JSON::Serializable
  end

  class Report
    getter matches = [] of Comparison
    getter mismatched = [] of Comparison
    getter incomplete = [] of Comparison
    getter routes : Matches

    def initialize(code : Array(Endpoint), spec : Array(Endpoint))
      @routes = Routes.match(code, spec)
      @routes.pairs.each do |pair|
        changes = Fields.new(pair).differences
        comparison = Comparison.new(pair.code.route, pair.spec.route, pair.path_parameters, changes)
        if changes.empty?
          @matches << comparison
        elsif changes.any? { |diff| !diff.changed.empty? }
          @mismatched << comparison
        else
          @incomplete << comparison
        end
      end
    end

    def summary
      {matches: matches.size, code_only: routes.code_only.size, spec_only: routes.spec_only.size,
       mismatched: mismatched.size, incomplete: incomplete.size, ambiguous: routes.ambiguous.size}
    end

    def write(io : IO, format : String)
      if format == "json"
        {summary: summary, matches: matches, code_only: routes.code_only, spec_only: routes.spec_only,
         mismatched: mismatched, incomplete: incomplete, ambiguous: routes.ambiguous}.to_json(io)
        io.puts
        return
      end
      io.puts summary.to_h.join(" ") { |key, value| "#{key}=#{value}" }
      routes.code_only.each { |route| io.puts "code_only #{describe(route)}" }
      routes.spec_only.each { |route| io.puts "spec_only #{describe(route)}" }
      routes.ambiguous.each do |group|
        io.puts "ambiguous"
        group.code.each { |route| io.puts "  code #{describe(route)}" }
        group.spec.each { |route| io.puts "  spec #{describe(route)}" }
      end
      {"match" => matches, "mismatched" => mismatched, "incomplete" => incomplete}.each do |status, comparisons|
        comparisons.each do |comparison|
          io.puts "#{status} code #{describe(comparison.code)} | spec #{describe(comparison.spec)}"
          comparison.differences.each do |diff|
            io << "  "
            io << "changed=#{diff.changed.join(",")} " unless diff.changed.empty?
            io << "unknown=#{diff.unknown.join(",")} " unless diff.unknown.empty?
            io.puts "code #{value(diff.code)} | spec #{value(diff.spec)}"
          end
        end
      end
    end

    private def describe(route)
      sources = route.locations.map { |loc| loc.line ? "#{loc.path}:#{loc.line}" : loc.path }
      ControlChars.escape("#{route.method} #{route.path} #{sources.join(", ")}".rstrip)
    end

    private def value(field)
      return "absent" unless field
      facts = field.constraints
      required = facts.required.nil? ? "?" : facts.required.to_s
      values = facts.enum_values.try(&.to_json) || (facts.data_type ? "none" : "?")
      ControlChars.escape("#{field.location}.#{field.name} type=#{facts.data_type || "?"} required=#{required} enum=#{values}")
    end
  end
end
