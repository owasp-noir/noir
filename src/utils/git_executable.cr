module Noir
  # Finds the git binary to run, searching only absolute PATH entries.
  #
  # Starting `"git"` by bare name lets the current directory supply it.
  # Windows `CreateProcessW` looks in the current directory before PATH, and
  # on any platform an empty or relative PATH entry (`::`, `.`) resolves
  # against the current directory too. Noir usually runs from inside the
  # tree it scans, and that tree may come from an archive that ships its
  # own `git.exe`, so git is resolved to an absolute path once and that path
  # is what gets executed.
  module GitExecutable
    extend self

    NAME = {% if flag?(:windows) %}"git.exe"{% else %}"git"{% end %}

    @@resolved : String? = nil
    @@resolved_for : String? = nil

    # The absolute path of git, or nil when no absolute PATH entry has one.
    # Cached per PATH value.
    def path : String?
      path_env = ENV["PATH"]?
      if (cached = @@resolved) && @@resolved_for == path_env
        return cached
      end
      @@resolved_for = path_env
      @@resolved = resolve(path_env)
    end

    def resolve(path_env : String?) : String?
      return unless path_env
      path_env.split(Process::PATH_DELIMITER) do |entry|
        entry = entry.strip('"') # Windows PATH entries may be quoted
        next if entry.empty? || !Path.new(entry).absolute?
        candidate = File.join(entry, NAME)
        return candidate if File.file?(candidate) && File::Info.executable?(candidate)
      end
      nil
    end
  end
end
