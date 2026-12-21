require "ameba"
require "digest/sha256"
require "json"

# The pinned Ameba runs its rules independently on each source. Let it
# resolve paths, exclusions and file contents on every run. Only reuse a
# clean result for the same path, source, config and linter executable.
private module LintCache
  extend self

  CACHE      = "bin/ameba-clean.json"
  BATCH_SIZE = 512

  def check : Bool
    config = File.read(".ameba.yml")
    settings = Digest::SHA256.hexdigest do |hash|
      hash.file(PROGRAM_NAME)
      hash << config
    end
    runner = Ameba::Runner.new(Ameba::Config.load(path: ".ameba.yml"))
    previous = load
    current = {} of String => String
    runner.sources.reject! do |source|
      key = Digest::SHA256.hexdigest do |hash|
        hash << settings << source.path << "\0" << source.code
      end
      current[source.path] = key
      previous[source.path]? == key
    end

    total = current.size
    cached = total - runner.sources.size

    # Each Source holds its parsed tree until released. Drop completed batches
    # so a full check does not keep the whole project's trees in memory.
    pending = runner.sources.dup
    until pending.empty?
      runner.sources.replace(pending.shift(BATCH_SIZE))
      runner.run
      runner.sources.each do |source|
        current.delete(source.path) unless source.valid?
      end
    end
    unless config == File.read(".ameba.yml")
      abort "Ameba configuration changed during inspection. Run just check again."
    end
    save(current) unless current == previous
    failed = total - current.size
    puts "Ameba  |  checked #{total - cached}  |  cached #{cached}  |  files with issues #{failed}"
    failed.zero?
  end

  private def load
    Hash(String, String).from_json(File.read(CACHE))
  rescue IO::Error | JSON::ParseException
    {} of String => String
  end

  private def save(current)
    # A concurrent check can replace our snapshot, but never read half of it.
    tmp = File.tempfile("ameba", ".json", dir: "bin")
    begin
      current.to_json(tmp)
      tmp.close
      File.rename(tmp.path, CACHE)
    ensure
      tmp.close
      File.delete?(tmp.path)
    end
  rescue ex : IO::Error
    STDERR.puts "Cannot save Ameba cache: #{ex.message}"
  end
end

if ARGV.empty? && ENV["NOIR_LINT_CACHE"]? == "1" && File.file?(".ameba.yml")
  {% if Fiber.has_constant?(:ExecutionContext) %}
    Fiber::ExecutionContext.default.resize(Fiber::ExecutionContext.default_workers_count)
  {% end %}
  exit LintCache.check ? 0 : 1
end

# Keep the regular CLI for direct use and for just fix.
require "ameba/cli"
