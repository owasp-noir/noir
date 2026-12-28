require "yaml"

module Noir::DetectorRules
  def self.strings(node : YAML::Any) : Array(String)
    values = node.as_a?.try(&.map(&.as_s)) || [node.as_s]
    raise ArgumentError.new("expected nonempty strings") if values.empty? || values.any?(&.empty?)
    values
  end

  # Most scans use only a fraction of the embedded rules. Share the first
  # compilation across workers without locking subsequent file matches.
  class Pattern
    @compiled = Atomic(Regex?).new(nil)
    @lock = Mutex.new

    def initialize(@sources : Array(String), @literal : Bool = false)
    end

    def get : Regex
      @compiled.get(:acquire) || @lock.synchronize do
        @compiled.get(:acquire) || @compiled.set(compile, :release)
      end
    end

    private def compile : Regex
      return Regex.union(@sources) if @literal
      return Regex.new(@sources.first) if @sources.size == 1
      Regex.union(@sources.map { |source| Regex.new(source) })
    end
  end
end
