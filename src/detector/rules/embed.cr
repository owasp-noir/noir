# Only the spec suite consumes detector examples. Drop them at build time
# so each CLI invocation parses just the predicates and file gates.
require "yaml"
require "../../compile_time/yaml_files"

entries = CompileTimeYaml.map(ARGV[0]) do |name, source|
  doc = YAML.parse(source)
  doc.as_h.each_value { |rule| rule.as_h.delete(YAML::Any.new("examples")) }
  runtime = doc.to_yaml
  raise "round trip changed a detector rule" unless YAML.parse(runtime) == doc
  "{#{name.inspect}, #{runtime.inspect}}"
rescue ex
  abort "#{name}: #{ex.message}"
end
puts "[#{entries.join(", ")}] of Tuple(String, String)"
