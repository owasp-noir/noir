# Only the spec suite consumes detector examples. Drop them at build time
# so each CLI invocation parses just the predicates and file gates.
require "./pattern"
require "../../compile_time/yaml_files"

# Lazy predicates must still reject invalid patterns in unused branches.
def validate_patterns(node : YAML::Any) : Nil
  node.as_h.each do |key, value|
    case key.as_s
    when "any", "all"
      value.as_a.each { |child| validate_patterns(child) }
    when "not"
      validate_patterns(value)
    when "contains", "regex", "clojure_code"
      Noir::DetectorRules::Pattern.new(Noir::DetectorRules.strings(value), literal: key.as_s == "contains").get
    end
  end
end

entries = CompileTimeYaml.map(ARGV[0]) do |name, source|
  doc = YAML.parse(source)
  doc.as_h.each_value do |rule|
    rule.as_h.delete(YAML::Any.new("examples"))
    validate_patterns(rule["match"])
    rule["fallback"]?.try { |fallback| validate_patterns(fallback["match"]) }
  end
  runtime = doc.to_yaml
  raise "round trip changed a detector rule" unless YAML.parse(runtime) == doc
  "{#{name.inspect}, #{runtime.inspect}}"
rescue ex
  abort "#{name}: #{ex.message}"
end
puts "[#{entries.join(", ")}] of Tuple(String, String)"
