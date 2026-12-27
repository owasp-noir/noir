# The menu and option validator only need these fields. Leave matching
# predicates and examples in the embedded YAML until a tagger is selected.
require "yaml"
require "../../compile_time/yaml_files"

entries = CompileTimeYaml.map(ARGV[0]) do |name, source|
  doc = YAML.parse(source)
  fields = %w[key name summary].map { |field| doc[field].as_s.inspect }
  "Descriptor.new(#{fields.join(", ")}, #{doc["order"].as_i}, #{name.inspect})"
rescue ex
  abort "#{name}: #{ex.message}"
end
puts "[#{entries.join(", ")}] of Descriptor"
