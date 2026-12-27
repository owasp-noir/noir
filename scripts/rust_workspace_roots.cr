# Report the actual Cargo gate separately so it does not warm the timed scan.
require "../src/config_initializer"
require "../src/utils/utils"
require "../src/utils/http_symbols"
require "../src/analyzer/engines/rust_engine"

module Noir
  VERSION = "BENCH"
end

class RustWorkspaceProbe < Analyzer::Rust::RustEngine
  property dependency = ""

  protected def crate_dependencies : Array(String)
    [dependency]
  end

  def analyze_file(path : String) : Array(Endpoint)
    [] of Endpoint
  end

  def roots
    crate_roots
  end
end

ARGV.each_slice(2) do |pair|
  dep, path = pair
  CodeLocator.instance.clear_all
  Dir.glob("#{path}/**/Cargo.toml").sort!.each { |file| CodeLocator.instance.register_file(file, File.read(file)) }
  options = ConfigInitializer.new.default_options
  options["nolog"] = YAML::Any.new(true)
  options["base"] = YAML::Any.new([YAML::Any.new(path)])
  probe = RustWorkspaceProbe.new(options)
  probe.dependency = dep
  puts({path, probe.roots.try(&.to_a)}.to_json)
end
