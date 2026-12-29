require "yaml"
require "../common"
require "./config"
require "../../llm/cache"

module Noir::CLI::DoctorCommand
  def self.run(argv : Array(String))
    return print_help if argv.includes?("-h") || argv.includes?("--help")
    Noir::CLI.die("Unexpected argument '#{argv.first}'. Run `noir doctor --help`.") unless argv.empty?

    exit(1) unless diagnose
  end

  def self.print_help(io : IO = STDOUT)
    Noir::CLI::HelpText.print(io, <<-HELP)
      #{Noir::CLI.section("USAGE:")}
        noir doctor

      Check the Noir build, home directory permissions, config.yaml and cache.
      No files are created or modified. Exit 0 if all checks pass, 1 otherwise.
      HELP
  end

  # Run every check even if an earlier one failed. Reading the configuration
  # via ConfigInitializer#read_config would create a template on first use.
  def self.diagnose(io : IO = STDOUT) : Bool
    io.puts "[OK] Noir #{Noir::VERSION}"
    runtime = "Crystal #{Crystal::VERSION} (#{Crystal::TARGET_TRIPLE})"
    compatible = {{ compare_versions(Crystal::VERSION, "1.19.0") >= 0 && compare_versions(Crystal::VERSION, "2.0.0") < 0 }}
    if compatible
      io.puts "[OK] #{runtime}"
    else
      io.puts "[FAIL] #{runtime} — install a Noir build using Crystal ~> 1.19."
    end

    home = File.expand_path(Noir::Home.path)
    config = ConfigCommand.config_path
    cache = File.expand_path(LLM::Cache.cache_dir)
    permissions_ok = report(io, "Home", home, directory_problem(home))
    config_ok = report(io, "Config", config, config_problem(config))
    cache_ok = if LLM::Cache.disabled_by_env?
                 io.puts "[SKIP] Cache: disabled by NOIR_CACHE_DISABLE"
                 true
               else
                 report(io, "Cache", cache, cache_problem(cache))
               end
    compatible && permissions_ok && config_ok && cache_ok
  end

  private def self.report(io : IO, name : String, path : String, problem : String?) : Bool
    if problem
      io.puts "[FAIL] #{name}: #{path} — #{problem}"
      false
    else
      suffix = File.exists?(path) ? "" : " (not created yet)"
      io.puts "[OK] #{name}: #{path}#{suffix}"
      true
    end
  end

  # On a fresh install, check the nearest existing parent instead of
  # probing write access by creating and removing a temporary file.
  def self.directory_problem(path : String) : String?
    target = File.expand_path(path)
    dir = target
    until info = File.info?(dir, follow_symlinks: false)
      parent = File.dirname(dir)
      return "Set NOIR_HOME to an accessible directory." if parent == dir
      dir = parent
    end

    unless info.directory? || (info.symlink? && File.directory?(dir))
      return "Expected a directory at #{dir}. Check NOIR_HOME."
    end
    {% unless flag?(:windows) %}
      return "Check directory traversal permissions on #{dir}." unless File::Info.executable?(dir)
    {% end %}
    # Creating a child requires write and traversal access, not a directory listing.
    return "Check write permissions on #{dir} or set NOIR_HOME." unless File::Info.writable?(dir)
    if dir == target && !File::Info.readable?(dir)
      return "Check read permissions on #{dir} or set NOIR_HOME."
    end
    nil
  rescue IO::Error
    "Check directory access or set NOIR_HOME to a writable directory."
  end

  def self.config_problem(path : String) : String?
    return unless info = File.info?(path, follow_symlinks: false)
    unless info.file? || (info.symlink? && File.file?(path))
      return "Point config.yaml at a regular file."
    end

    raw = ConfigCommand.read_config_file(path)
    return "Save config.yaml as UTF-8." unless raw.valid_encoding?
    return if raw.blank? || YAML.parse(raw).as_h?
    "Use a YAML mapping of settings in config.yaml."
  rescue IO::Error
    "Check read permissions on config.yaml."
  rescue YAML::ParseException
    # Parser messages can include private configuration values.
    "Fix the YAML syntax in config.yaml."
  end

  private def self.cache_problem(path : String) : String?
    if problem = directory_problem(path)
      return problem
    end
    health = LLM::Cache.entry_health
    problems = [] of String
    problems << "Check read permissions on unreadable cache entries." if health[:unreadable]
    problems << "Incomplete cache writes found. Check `noir cache info` when no jobs are running." if health[:incomplete]
    problems.join(" ").presence
  rescue IO::Error
    "Check access to the cache directory."
  end
end
