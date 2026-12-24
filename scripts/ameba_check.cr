require "ameba"
require "digest/sha256"
require "json"

# Ameba 1.7 expands each rule's exclusion globs inside the per-source
# loop. Snapshot both branches of Rule::Base#excluded? once, before the
# worker fibers start. Direct CLI invocations keep Ameba's own lookup.
abstract class Ameba::Rule::Base
  @[YAML::Field(ignore: true)]
  @lint_exclusions : Set(String)?

  def prepare_lint_exclusions(root : Path)
    return unless patterns = excluded
    paths = Set(String).new
    patterns.each do |pattern|
      path = Path.posix(pattern).to_native.expand(root)
      paths << path.to_s
      paths.concat(Dir[path.to_posix])
    end
    @lint_exclusions = paths
  end

  def excluded?(source, root = Dir.current)
    if paths = @lint_exclusions
      paths.includes?(source.fullpath)
    else
      previous_def
    end
  end
end

# The pinned Ameba runs its rules independently on each source. Let it
# resolve paths, exclusions and file contents on every run. Only reuse a
# clean result for the same path, source, config and linter executable.
private module LintCache
  extend self

  CACHE      = "bin/ameba-clean.json"
  BATCH_SIZE = 96

  # Config#sources eagerly reads and retains every file. Given a snapshot,
  # use the pinned runner's source-array constructor to keep only misses.
  private class CachedRunner < Ameba::Runner
    def initialize(config : Ameba::Config, sources : Array(Ameba::Source))
      super(config.rules, sources, config.formatter, config.severity,
        config.autocorrect?, config.version, config.root)
    end
  end

  private def fingerprint(settings, path, code)
    Digest::SHA256.hexdigest do |hash|
      hash << settings << path << "\0" << code
    end
  end

  private def select_runner(config, settings, previous, current)
    if previous.empty?
      runner = Ameba::Runner.new(config)
      runner.sources.each do |source|
        current[source.path] = fingerprint(settings, source.path, source.code)
      end
      return runner
    end

    pending = config.files.compact_map do |path|
      code = File.read(path)
      key = current[path] = fingerprint(settings, path, code)
      next if previous[path]? == key

      # Match Config#sources and inspect exactly the bytes we hashed.
      project_path = Path[path].expand.relative_to(config.root).to_s
      Ameba::Source.new(code, path, project_path)
    end
    CachedRunner.new(config, pending)
  end

  def check : Bool
    config_text = File.read(".ameba.yml")
    settings = Digest::SHA256.hexdigest do |hash|
      hash.file(PROGRAM_NAME)
      hash << config_text
    end
    config = Ameba::Config.load(path: ".ameba.yml")
    previous = load
    current = {} of String => String
    runner = select_runner(config, settings, previous, current)

    total = current.size
    cached = total - runner.sources.size

    unless runner.sources.empty?
      config.rules.each(&.prepare_lint_exclusions(runner.root))
    end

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
    unless config_text == File.read(".ameba.yml")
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
