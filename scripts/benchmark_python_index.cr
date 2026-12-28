# Compile this file in both revisions with the same flags. Pass source
# directories as arguments. No scanned Python is executed. An iteration
# builds fresh module indexes and visits top-level functions once each.
require "json"
require "../src/miniparsers/python_request_fields"

abort "Supply at least one Python source directory" if ARGV.empty?
attrs = {"args" => "query", "headers" => "header", "form" => "form", "cookies" => "cookie"}
ARGV.each do |folder|
  files = Dir.glob(File.join(folder, "**/*.py")).sort.map { |path| File.read(path) }
  abort "No Python sources under #{folder}" if files.empty?
  9.times do |i|
    GC.collect
    before = GC.stats.total_bytes
    count = 0
    elapsed = Time.measure do
      files.each do |source|
        syntax = Noir::PythonSourceIndex.new(source)
        syntax.functions.each do |fn|
          events = syntax.function_events(fn.row) || next
          count += Noir::PythonRequestFields.extract(syntax, "request", attrs, events: events, root_scope: fn.row).size
        end
      end
    end
    allocated = GC.stats.total_bytes - before
    next if i.zero?
    puts({folder: folder, fields: count, allocated_bytes: allocated, milliseconds: elapsed.total_milliseconds}.to_json)
  end
end
