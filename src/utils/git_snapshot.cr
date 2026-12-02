require "file_utils"
require "../models/endpoint"

module Noir
  # Materializes the files a git revision tracked into a scratch directory,
  # so `--diff-ref REF` can scan the old side of a diff without the user
  # checking it out first.
  #
  # The checkout goes through a private index (`GIT_INDEX_FILE`) and
  # `checkout-index --prefix`, which is plumbing: it writes files and nothing
  # else. The user's HEAD, index and working tree are never touched, no ref
  # moves, and no hook runs — `git checkout <ref> -- <path>` would have fired
  # `post-checkout`, `git worktree add` leaves an entry in `.git/worktrees`
  # that outlives a crashed scan.
  module GitSnapshot
    class Error < Exception
    end

    # `root` is the scratch directory to delete when the scan is done;
    # `bases[i]` is where the old side of `base_paths[i]` lives inside it.
    record Snapshot, root : String, commit : String, bases : Array(String) do
      # Rewrites every code path under `bases[i]` to sit under
      # `originals[i]` instead, so endpoints scanned out of the scratch
      # checkout name the file where the user would look for it.
      def relocate(endpoints : Array(Endpoint), originals : Array(String)) : Array(Endpoint)
        pairs = bases.zip(originals).sort_by! { |pair| -pair[0].size }
        endpoints.map do |endpoint|
          details = endpoint.details
          details.code_paths = details.code_paths.map do |info|
            PathInfo.new(relocate_path(info.path, pairs), info.line)
          end
          endpoint.details = details
          # `--include callee` and `--ai-context` carry file paths of their
          # own, read out of the same scratch checkout.
          endpoint.callees = endpoint.callees.map do |callee|
            callee.path = callee.path.try { |path| relocate_path(path, pairs) }
            callee
          end
          if handler = endpoint.handler
            relocate = ->(path : String?) { path.try { |value| relocate_path(value, pairs) } }
            relocated = Handler.new(handler.name, relocate.call(handler.path), handler.line)
            relocated.dispatch_path = relocate.call(handler.dispatch_path)
            if locations = handler.other_locations
              relocated.other_locations = locations.map do |location|
                Handler::Location.new(location.name, relocate.call(location.path), location.line, relocate.call(location.dispatch_path))
              end
            end
            endpoint.handler = relocated
          end
          if context = endpoint.ai_context
            endpoint.ai_context = relocate_context(context, pairs)
          end
          endpoint.calls = endpoint.calls.map do |call|
            sink = call.sink
            sink.path = sink.path.try { |path| relocate_path(path, pairs) }
            ServiceCall.new(sink, call.url, call.method, call.matches.map { |edge| relocate_edge(edge, pairs) })
          end
          endpoint.called_by = endpoint.called_by.map { |edge| relocate_edge(edge, pairs) }
          # A diff names where a lost guard was declared on the old side.
          endpoint.tags = endpoint.tags.map do |tag|
            tag.path = tag.path.try { |path| relocate_path(path, pairs) }
            tag.requires = tag.requires.try &.map do |clause|
              Access::Clause.new(clause.any_of, clause.source, clause.path.try { |path| relocate_path(path, pairs) }, clause.line)
            end
            tag
          end
          endpoint
        end
      end

      private def relocate_edge(edge : ServiceEdge, pairs : Array({String, String})) : ServiceEdge
        path = edge.path.try { |value| relocate_path(value, pairs) }
        ServiceEdge.new(edge.endpoint, edge.matched_by, path, edge.line)
      end

      private def relocate_context(context : AIContext, pairs : Array({String, String})) : AIContext
        relocate = ->(entries : Array(AIContextEntry)) do
          entries.map do |entry|
            entry.path = entry.path.try { |path| relocate_path(path, pairs) }
            entry
          end
        end
        context.guards = relocate.call(context.guards)
        context.callees = relocate.call(context.callees)
        context.sources = relocate.call(context.sources)
        context.sinks = relocate.call(context.sinks)
        context.validators = relocate.call(context.validators)
        context.signals = relocate.call(context.signals)
        context
      end

      private def relocate_path(path : String, pairs : Array({String, String})) : String
        pairs.each do |(from, to)|
          return to if path == from
          return File.join(to, path[from.size + 1..]) if path.starts_with?(from) && path[from.size]? == '/'
        end
        path
      end
    end

    extend self

    # Variables that tell git *which* repository and index to use. Git
    # exports them to the hooks it runs, and a pre-push hook is a natural
    # place for `noir scan --diff-ref origin/main --fail-on ...` — but there
    # `GIT_DIR` is typically the relative `.git`, which stops resolving the
    # moment `-C` moves into a subdirectory, and an inherited
    # `GIT_INDEX_FILE` would point `read-tree` at the hook's own index. Each
    # call names its repository with `-C`, so these are cleared for it.
    # `GIT_CONFIG_PARAMETERS`/`GIT_CONFIG_COUNT` (the `-c` channel) are kept.
    REPOSITORY_ENV = %w[
      GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_COMMON_DIR GIT_PREFIX
      GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES
      GIT_SHALLOW_FILE GIT_GRAFT_FILE
    ]

    def materialize(ref : String, base_paths : Array(String)) : Snapshot
      raise Error.new("--diff-ref needs a git revision, got an empty value") if ref.empty?
      # Every call below passes `ref` as an argument, and git reads a leading
      # dash as an option there, not as a revision name.
      raise Error.new("--diff-ref must name a git revision, not an option: #{ref}") if ref.starts_with?('-')

      toplevel = repository_root(base_paths)
      commit = resolve_commit(toplevel, ref)
      relatives = base_paths.map { |base| relative_to_root(base, toplevel) }

      # Prefix, not suffix (the one-arg form), so a signal-killed run's leftover
      # is still findable as `noir-diff-ref-*`.
      root = File.tempname("noir-diff-ref", nil)
      Dir.mkdir(root, 0o700)
      begin
        tree = File.join(root, "tree")
        Dir.mkdir(tree)
        checkout(toplevel, commit, relatives, File.join(root, "index"), tree)
        bases = relatives.map do |relative|
          path = relative.empty? ? tree : File.join(tree, relative)
          # A base that did not exist at REF is a real answer — everything
          # under it is new — so it scans as an empty directory rather than
          # failing the run.
          Dir.mkdir_p(path) unless File.exists?(path)
          path
        end
        Snapshot.new(root: root, commit: commit, bases: bases)
      rescue e
        FileUtils.rm_rf(root)
        raise e
      end
    end

    # Every base has to sit in one repository: REF names a commit of a
    # specific repository, and two roots would make it ambiguous which.
    private def repository_root(base_paths : Array(String)) : String
      roots = base_paths.map do |base|
        dir = File.directory?(base) ? base : File.dirname(base)
        result = git(["-C", dir, "rev-parse", "--show-toplevel"])
        unless result[:ok]
          raise Error.new("--diff-ref needs the scan path to be inside a git repository: #{base}#{detail(result[:error])}")
        end
        result[:output].strip
      end.uniq!

      if roots.size > 1
        raise Error.new("--diff-ref needs every base path inside one git repository, found #{roots.size}: #{roots.join(", ")}")
      end
      roots.first
    end

    private def resolve_commit(toplevel : String, ref : String) : String
      result = git(["-C", toplevel, "rev-parse", "--verify", "--quiet", "#{ref}^{commit}"])
      return result[:output].strip if result[:ok]

      message = "--diff-ref #{ref} does not name a commit in #{toplevel}"
      if git(["-C", toplevel, "rev-parse", "--is-shallow-repository"])[:output].strip == "true"
        # The default `actions/checkout` is a depth-1 clone, which is where
        # this is hit first. Say so instead of leaving a bare "unknown ref".
        message += " (this is a shallow clone; fetch the revision first, e.g. `git fetch origin #{ref}` or actions/checkout with `fetch-depth: 0`)"
      end
      raise Error.new(message)
    end

    # The path of `base` relative to the repository root, "" for the root
    # itself. Asked of git (`--show-prefix`) rather than worked out by
    # comparing paths: the spelled base and git's reported root can name the
    # same directory differently — `/tmp` vs `/private/tmp` on macOS, an 8.3
    # short name (`RUNNER~1`) vs the long one on Windows — and git already
    # resolves both the way it resolved the root.
    private def relative_to_root(base : String, toplevel : String) : String
      dir = File.directory?(base) ? base : File.dirname(base)
      result = git(["-C", dir, "rev-parse", "--show-prefix"])
      unless result[:ok]
        raise Error.new("--diff-ref base path is outside the repository #{toplevel}: #{base}#{detail(result[:error])}")
      end
      # Only git's line ending: a base directory may legitimately start or end
      # with a space.
      prefix = result[:output].chomp.chomp('/')
      return prefix if dir == base
      prefix.empty? ? File.basename(base) : "#{prefix}/#{File.basename(base)}"
    end

    # Reads REF's tree into a private index, lists the files under the scan
    # bases from it, and writes just those under `tree`. Listing first keeps
    # a scan of one package in a large monorepo from writing the whole
    # repository to disk.
    private def checkout(toplevel : String, commit : String, relatives : Array(String),
                         index : String, tree : String) : Nil
      env = {"GIT_INDEX_FILE" => index}

      result = git(["-C", toplevel, "read-tree", commit], env: env)
      raise Error.new("could not read the tree of #{commit}#{detail(result[:error])}") unless result[:ok]

      pathspecs = relatives.any?(&.empty?) ? ["."] : relatives
      # `:(literal)` so a directory named `*` or `[a]` is a path, not a glob.
      args = ["-C", toplevel, "ls-files", "-z", "--"] + pathspecs.map { |p| ":(literal)#{p}" }
      listed = git(args, env: env)
      raise Error.new("could not list the files of #{commit}#{detail(listed[:error])}") unless listed[:ok]
      return if listed[:output].empty?

      # `--prefix` is a string prefix, not a directory, so it needs the
      # trailing separator. `-f` because the scratch tree is ours.
      written = git(["-C", toplevel, "checkout-index", "-z", "--stdin", "-f", "--prefix=#{tree}/"],
        env: env, input: listed[:output])
      raise Error.new("could not write the files of #{commit}#{detail(written[:error])}") unless written[:ok]
    end

    private def git(args : Array(String), env : Hash(String, String)? = nil, input : String? = nil)
      output = IO::Memory.new
      error = IO::Memory.new
      full_env = {} of String => String?
      REPOSITORY_ENV.each { |name| full_env[name] = nil }
      env.try &.each { |name, value| full_env[name] = value }
      status = Process.run("git", args: args, env: full_env, output: output, error: error,
        input: input ? IO::Memory.new(input) : Process::Redirect::Close)
      {ok: status.success?, output: output.to_s, error: error.to_s}
    rescue e : File::NotFoundError | IO::Error
      raise Error.new("--diff-ref needs git on PATH (#{e.message})")
    end

    private def detail(stderr : String) : String
      line = stderr.lines.map(&.strip).reject(&.empty?).first?
      line ? ": #{line}" : ""
    end
  end
end
