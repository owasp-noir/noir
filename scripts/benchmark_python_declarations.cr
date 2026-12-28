# Compile this same file on both revisions. Measure the syntax index alone,
# excluding source generation and the checks on its row and scope tables.
require "json"
require "../src/miniparsers/python_source_index"

classes = (ARGV[0]? || "500").to_i
methods = (ARGV[1]? || "8").to_i
runs = (ARGV[2]? || "7").to_i
abort "counts must be positive" unless classes > 0 && methods > 0 && runs > 0

source = String.build do |io|
  classes.times do |i|
    io << "class View#{i}:\n"
    methods.times do |j|
      io << "    def handle_#{j}(self, page: int = 1):\n        return page\n"
    end
  end
end

samples = Array.new(runs) do
  GC.collect
  before = GC.stats.total_bytes
  start = Time.instant
  index = Noir::PythonSourceIndex.new(source)
  elapsed = Time.instant - start
  allocated = GC.stats.total_bytes - before
  raise "lost classes" unless index.classes.size == classes
  raise "lost methods" unless index.functions.size == classes * methods
  index.classes.each do |owner|
    group = index.methods_by_scope[owner.row]
    raise "wrong scope" unless group.size == methods
    group.each do |fn|
      raise "wrong row" unless index.function_rows[fn.row] == fn && fn.scope == owner.row
    end
  end
  {milliseconds: elapsed.total_milliseconds, allocated_bytes: allocated}
end
puts({classes: classes, methods: methods, samples: samples}.to_json)
