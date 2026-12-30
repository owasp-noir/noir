require "../utils/route_matcher"
require "json"
require "levenshtein"
require "../models/endpoint"
require "../utils/url_path"
require "../utils/http_symbols"
require "./common"
require "./scan_flags"
require "./commands/scan"

# Shared machinery of the query verbs: `noir trace`, `noir reach`,
# `noir query`. Each is a view over the endpoint list a scan produces —
# the verbs filter and project, they do not analyze.
#
# The endpoints come from a live scan (every `scan` flag accepted, with
# `--ai-context all --include callee` implied) or, with `--from`, from a
# `noir scan -f json` / `-f jsonl` report, so an agent pays for one scan
# and asks many questions.
module Noir::CLI::Inspect
  FORMATS = Catalog::INSPECT_FORMATS

  # grep's convention, so a shell or an agent can branch without parsing.
  EXIT_MATCH    = 0
  EXIT_NO_MATCH = 1
  EXIT_USAGE    = 2

  # Flags the verbs own. Everything else in argv is scan's (flags, paths).
  record Common,
    from : String?,
    format : String,
    full : Bool,
    limit : Int32?,
    count : Bool,
    help : Bool,
    rest : Array(String),
    errors : Array(String)

  def self.parse_common(argv : Array(String)) : Common
    from = nil
    format = "jsonl"
    full = false
    limit = nil
    count = false
    help = false
    rest = [] of String
    errors = [] of String

    i = 0
    while i < argv.size
      arg = argv[i]
      case arg
      when "-h", "--help" then help = true
      when "--full"       then full = true
      when "--count"      then count = true
      when "--from", "-f", "--format", "--limit"
        value = argv[i + 1]?
        if value.nil?
          errors << "#{arg} requires a value"
        else
          i += 1
          case arg
          when "--from" then from = value
          when "--limit"
            n = value.to_i?
            n && n > 0 ? (limit = n) : (errors << "--limit must be a positive integer, got #{value}")
          else
            format = value == "plain" ? "text" : value
          end
        end
      when .starts_with?("--from=")   then from = arg[7..]
      when .starts_with?("--format=") then format = arg[9..] == "plain" ? "text" : arg[9..]
      when .starts_with?("-f=")       then format = arg[3..] == "plain" ? "text" : arg[3..]
      when .starts_with?("--limit=")
        n = arg[8..].to_i?
        n && n > 0 ? (limit = n) : (errors << "--limit must be a positive integer, got #{arg[8..]}")
      when "--"
        rest.concat(argv[i..])
        break
      else
        rest << arg
      end
      i += 1
    end

    errors << "unknown format \"#{format}\". Valid: #{FORMATS.join(", ")}" unless FORMATS.includes?(format)
    Common.new(from, format, full, limit, count, help, rest, errors)
  end

  # Splits `rest` into positionals and the scan flags (with their values).
  # Which flags consume a value is read off `ScanFlags`, the same table the
  # completions use; an unknown flag is passed through for scan's parser to
  # reject with its own message.
  def self.split_positionals(args : Array(String)) : {Array(String), Array(String)}
    positionals = [] of String
    flags = [] of String
    i = 0
    while i < args.size
      arg = args[i]
      if arg == "--"
        positionals.concat(args[i + 1..])
        break
      elsif arg == "--ai-context"
        option, i = Noir::OptionsParsing.take_ai_context_option(args, i)
        flags << option
        next
      elsif arg.starts_with?("-") && arg.size > 1
        flags << arg
        unless arg.includes?("=")
          flag = ScanFlags::FLAGS.find(&.names.includes?(arg))
          if flag && flag.takes_value? && (value = args[i + 1]?)
            flags << value
            i += 1
          end
        end
      else
        positionals << arg
      end
      i += 1
    end
    {positionals, flags}
  end

  # `--change` categories, in the order rows are printed. The default is the
  # new side: what a reviewer of the change has to look at.
  DIFF_CHANGES    = %w[added changed removed]
  DEFAULT_CHANGES = %w[added changed]

  # In a diff, match current rows against current rules and removed rows
  # against old rules. A saved diff only contains some of each side's rows.
  record EndpointBatch, endpoints : Array(Endpoint), scope : Array(Endpoint), partial_scope : Bool = false

  # The endpoint list to query: a saved report or a live scan. `changes` is
  # query's `--change` list (empty when not given). trace and reach pass nil:
  # a diff is a set of endpoints to filter, and scanning only its new side
  # behind their back would answer a question nobody asked.
  #
  # `verb` and `verb_flags` name the verb's own flags for an unknown-flag
  # error: a typo in argv is more often one of them than a scan flag.
  def self.load(common : Common, scan_argv : Array(String), changes : Array(String)? = nil,
                *, verb : String, verb_flags : Array(String) = [] of String) : Array(EndpointBatch)
    unknown = unknown_flags(report_scan_args(scan_argv))
    unless unknown.empty?
      Noir::CLI.die(unknown_flag_message(verb, unknown, verb_flags, scanning: common.from.nil?), EXIT_USAGE)
    end
    load_endpoints(common, scan_argv, changes)
  end

  private def self.load_endpoints(common : Common, scan_argv : Array(String), changes : Array(String)?) : Array(EndpointBatch)
    if from = common.from
      # Nothing is scanned, so a scan path or flag here is a mistake — and a
      # mistyped filter (`--no-gaurd`) would otherwise return the whole
      # surface as if it were the answer.
      unexpected = report_scan_args(scan_argv)
      unless unexpected.empty?
        message = "--from reads a report and scans nothing; unexpected argument(s): #{unexpected.join(" ")}"
        if hint = report_exclude_hint(unexpected)
          message += ". #{hint}"
        end
        Noir::CLI.die(message, EXIT_USAGE)
      end
      load_report(from, changes)
    else
      options, args = ScanCommand.parse_options(scan_argv)
      # Accepted and ignored, it would look like a gate and pass every match.
      # Read off argv, not the options: a config file's `fail_on` is scan's.
      if ScanCommand.cli_flag_names(args).includes?("--fail-on")
        Noir::CLI.die("--fail-on is `noir scan`'s gate; `noir query` gates with --fail-on-match", EXIT_USAGE)
      end
      diff_flag = {"diff" => "--diff-path", "diff_ref" => "--diff-ref"}.find { |key, _| !options[key]?.to_s.empty? }.try(&.[1])
      if diff_flag && changes.nil?
        Noir::CLI.die("#{diff_flag} is supported by `noir query`", EXIT_USAGE)
      end
      if !diff_flag && changes.try(&.present?)
        Noir::CLI.die("--change needs a diff: pass --diff-ref <rev> or --diff-path <dir>, or --from a diff report", EXIT_USAGE)
      end
      # The old side keeps the context too: `--change removed` rows are
      # filtered by the same --guard / --sink as the new ones.
      options["ai_context"] = YAML::Any.new(true)
      options["ai_context_features"] = YAML::Any.new("")
      options["include_callee"] = YAML::Any.new(true)
      ScanCommand.prepare!(options, args)
      app, old = ScanCommand.collect(options)
      return [EndpointBatch.new(app.endpoints, app.endpoints)] unless old && changes
      result = app.diff(old)
      diff_batches(change_categories(changes), result[:added], result[:changed], result[:removed], app.endpoints, old.endpoints)
    end
  end

  private def self.diff_batches(categories : Array(String), added : Array(Endpoint), changed : Array(Endpoint), removed : Array(Endpoint),
                                current_scope : Array(Endpoint)? = nil, previous_scope : Array(Endpoint)? = nil) : Array(EndpointBatch)
    batches = [] of EndpointBatch
    if categories.any? { |category| category != "removed" }
      selected = [] of Endpoint
      selected.concat(added) if categories.includes?("added")
      selected.concat(changed) if categories.includes?("changed")
      batches << EndpointBatch.new(selected, current_scope || (added + changed), current_scope.nil?)
    end
    if categories.includes?("removed")
      batches << EndpointBatch.new(removed, previous_scope || removed, previous_scope.nil?)
    end
    batches
  end

  def self.change_categories(changes : Array(String)) : Array(String)
    changes.empty? ? DEFAULT_CHANGES : DIFF_CHANGES & changes
  end

  # Global output flags are already applied by the router, and remain valid
  # when a verb reads a report instead of scanning a path.
  def self.report_scan_args(scan_argv : Array(String)) : Array(String)
    scan_argv.reject { |arg| Noir::CLI::GLOBAL_FLAGS.includes?(arg) }
  end

  # `--exclude-path` / `--exclude-techs` are scan flags: they keep files or
  # techs out of the analysis, so a report gives them nothing to do.
  # `query --exclude` is the one that hides rows.
  REPORT_EXCLUDE_HINTS = {
    "--exclude-path"  => "path=<glob>",
    "--exclude-techs" => "tech=<name>",
  }

  def self.report_exclude_hint(args : Array(String)) : String?
    keys = args.compact_map { |arg| REPORT_EXCLUDE_HINTS[arg.split('=', 2)[0]]? }.uniq!
    return if keys.empty?
    "To hide endpoints of a report, use `noir query --exclude #{keys.join("` or `--exclude ")}`"
  end

  # Flags scan's parser would reject. Caught here so the verb keeps its exit
  # code 2 instead of scan's usage page and exit 1.
  # The value of a scan flag that takes one is skipped, so
  # `--exclude-path -vendor` names a path, not a flag.
  def self.unknown_flags(scan_argv : Array(String)) : Array(String)
    unknown = [] of String
    i = 0
    while i < scan_argv.size
      arg = scan_argv[i]
      i += 1
      next unless arg.starts_with?('-') && arg.size > 1
      name = arg.split('=', 2)[0]
      if flag = ScanFlags::FLAGS.find(&.names.includes?(name))
        i += 1 if flag.takes_value? && !flag.arg.optional_choice? && !arg.includes?('=')
      elsif !Legacy::LEGACY_FLAG_ALIASES.has_key?(name)
        unknown << arg
      end
    end
    unknown
  end

  # Flags `parse_common` takes for every verb.
  COMMON_FLAGS = %w[--help --full --count --from --format --limit]

  # `noir query --no-gaurd`: a token neither the verb nor scan knows. It is
  # named as not being the verb's own (a query filter), and the hint opens
  # the verb's help, which lists those. Scan's help is only offered when the
  # verb scans: with `--from`, no scan flag applies.
  def self.unknown_flag_message(verb : String, unknown : Array(String), verb_flags : Array(String),
                                scanning : Bool) : String
    kind = verb == "query" ? "query filter" : "#{verb} flag"
    names = unknown.map(&.split('=', 2)[0]).uniq!
    candidates = verb_flags + COMMON_FLAGS
    candidates += ScanFlags::FLAGS.flat_map(&.names).select(&.starts_with?("--")) if scanning
    guesses = names.compact_map do |name|
      next unless name.starts_with?("--")
      guess = Levenshtein.find(name, candidates, 2)
      next unless guess
      names.size == 1 ? guess : "#{guess} for #{name}"
    end
    message = if names.size == 1
                "#{names[0]} is not a #{kind}#{" or a scan flag" if scanning}"
              else
                "#{names.join(", ")} are not #{kind}s#{" or scan flags" if scanning}"
              end
    message += " (did you mean #{guesses.join(", ")}?)" unless guesses.empty?
    help = "Run `noir #{verb} --help`"
    help += " for the #{kind}s, or `noir scan --help` for the scan flags it accepts" if scanning
    "#{message}. #{help}."
  end

  # Reads the endpoints of a `-f json` document or a `-f jsonl` stream, or
  # the `changes` categories of a `noir scan --diff-* -f json` report.
  # Passive findings and failure lines (jsonl) are told apart by shape.
  def self.load_report(path : String, changes : Array(String)? = nil) : Array(EndpointBatch)
    text = File.read(path)
    # A `-f json` document parses whole; a `-f jsonl` stream does not (or is
    # a single endpoint line), so it falls back to one object per line.
    report = false
    objects = begin
      doc = JSON.parse(text)
      if doc.as_h? && (list = doc["endpoints"]?)
        report = true
        list.as_a? || Noir::CLI.die("--from #{path}: expected `endpoints` to be an array", EXIT_USAGE)
      elsif doc.as_h? && DIFF_CHANGES.all? { |category| doc[category]?.try(&.as_a?) }
        Noir::CLI.die("--from #{path} is a diff report, which `noir query` reads", EXIT_USAGE) unless changes
        categories = change_categories(changes)
        current = categories.any? { |category| category != "removed" }
        added = current ? report_endpoints(doc["added"].as_a, path, "added") : [] of Endpoint
        changed = current ? report_endpoints(doc["changed"].as_a, path, "changed") : [] of Endpoint
        removed = categories.includes?("removed") ? report_endpoints(doc["removed"].as_a, path, "removed") : [] of Endpoint
        return diff_batches(categories, added, changed, removed)
      else
        [doc]
      end
    rescue JSON::ParseException
      text.each_line.compact_map { |line| line.blank? ? nil : JSON.parse(line) }.to_a
    end
    endpoints = report_endpoints(objects, path, report ? "endpoints" : nil)
    if !report && endpoints.empty?
      Noir::CLI.die("--from #{path}: not a noir report (expected `noir scan -f json` or `-f jsonl` output)", EXIT_USAGE)
    end
    if changes.try(&.present?)
      Noir::CLI.die("--change needs a diff, and --from #{path} is not a diff report (`noir scan --diff-ref <rev> -f json`)", EXIT_USAGE)
    end
    [EndpointBatch.new(endpoints, endpoints)]
  rescue ex : IO::Error | JSON::ParseException | JSON::SerializableError | ArgumentError
    Noir::CLI.die("--from #{path}: #{ex.message}", EXIT_USAGE)
  end

  private def self.report_endpoints(objects : Array(JSON::Any), path : String, category : String? = nil) : Array(Endpoint)
    objects.each_with_index.compact_map do |obj, index|
      fields = obj.as_h?
      has_url = fields.try(&.has_key?("url")) || false
      has_method = fields.try(&.has_key?("method")) || false
      unless has_url && has_method
        if name = category
          Noir::CLI.die("--from #{path}: expected `#{name}[#{index}]` to contain an endpoint with `url` and `method`", EXIT_USAGE)
        end
        next
      end
      Endpoint.from_json(obj.to_json)
    end.to_a
  end

  # Guards that gate *who* may call the route. Rate limiting and CSRF checks
  # are guards the augmentor records, but neither stops an anonymous caller,
  # and "no auth" is what `--no-guard` asks.
  NON_AUTH_GUARD_KINDS = {"rate_limit_guard", "csrf_guard"}

  private def self.access_evidence_tag?(tag : Tag) : Bool
    tag.guard? || tag.name.in?("anonymous", "denied") || !tag.requires.nil?
  end

  def self.auth_guard_names(endpoint : Endpoint) : Array(String)
    open_tags, guard_tags = endpoint.tags.select { |tag| access_evidence_tag?(tag) }.partition do |tag|
      if clauses = tag.requires
        clauses.all? { |clause| clause.any_of.any?(&.kind.anonymous?) }
      else
        tag.name == "anonymous"
      end
    end
    if context = endpoint.ai_context
      names = context.guards.compact_map do |entry|
        next if NON_AUTH_GUARD_KINDS.includes?(entry.kind)
        # Older reports may have promoted a tag that admits anonymous callers
        # into a context guard. Keep evidence from other layers.
        next if open_tags.any? { |tag| tag.tagger == entry.source && tag.guard_name == entry.name }
        entry.name
      end
      return names.uniq! unless names.empty?
    end
    guard_tags.map(&.guard_name).uniq!
  end

  # Signals worth filtering on: the route/detector/method ones restate
  # method, url and tech, and would make `--signal any` match everything.
  def self.derived_signals(context : AIContext?) : Array(AIContextEntry)
    return [] of AIContextEntry unless context
    context.signals.reject { |s| RESTATING_SIGNAL_SOURCES.includes?(s.source) }
  end

  # Evidence tying an endpoint to a file (`reach`). `path` is set only when
  # the evidence sits in a different file than the row's `path` (a shared
  # basename, a merged copy), so the agent is never sent to the wrong file.
  struct Via
    include JSON::Serializable
    property kind : String
    @[JSON::Field(ignore_serialize: name.nil?)]
    property name : String?
    @[JSON::Field(ignore_serialize: line.nil?)]
    property line : Int32?
    @[JSON::Field(ignore_serialize: path.nil?)]
    property path : String?

    def initialize(@kind, @name = nil, @line = nil, @path = nil)
    end

    def to_text : String
      String.build do |io|
        io << kind
        io << ':' << name if name
        if p = path
          io << '@' << p
          io << ':' << line if line
        elsif line
          io << '@' << line
        end
      end
    end
  end

  RESTATING_SIGNAL_SOURCES = {"route", "detector", "http_method"}

  # One output row. Compact by default: a projection of what `Endpoint`
  # already carries, empty buckets omitted. `--full` carries the unchanged
  # endpoint instead, so an agent escalates without learning a second schema.
  struct Row
    include JSON::Serializable
    property method : String
    property url : String
    @[JSON::Field(ignore_serialize: path.nil?)]
    property path : String?
    @[JSON::Field(ignore_serialize: line.nil?)]
    property line : Int32?
    # How many files declare this route (the optimizer merges copies). Set
    # only above one, so the agent knows `path` is one of several.
    @[JSON::Field(ignore_serialize: declarations.nil?)]
    property declarations : Int32?
    # The monorepo project the route belongs to (`details.project`); set only
    # when it has one.
    @[JSON::Field(ignore_serialize: project.nil?)]
    property project : String?
    @[JSON::Field(ignore_serialize: tech.nil?)]
    property tech : String?
    @[JSON::Field(ignore_serialize: handler.nil?)]
    property handler : Handler?
    @[JSON::Field(ignore_serialize: !resolution.try(&.present?))]
    property resolution : Hash(String, String)?
    @[JSON::Field(ignore_serialize: params.empty?)]
    property params = [] of String
    @[JSON::Field(ignore_serialize: tags.empty?)]
    property tags = [] of String
    @[JSON::Field(ignore_serialize: guards.empty?)]
    property guards = [] of String
    @[JSON::Field(ignore_serialize: sinks.empty?)]
    property sinks = [] of String
    @[JSON::Field(ignore_serialize: signals.empty?)]
    property signals = [] of String
    @[JSON::Field(ignore_serialize: callees.empty?)]
    property callees = [] of String
    @[JSON::Field(ignore_serialize: matched_by.nil?)]
    property matched_by : String?
    @[JSON::Field(ignore_serialize: calls.empty?)]
    property calls = [] of ServiceCall
    @[JSON::Field(ignore_serialize: called_by.empty?)]
    property called_by = [] of ServiceEdge
    @[JSON::Field(ignore_serialize: via.empty?)]
    property via = [] of Via
    @[JSON::Field(ignore_serialize: nearest_line.nil?)]
    property nearest_line : Int32?
    @[JSON::Field(ignore_serialize: endpoint.nil?)]
    property endpoint : Endpoint?

    def initialize(@method, @url)
    end

    def self.build(endpoint : Endpoint, full : Bool) : Row
      full ? self.full(endpoint) : compact(endpoint)
    end

    def self.full(endpoint : Endpoint) : Row
      row = new(endpoint.method, endpoint.url)
      row.endpoint = endpoint
      row
    end

    def self.compact(endpoint : Endpoint) : Row
      row = new(endpoint.method, endpoint.url)
      if location = Inspect.primary_declaration(endpoint)
        row.path = location.path
        row.line = location.line
        copies = endpoint.details.code_paths.size
        row.declarations = copies if copies > 1
      end
      row.project = endpoint.details.project unless endpoint.details.project.empty?
      row.tech = endpoint.details.technology
      row.calls = endpoint.calls
      row.called_by = endpoint.called_by
      row.handler = endpoint.handler
      row.resolution = endpoint.resolution
      row.params = endpoint.params.map { |p| "#{p.name}:#{p.param_type}" }
      row.tags = endpoint.tags.map(&.name).uniq!
      row.callees = endpoint.callees.map(&.name).uniq!
      row.guards = Inspect.auth_guard_names(endpoint)
      if context = endpoint.ai_context
        row.sinks = context.sinks.map(&.kind).uniq!
        row.signals = Inspect.derived_signals(context).map do |signal|
          signal.kind == "priority_review" ? "priority_review:#{signal.name}" : signal.kind
        end.uniq!
      end
      row
    end

    def to_text : String
      # `--full` carries the record and nothing else; text has one shape.
      if ep = endpoint
        row = Row.compact(ep)
        row.matched_by = matched_by
        row.via = via
        row.nearest_line = nearest_line
        return row.to_text
      end
      String.build do |io|
        io << method << ' ' << url
        if p = path
          io << "  " << p
          io << ':' << line if line
          io << "  declarations=" << declarations if declarations
        end
        io << "  project=" << project if project
        io << "  " << tech if tech
        io << "  matched_by=" << matched_by if matched_by
        if h = handler
          io << "  handler=" << h.name
          if hp = h.path
            io << '@' << hp
            io << ':' << h.line if h.line
          end
        end
        if (marks = resolution) && marks.present?
          io << "  resolution=" << marks.join(',') { |claim, how| "#{claim}:#{how}" }
        end
        {"guards", guards, "sinks", sinks, "signals", signals, "tags", tags}.each_slice(2) do |(label, values)|
          io << "  " << label << '=' << values.as(Array(String)).join(',') unless values.as(Array(String)).empty?
        end
        io << "  via=" << via.join(',', &.to_text) unless via.empty?
      end
    end
  end

  # Directories that hold copies of an app's code rather than the app:
  # juice-shop keeps a snippet of every route under `data/static/codefixes/`
  # and the optimizer merges it with the real `server.ts` declaration.
  COPY_DIRS = Set{"codefixes", "fixtures", "fixture", "snippets", "samples", "examples", "example", "vendor", "node_modules", "test", "tests", "__tests__", "spec", "testdata"}

  # The declaration the compact row names when the optimizer merged several
  # files into one endpoint: the first one that is not under a copy
  # directory, else the first. Scan order is kept otherwise, since analyzers
  # put the declaring file first and its include chain after it (Django's
  # `apps.py` before `urls.py`).
  # `declarations` indicates when the directory-name heuristic affected the result.
  def self.primary_declaration(endpoint : Endpoint) : PathInfo?
    paths = endpoint.details.code_paths
    paths.find { |cp| cp.path.split('/').none? { |seg| COPY_DIRS.includes?(seg) } } || paths.first?
  end

  # Prints rows in `common.format` and returns the exit code. `-f text`
  # always prints the compact line; `json`/`jsonl` honour `--full`.
  def self.emit(rows : Array(Row), common : Common, io : IO = STDOUT) : Int32
    if limit = common.limit
      rows = rows.first(limit)
    end
    if common.count
      io.puts rows.size
    else
      case common.format
      when "json" then io.puts rows.to_pretty_json
      when "text" then rows.each { |row| io.puts row.to_text }
      else             rows.each { |row| io.puts row.to_json }
      end
    end
    rows.empty? ? EXIT_NO_MATCH : EXIT_MATCH
  end

  extend Noir::RouteMatcher
  alias Match = Noir::RouteMatcher::Match
  PLACEHOLDER_CHAR = Noir::RouteMatcher::PLACEHOLDER_CHAR

  # Follow serialized service edges breadth-first. Each project/method/URL
  # is visited once, so a cycle cannot expand the trace indefinitely.
  def self.service_trace_rows(matches : Array(Match), endpoints : Array(Endpoint), full : Bool) : Array(Row)
    index = endpoints.to_h { |endpoint| {NoirAIContext::ServiceGraph.reference(endpoint), endpoint} }
    rows = matches.map do |match|
      row = Row.build(match.endpoint, full)
      row.matched_by = match.matched_by
      row
    end
    queue = matches.map { |match| {match.endpoint, match.matched_by, nil.as(Via?)} }
    seen = matches.map { |match| NoirAIContext::ServiceGraph.reference(match.endpoint) }.to_set
    cursor = 0
    while cursor < queue.size
      endpoint, matched_by, via = queue[cursor]
      cursor += 1
      if via
        row = Row.build(endpoint, full)
        row.matched_by = matched_by
        row.via << via
        rows << row
      end
      endpoint.calls.each do |call|
        call.matches.each do |edge|
          next unless callee = index[edge.endpoint]?
          next unless seen.add?(edge.endpoint)
          evidence = Via.new("service_call", "#{endpoint.details.project}: #{endpoint.method} #{endpoint.url}", edge.line, edge.path)
          queue << {callee, edge.matched_by, evidence}
        end
      end
    end
    rows
  end

  # Nearest declared routes for a miss: most shared leading segments
  # (case-insensitive, placeholders count), then the closest spelling of the
  # first segment that differs (`/rest/baskets/3` → `/rest/basket/:id`), then
  # the closest length. Any method: the row names it, and "that path exists,
  # but as PATCH" is the answer a miss most often needs.
  def self.candidates(endpoints : Array(Endpoint), path : String, limit = 5) : Array(Row)
    wanted = strip_trailing_slash(request_target(path)).split('/').reject(&.empty?)
    scored = endpoints.compact_map do |endpoint|
      segments = normalize(request_path(endpoint.url)).split('/').reject(&.empty?)
      shared = 0
      literal = 0
      segments.each_with_index do |seg, i|
        break unless (w = wanted[i]?) && (seg.compare(w, case_insensitive: true) == 0 || seg.matches?(PLACEHOLDER_CHAR))
        literal += 1 unless seg.matches?(PLACEHOLDER_CHAR)
        shared += 1
      end
      typo = if (seg = segments[shared]?) && (w = wanted[shared]?)
               Levenshtein.distance(seg.downcase, w.downcase)
             else
               Int32::MAX
             end
      # A catch-all shares every segment with everything; it is only a
      # candidate when some literal text agrees or a segment is a near miss.
      next if literal == 0 && typo > 1
      {shared, typo, (segments.size - wanted.size).abs, endpoint}
    end
    scored.sort_by! { |shared, typo, delta, ep| {-shared, typo, delta, ep.url} }
    scored.first(limit).map { |_, _, _, ep| Row.compact(ep) }
  end

  # When only a catch-all answered (`/*unmatched_route`, an SPA fallback),
  # the request may be a typo of a real route: the nearest declared routes,
  # wildcard routes left out. Empty when any match is exact or a pattern.
  def self.wildcard_only_candidates(endpoints : Array(Endpoint), matches : Array(Match), path : String) : Array(Row)
    return [] of Row if matches.empty? || matches.any? { |m| !{"wildcard", "prefix", "wildcard_ci", "prefix_ci"}.includes?(m.matched_by) }
    wildcard_urls = matches.map(&.endpoint.url).to_set
    candidates(endpoints, path).reject { |row| wildcard_urls.includes?(row.url) }
  end

  # ---- reach: file[:line] → endpoints that touch it -----------------------

  private class ReachPath
    @base : String?
    @path : String
    @windows : Bool
    @windows_path : String
    @matches = {} of String => Bool

    def initialize(file : String)
      path = read_path(file)
      spelling = path.to_posix(mappings: false).to_s
      # An explicit path identifies one file. A bare name or unanchored
      # path is a suffix, which is also useful for reports from another machine.
      @base = Dir.current if path.anchor || spelling.starts_with?("./") || spelling.starts_with?("../")
      @path = normalize(path)
      @windows = path.windows?
      @windows_path = (@base || @windows) ? @path : normalize(Path.windows(file))
    end

    def matches?(recorded : String?) : Bool
      return false if recorded.nil? || recorded.empty?
      @matches.fetch(recorded) do
        path = read_path(recorded)
        key = normalize(path)
        matched = if @base
                    path.windows? == @windows && key == @path
                  else
                    suffix_matches?(key, path.windows? ? @windows_path : @path)
                  end
        @matches[recorded] = matched
      end
    end

    private def read_path(spelling : String) : Path
      return Path.windows(spelling) if spelling.matches?(/\A[A-Za-z]:[\\\/]/)

      # A Windows network share also supplies its own path syntax. Keep
      # unmarked paths native, where a backslash can be part of a name.
      if spelling.starts_with?("\\\\")
        network_path = Path.windows(spelling)
        return network_path if network_path.drive
      end
      Path.new(spelling)
    end

    private def normalize(path : Path) : String
      if (base = @base) && path.relative? && path.windows? == Path::Kind.native.windows?
        path = path.expand(base)
      end
      normalized = path.normalize.to_posix(mappings: false).to_s
      path.windows? ? normalized.downcase : normalized
    end

    private def suffix_matches?(path : String, suffix : String) : Bool
      path == suffix ||
        (path.ends_with?(suffix) && path.byte_at(path.bytesize - suffix.bytesize - 1) == '/'.ord)
    end
  end

  # Every endpoint with evidence in `file`, each with its `via` list; with
  # `line`, evidence is ordered by distance and `nearest_line` is set.
  # The index stores declaration lines, so `:line` affects ordering only.
  def self.reach(endpoints : Array(Endpoint), file : String, line : Int32?, full : Bool) : Array(Row)
    target = ReachPath.new(file)
    rows = endpoints.compact_map do |endpoint|
      via = [] of Via
      declared = nil
      endpoint.details.code_paths.each do |cp|
        next unless target.matches?(cp.path)
        declared ||= cp
        via << Via.new("route", nil, cp.line, cp.path)
      end
      if handler = endpoint.handler
        add_handler_evidence(via, target, handler.location)
        if locations = handler.other_locations
          locations.each { |location| add_handler_evidence(via, target, location) }
        end
      end
      endpoint.callees.each do |callee|
        via << Via.new("callee", callee.name, callee.line, callee.path) if target.matches?(callee.path)
      end
      # Signals are derived from the other buckets, not located in the file.
      if context = endpoint.ai_context
        {"callee" => context.callees, "guard" => context.guards, "source" => context.sources, "sink" => context.sinks,
         "validator" => context.validators}.each do |kind, entries|
          entries.each do |entry|
            via << Via.new(kind, entry.name, entry.line, entry.path) if target.matches?(entry.path)
          end
        end
      end
      # A scan report can carry the original guard tags without AI context.
      endpoint.tags.each do |tag|
        next unless tag.guard?
        name = tag.guard_name
        if target.matches?(tag.path)
          via << Via.new("guard", name, tag.line, tag.path)
        end
        if clauses = tag.requires
          clauses.each do |clause|
            via << Via.new("guard", name, clause.line, clause.path) if target.matches?(clause.path)
          end
        end
      end
      next if via.empty?
      row = Row.build(endpoint, full)
      # The row names the declaration in *this* file, not whichever merged
      # copy the optimizer listed first.
      if declared && !full
        row.path = declared.path
        row.line = declared.line
      end
      # Older reports may use line 0 for an unknown location.
      row.line = nil if (declared_line = row.line) && declared_line <= 0
      own = row.path
      via.map! do |evidence|
        evidence.line = nil if (evidence_line = evidence.line) && evidence_line <= 0
        # Full rows have no top-level path. Keep their evidence self-contained.
        evidence.path = nil if evidence.path == own
        evidence
      end
      # Static assets and merged copies repeat the same evidence verbatim.
      via.uniq! { |v| {v.kind, v.name, v.line, v.path} }
      if line
        via.sort_by! { |v| (l = v.line) ? (l - line).abs : Int32::MAX }
      end
      row.via = via
      row.nearest_line = via.first.line if line
      row
    end
    if line
      rows.sort_by! { |row| (l = row.nearest_line) ? (l - line).abs : Int32::MAX }
    end
    rows
  end

  private def self.add_handler_evidence(via : Array(Via), target : ReachPath, location : Handler::Location)
    if target.matches?(location.path)
      via << Via.new("handler", location.name, location.line, location.path)
    end
    if target.matches?(location.dispatch_path)
      via << Via.new("dispatch", location.name, path: location.dispatch_path)
    end
  end

  # ---- query: AND-ed filters, comma lists OR ------------------------------

  record Filters,
    methods : Array(String) = [] of String,
    url : String? = nil,
    path : String? = nil,
    projects : Array(String) = [] of String,
    handler : String? = nil,
    techs : Array(String) = [] of String,
    tags : Array(String) = [] of String,
    params : Array(String) = [] of String,
    param_types : Array(String) = [] of String,
    protocols : Array(String) = [] of String,
    guard : Bool? = nil,
    sinks : Array(String) = [] of String,
    sources : Array(String) = [] of String,
    signals : Array(String) = [] of String,
    validators : Array(String) = [] of String,
    # At least one claim marked with one of these (`Endpoint#resolution`).
    resolutions : Array(String) = [] of String,
    # Access atoms as `Access::Atom#to_s` spells them; an `unresolved` atom
    # spells no fragment, so a bare `unresolved` matches any.
    requires : Array(String) = [] of String,
    reachable_by : Access::Atom? = nil,
    # One OR list per `--seen-in`; the lists AND (see QueryCommand).
    seen_in : Array(Array(String)) = [] of Array(String),
    not_seen_in : Array(String) = [] of String,
    behind_gateway : Bool? = nil,
    # Read once per query by `with_gateway_rules`: a rule covers routes other
    # than its own row, so one endpoint alone cannot say.
    gateway_rules : Array(GatewayRule)? = nil do
    # Query flags and interactive filters share the same input rules.
    # Keep literal spaces and commas inside a single route pattern.
    def self.split_value(value : String?, *, single_pattern : Bool) : Array(String)
      return [] of String if value.nil?
      return value.blank? ? [] of String : [value] if single_pattern
      value.split(',').map(&.strip).reject(&.empty?)
    end

    # Structured route criteria. Callers supply OR lists, with one list
    # per repeated seen-in condition. URL and path are literal patterns.
    def self.routes(*, methods = [] of String, url : String? = nil, path : String? = nil,
                    techs = [] of String, protocols = [] of String, seen_in = [] of Array(String)) : self
      new(methods: methods.map(&.upcase), url: url, path: path, techs: techs,
        protocols: protocols, seen_in: seen_in)
    end

    def matches?(endpoint : Endpoint, definite : Bool = false) : Bool
      return false unless methods.empty? || Inspect.method_listed?(methods, endpoint.method)
      return false unless (u = url).nil? || Inspect.glob_or_substring?(u, endpoint.url)
      return false unless (p = path).nil? || endpoint.details.code_paths.any? { |cp| Inspect.path_glob?(p, cp.path) }
      return false unless projects.empty? || projects.any? { |wanted| Inspect.project_matches?(wanted, endpoint.details.project) }
      return false unless (h = handler).nil? || endpoint.handler.try { |eh| Inspect.glob_or_substring?(h, eh.name) || Inspect.path_glob?(h, eh.path || "") }
      return false unless techs.empty? || (Inspect.technologies(endpoint) & techs).present?
      unless seen_in.empty? && not_seen_in.empty?
        views = Inspect.views(endpoint)
        # No technology at all (a hand-made or foreign report) says nothing
        # about where the route was seen, so it is neither "in the spec" nor
        # "missing from the spec".
        return false if views.empty?
        return false unless seen_in.all? { |listed| (views & listed).present? }
        return false if (views & not_seen_in).present?
      end
      unless (b = behind_gateway).nil?
        return false if endpoint.internal || endpoint.non_http?
        return false unless b == Inspect.behind_gateway?(endpoint, gateway_rules || [] of GatewayRule)
      end
      return false unless tags.empty? || endpoint.tags.any? { |t| tags.includes?(t.name) }
      # One parameter has to satisfy both `--param` and `--param-type`.
      unless params.empty? && param_types.empty?
        return false unless endpoint.params.any? { |p| param_matches?(p) }
      end
      return false unless protocols.empty? || protocols.includes?(endpoint.protocol)
      return false unless resolutions.empty? || endpoint.resolution.try(&.values.any? { |how| resolutions.includes?(how) })
      context = endpoint.ai_context
      unless (g = guard).nil?
        # An outbound client declaration (Feign, `@HttpExchange`) is not served
        # here, so it is neither guarded nor open.
        return false if endpoint.internal
        return false unless g == !Inspect.auth_guard_names(endpoint).empty?
      end
      return false unless Inspect.bucket_matches?(sinks, context.try(&.sinks))
      return false unless Inspect.bucket_matches?(sources, context.try(&.sources))
      return false unless Inspect.bucket_matches?(signals, Inspect.derived_signals(context))
      return false unless Inspect.bucket_matches?(validators, context.try(&.validators))
      unless requires.empty? && reachable_by.nil?
        return false if endpoint.internal
        clauses = Access.of(endpoint)
        return false unless requires.empty? || clauses.any?(&.any_of.any? { |atom| requires.includes?(atom.to_s) })
        if principal = reachable_by
          cell = Access.cell(clauses, principal)
          # An `--exclude` drops only what the principal certainly reaches: a
          # route behind a guard noir could not read stays for review.
          return false if definite ? cell != true : cell == false
        end
      end
      true
    end

    private def param_matches?(param : Param) : Bool
      return false unless params.empty? || params.any? do |name|
                            param.param_type == "header" ? name.compare(param.name, case_insensitive: true) == 0 : name == param.name
                          end
      param_types.empty? || param_types.includes?(param.param_type) || param_types.includes?(param.request_type)
    end
  end

  # Every technology that reported the endpoint; `technologies` is only
  # serialized once two contributed.
  def self.technologies(endpoint : Endpoint) : Array(String)
    endpoint.details.technologies.empty? ? [endpoint.details.technology.presence].compact : endpoint.details.technologies
  end

  def self.views(endpoint : Endpoint) : Array(String)
    technologies(endpoint).map { |technology| NoirTechs.view(technology) }.uniq!
  end

  # ---- --behind-gateway: which routes a gateway rule covers ---------------

  # A gateway row read as a rule. `path` is the comparable form (see
  # `gateway_key`), `url` the row as reported, for the evidence.
  record GatewayRule, type : String, path : String, url : String, method : String, location : PathInfo?, string_prefix : Bool, ignore_case : Bool = false do
    # A prefix rule on `/` covers everything, and is as often a static file
    # server in front of nothing (#3565), so it is not coverage.
    def catch_all? : Bool
      type == "prefix" && path == "/"
    end

    def covers?(route : String, route_method : String) : Bool
      return false unless ::synthetic_any_method?(method) || method == route_method.upcase
      route = route.downcase if ignore_case
      return route == path if type == "exact"
      return route.starts_with?(path) if string_prefix || catch_all?
      route == path || route.starts_with?("#{path}/")
    end

    def via : Via
      Via.new("gateway_#{type}", url, location.try(&.line), location.try(&.path))
    end
  end

  # Match types by the path-type tag each analyzer records. Apache's
  # `<Location>` and `ProxyPass` front the route; its Alias, Redirect and
  # RewriteRule rows answer at the server. HAProxy `path_dir` matches a
  # segment anywhere, so it is no prefix.
  GATEWAY_PATH_TYPES = {
    "nginx-path-type"          => {"prefix" => "prefix", "prefix-stop" => "prefix", "exact" => "exact"},
    "ingress-path-type"        => {"prefix" => "prefix", "exact" => "exact"},
    "gateway-path-type"        => {"pathprefix" => "prefix", "exact" => "exact"},
    "virtualservice-path-type" => {"prefix" => "prefix", "exact" => "exact"},
    "kong-path-type"           => {"prefix" => "prefix"},
    "haproxy-path-type"        => {"prefix" => "prefix", "exact" => "exact"},
    "apache-path-type"         => {"prefix" => "prefix", "proxy" => "prefix"},
    "traefik-path-type"        => {"prefix" => "prefix"},
  }
  # The tag that marks a row as the rewritten upstream path, not a rule a
  # client request meets.
  GATEWAY_REWRITE_SOURCES = {"ingress-path-type" => "ingress-source", "gateway-path-type" => "gateway-source",
                             "virtualservice-path-type" => "virtualservice-source"}
  # A subtree spelled in the URL: `/api/*`, `/api/**`, `{proxy+}`, `{**rest}`,
  # `:path*`, wrangler's `/api*`.
  GATEWAY_SUBTREE = %r{(?:/\*\*|/\{\*{1,2}[^{}/]*\}|/\{[^{}/]+\+\}|/:\w+\*|\*)\z}
  # Gateways that record no path-type tag, so the URL's shape says. Spring
  # PathPattern and Apigee's `MatchesPath` read a lone `*` as one segment.
  GATEWAY_URL_TECHS = Set{"apigee", "apisix", "aws_cdk", "aws_cloudformation", "cloudflare_wrangler", "kamal", "krakend",
                          "ocelot", "serverless_framework", "spring_cloud_gateway", "terraform", "traefik", "tyk", "vercel", "yarp"}
  GATEWAY_STAR_SEGMENT_TECHS = Set{"apigee", "spring_cloud_gateway"}

  # `exact`, `prefix`, or nil when the row is no rule this version reads.
  # Regex and implementation-specific rules require an exact merge. `envoy_gateway_rules` reads
  # Envoy rules and their methods separately.
  def self.gateway_rule_type(endpoint : Endpoint) : String?
    return if endpoint.regex_path?
    types = endpoint.tags.compact_map do |tag|
      gateway_tag_type(endpoint, tag)
    end
    technologies(endpoint).each do |technology|
      next unless GATEWAY_URL_TECHS.includes?(technology)
      if type = gateway_url_type(endpoint, technology)
        types << type
      end
    end
    types.includes?("prefix") ? "prefix" : types.first?
  end

  private def self.gateway_tag_type(endpoint : Endpoint, tag : Tag) : String?
    type = GATEWAY_PATH_TYPES[tag.name]?.try(&.[tag.description]?) || return
    if source = GATEWAY_REWRITE_SOURCES[tag.name]?
      origins = endpoint.tags.select(&.name.==(source))
      return if origins.present? && origins.all?(&.description.==("rewrite"))
    end
    type
  end

  private def self.gateway_string_prefix(endpoint : Endpoint) : Tag?
    endpoint.tags.find do |tag|
      Noir::RouteMatcher::STRING_PREFIX_TAGS[tag.name]?.try(&.includes?(tag.description)) &&
        gateway_tag_type(endpoint, tag) == "prefix"
    end
  end

  private def self.gateway_url_type(endpoint : Endpoint, technology : String) : String?
    only = ->(name : String, values : Array(String)) do
      found = endpoint.tags.select(&.name.==(name))
      found.present? && found.all? { |tag| values.includes?(tag.description) }
    end
    case technology
    when "kamal" then return only.call("kamal-source", ["proxy"]) ? "prefix" : "exact"
    when "tyk" then return endpoint.tags.any?(&.name.==("tyk-policy")) ? "exact" : "prefix" # listen_path
    when "traefik" then return "exact"                                                      # PathPrefix requires analyzer evidence.
    when "apigee"
      return "prefix" unless endpoint.tags.any?(&.name.==("apigee-flow")) # BasePath
    when "vercel"
      return if only.call("vercel-rule", ["redirect", "header"])
    end
    url = endpoint.url
    return "exact" unless url.matches?(GATEWAY_SUBTREE)
    return if GATEWAY_STAR_SEGMENT_TECHS.includes?(technology) && url.ends_with?("/*")
    "prefix"
  end

  # The path as rules compare it: no query, every whole-segment placeholder
  # spelled `{}` (as the optimizer's dedup does). Keep the trailing slash
  # for exact and string-prefix rules.
  private def self.gateway_key(url : String) : String
    Noir::URLPath.unify_path_placeholders(request_path(url).split('#', 2)[0].split('?', 2)[0])
  end

  private def self.gateway_rule_path(url : String, type : String, string_prefix : Bool) : String
    return gateway_key(url) if type == "exact" || string_prefix
    strip_trailing_slash(gateway_key(url.sub(GATEWAY_SUBTREE, ""))).presence || "/"
  end

  private def self.envoy_gateway_rules(endpoint : Endpoint) : Array(GatewayRule)
    path = Noir::URLPath.before_query_or_fragment(request_path(endpoint.url))
    endpoint.tags.compact_map do |tag|
      next unless tag.name == "envoy-route"
      match, _, method = tag.description.partition(' ')
      next if method.empty?
      next unless match.in?("exact", "prefix", "segment-prefix")
      type = match == "exact" ? "exact" : "prefix"
      location = tag.path.try { |file| PathInfo.new(file, tag.line) }
      GatewayRule.new(type, path, endpoint.url, method, location, match == "prefix")
    end
  end

  private def self.caddy_gateway_rule(endpoint : Endpoint, location : PathInfo?) : GatewayRule?
    origins = endpoint.tags.select(&.name.==("caddy-source"))
    return if origins.present? && origins.all?(&.description.in?("redir", "respond"))
    path = request_path(endpoint.url)
    return unless path.starts_with?('/') || path == "*"
    # Caddy treats a single final `*` as a string prefix, preserving any
    # slash before it. Other globs, placeholders and escapes need a matcher.
    return if path.matches?(/[%?#\[\]{}\\]/)
    prefix = path.ends_with?('*')
    path = path.rchop('*').presence || "/" if prefix
    return if path.includes?('*')
    type = prefix ? "prefix" : "exact"
    GatewayRule.new(type, path.downcase, endpoint.url, endpoint.method.upcase, location, prefix, ignore_case: true)
  end

  private def self.haproxy_casefold_rules(endpoint : Endpoint) : Array(GatewayRule)
    path = Noir::URLPath.before_query_or_fragment(request_path(endpoint.url)).downcase
    endpoint.tags.compact_map do |tag|
      next unless tag.name == "haproxy-ignore-case" && tag.description.in?("exact", "prefix")
      location = tag.path.try { |file| PathInfo.new(file, tag.line) }
      GatewayRule.new(tag.description, path, endpoint.url, "ANY", location, tag.description == "prefix", ignore_case: true)
    end
  end

  def self.gateway_rules(endpoints : Array(Endpoint)) : Array(GatewayRule)
    rules = [] of GatewayRule
    endpoints.each do |endpoint|
      next if endpoint.internal || endpoint.non_http?
      reported = views(endpoint)
      next unless reported.includes?("gateway")
      rules.concat(envoy_gateway_rules(endpoint)) if endpoint.tags.any?(&.name.==("envoy-route"))
      rules.concat(haproxy_casefold_rules(endpoint)) if endpoint.tags.any?(&.name.==("haproxy-ignore-case"))
      paths = endpoint.details.code_paths
      # The merge appends the gateway declaration last. Merged rows do not label the gateway file
      # separately.
      location = reported.size == 1 ? paths.first? : paths.last?
      if technologies(endpoint).includes?("caddy") && !endpoint.regex_path? && (rule = caddy_gateway_rule(endpoint, location))
        rules << rule
      end
      next unless type = gateway_rule_type(endpoint)
      # An Ingress rule routes every method; one folded into a code route
      # took that route's method (see the optimizer's `fold_proxy_routes`).
      any = ::synthetic_any_method?(endpoint.method) || endpoint.tags.any?(&.name.==("ingress-path-type"))
      prefix_tag = gateway_string_prefix(endpoint) if type == "prefix"
      if prefix_tag && (tag_path = prefix_tag.path)
        location = PathInfo.new(tag_path, prefix_tag.line)
      end
      string_prefix = !prefix_tag.nil?
      path = gateway_rule_path(endpoint.url, type, string_prefix)
      rules << GatewayRule.new(type, path, endpoint.url, any ? "ANY" : endpoint.method.upcase, location, string_prefix)
    end
    rules
  end

  # The longest rule covering the route, among the catch-all rules or the others.
  def self.gateway_rule(endpoint : Endpoint, rules : Array(GatewayRule), catch_all : Bool = false) : GatewayRule?
    return if endpoint.internal || endpoint.non_http?
    route = gateway_key(endpoint.url)
    best = nil
    rules.each do |rule|
      next unless rule.catch_all? == catch_all && rule.covers?(route, endpoint.method)
      best = rule if best.nil? || rule.path.size > best.path.size || (rule.path.size == best.path.size && rule.type == "exact" && best.type != "exact")
    end
    best
  end

  # Reported by a gateway itself (an exact merge), or under one of its rules.
  # A catch-all `/` merged into the route at `/` is still only a catch-all;
  # the rule's own row stays behind its gateway.
  def self.behind_gateway?(endpoint : Endpoint, rules : Array(GatewayRule)) : Bool
    return true if gateway_rule(endpoint, rules)
    views = views(endpoint)
    return false unless views.includes?("gateway")
    return true if views.size == 1
    # Caddy and newer Envoy reports can distinguish coverage from a redirect,
    # local response or upstream rewrite. Keep the fallback for other gateways.
    envoy_evidence = endpoint.tags.any?(&.name.==("envoy-route"))
    provenance_only = technologies(endpoint).any? do |tech|
      NoirTechs.view(tech) == "gateway" && tech != "caddy" && !(tech == "envoy" && envoy_evidence)
    end
    return false unless provenance_only
    !(gateway_rule_type(endpoint) == "prefix" && gateway_rule_path(endpoint.url, "prefix", !gateway_string_prefix(endpoint).nil?) == "/")
  end

  # `scope` is every endpoint the rules may come from: a diff queries only
  # the changed rows, and the rules in front of them did not change.
  def self.with_gateway_rules(filters : Filters, scope : Array(Endpoint)) : Filters
    return filters if filters.behind_gateway.nil? || filters.gateway_rules
    filters.copy_with(gateway_rules: gateway_rules(scope))
  end

  # `any` (or an empty bucket filter) is satisfied by a non-empty bucket.
  def self.bucket_matches?(wanted : Array(String), entries : Array(AIContextEntry)?) : Bool
    return true if wanted.empty?
    return false if entries.nil? || entries.empty?
    wanted.includes?("any") || entries.any? { |e| wanted.includes?(e.kind) }
  end

  # A glob when it looks like one, a substring otherwise. The glob is the
  # agent's, not the shell's: `*` and `**` match anything including `/`
  # (every Django URL ends in `/`, `*users*` has to find it), `?` one
  # character, `[...]` a class, and `{`, `}` are literal so a route with
  # `{id}` in it can be matched as written.
  GLOB_CHARS = /[*?\[]/

  def self.glob_or_substring?(pattern : String, value : String) : Bool
    return value.includes?(pattern) unless pattern.matches?(GLOB_CHARS)
    glob_regex(pattern).matches?(value)
  end

  # Reported paths carry the scan root (`corpus/app/routes/x.ts`), so a glob
  # written from inside the app (`routes/*`) also matches from any `/`.
  def self.path_glob?(pattern : String, value : String) : Bool
    return value.includes?(pattern) unless pattern.matches?(GLOB_CHARS)
    return glob_regex(pattern).matches?(value) if pattern.starts_with?('/') || pattern.starts_with?('*')
    glob_regex(pattern, anchored: false).matches?(value)
  end

  # A project is named by its directory under the scan base, so `services/orders`
  # is that project and not `services/orders-v2`. A glob (same rules as above)
  # matches the whole name. An endpoint with no project matches nothing.
  def self.project_matches?(wanted : String, project : String) : Bool
    return false if project.empty?
    return glob_regex(wanted).matches?(project) if wanted.matches?(GLOB_CHARS)
    wanted.chomp('/') == project
  end

  @@glob_regexes = Hash(String, Regex).new

  private def self.glob_regex(pattern : String, anchored : Bool = true) : Regex
    @@glob_regexes["#{anchored}:#{pattern}"] ||= begin
      body = String.build do |io|
        pattern.each_char do |c|
          case c
          when '*' then io << ".*"
          when '?' then io << '.'
          when '[' then io << '['
          when ']' then io << ']'
          else          io << Regex.escape(c.to_s)
          end
        end
      end
      Regex.new("#{anchored ? "\\A" : "(?:\\A|/)"}#{body}\\z")
    rescue ArgumentError
      # An unbalanced `[`: it was not a glob after all, so substring.
      Regex.new(Regex.escape(pattern))
    end
  end

  # Filter values that no endpoint can satisfy, so a typo (`--sink file`
  # for `file_io`) or a report scanned without `--ai-context` is said out
  # loud instead of returning an empty answer that looks final.
  def self.filter_warnings(endpoints : Array(Endpoint), filters : Filters) : Array(String)
    warnings = gateway_filter_warnings(endpoints, filters)
    warnings << GATEWAY_JOIN_NOTE if gateway_join?(filters)
    asks_context = !(filters.sinks.empty? && filters.sources.empty? && filters.signals.empty? && filters.validators.empty?)
    if asks_context && endpoints.none?(&.ai_context)
      warnings << "no endpoint carries ai_context; scan with --ai-context (or drop --from)"
      return warnings
    end
    if !filters.guard.nil? && endpoints.none? { |endpoint| endpoint.ai_context || endpoint.tags.any? { |tag| access_evidence_tag?(tag) } }
      warnings << "no endpoint carries ai_context or guard tags. Scan with --ai-context or -T to collect guard evidence"
    end
    access_atoms = filters.requires.dup
    if (principal = filters.reachable_by) && !(principal.kind.anonymous? || principal.kind.authenticated?)
      access_atoms << principal.to_s
    end
    # Without taggers every route reads as "no guard found", which
    # `--reachable-by anonymous` would return as the whole surface.
    if (access_atoms.present? || filters.reachable_by) && endpoints.present? && endpoints.all? { |e| Access.of(e).empty? }
      warnings << "no endpoint carries a guard tag, so every route reads as open; a report made without `-T` or `--ai-context` has none"
      access_atoms.clear
    end
    contexts = endpoints.compact_map(&.ai_context)
    {
      {"method", filters.methods, endpoints.map(&.method.upcase)},
      {"tech", filters.techs, endpoints.flat_map { |e| technologies(e) }},
      # `--not-seen-in spec` on a scan with no spec keeps every route, which
      # reads like a finding; this says there was nothing to compare with.
      {"view", (filters.seen_in.flatten + filters.not_seen_in).uniq, endpoints.flat_map { |e| views(e) }},
      {"tag", filters.tags, endpoints.flat_map(&.tags.map(&.name))},
      {"param", filters.params, endpoints.flat_map(&.params.map(&.name))},
      {"param type", filters.param_types, endpoints.flat_map { |e| e.params.flat_map { |p| [p.param_type, p.request_type] } }},
      {"project", filters.projects.reject(&.matches?(GLOB_CHARS)).map(&.chomp('/')), endpoints.map(&.details.project).reject(&.empty?)},
      {"protocol", filters.protocols, endpoints.map(&.protocol)},
      {"resolution", filters.resolutions, endpoints.flat_map { |e| e.resolution.try(&.values) || [] of String }},
      {"sink kind", filters.sinks, contexts.flat_map(&.sinks.map(&.kind))},
      {"source kind", filters.sources, contexts.flat_map(&.sources.map(&.kind))},
      {"signal kind", filters.signals, contexts.flat_map { |c| derived_signals(c).map(&.kind) }},
      {"validator kind", filters.validators, contexts.flat_map(&.validators.map(&.kind))},
      {"access atom", access_atoms, endpoints.flat_map { |e| Access.of(e).flat_map(&.any_of.map(&.to_s)) }},
    }.each do |label, wanted, seen|
      seen = seen.uniq.sort!
      unknown = wanted.reject do |k|
        k == "any" || seen.includes?(k) ||
          (label == "method" && method_listed?([k], "ANY") && seen.any? { |m| ::synthetic_any_method?(m) }) ||
          (label == "param" && endpoints.any? do |e|
            e.params.any? { |p| p.param_type == "header" && p.name.compare(k, case_insensitive: true) == 0 }
          end)
      end
      next if unknown.empty?
      # A signal the compact row hides (it restates method/url/tech) is not
      # "unknown"; say why it does not filter.
      if label == "signal kind"
        restating = contexts.flat_map { |c| c.signals.select { |s| RESTATING_SIGNAL_SOURCES.includes?(s.source) }.map(&.kind) }.uniq!
        hidden, unknown = unknown.partition { |k| restating.includes?(k) }
        warnings << "signal #{hidden.join(", ")} restates the row's method, url or tech and does not filter" unless hidden.empty?
        next if unknown.empty?
      end
      warnings << "no endpoint carries #{label} #{unknown.join(", ")}; in this report: #{seen.empty? ? "(none)" : seen.join(", ")}"
    end
    warnings
  end

  GATEWAY_JOIN_NOTE = "--seen-in/--not-seen-in join gateway rules to a route only on an exact method and path; for the routes under a prefix rule use --behind-gateway or --not-behind-gateway"

  def self.gateway_filter_warnings(endpoints : Array(Endpoint), filters : Filters, scope : Array(Endpoint) = endpoints) : Array(String)
    return [] of String if filters.behind_gateway.nil?
    filters = with_gateway_rules(filters, scope)
    if warning = catch_all_warning(endpoints, filters)
      return [warning]
    end
    return [] of String unless filters.gateway_rules.try(&.empty?)
    seen = scope.flat_map { |endpoint| views(endpoint) }.uniq!.sort!
    return [] of String if seen.includes?("gateway")
    ["no endpoint carries view gateway; in this report: #{seen.empty? ? "(none)" : seen.join(", ")}"]
  end

  # Routes that only a catch-all `/` rule covers are not counted as behind a
  # gateway; this says how many, and which rules, so the count is not silent.
  private def self.catch_all_warning(endpoints : Array(Endpoint), filters : Filters) : String?
    return unless (rules = filters.gateway_rules) && rules.any?(&.catch_all?)
    asked = filters.copy_with(behind_gateway: nil)
    under = endpoints.compact_map do |endpoint|
      next if !asked.matches?(endpoint) || behind_gateway?(endpoint, rules)
      gateway_rule(endpoint, rules, catch_all: true)
    end
    return if under.empty?
    named = under.compact_map(&.location).map { |l| l.line ? "#{l.path}:#{l.line}" : l.path }.uniq!
    "#{under.size} route#{under.size == 1 ? " is" : "s are"} under only a catch-all `/` gateway rule and not counted as behind a gateway#{": " unless named.empty?}#{named.join(", ")}"
  end

  # A `location /api` or an Ingress `/` never equals a route under it, so
  # "served and routed" comes back empty and "not behind a gateway" comes
  # back full on a service that is all behind one. Joining gateway with
  # another view is when that reads as a finding; listing the rules is not.
  private def self.gateway_join?(filters : Filters) : Bool
    lists = filters.seen_in + (filters.not_seen_in.empty? ? [] of Array(String) : [filters.not_seen_in])
    lists.each_with_index.any? do |list, i|
      list.includes?("gateway") && lists.each_with_index.any? { |other, j| j != i && other.any? { |view| view != "gateway" } }
    end
  end

  # `excludes` are the `--exclude` filters: an endpoint any of them matches
  # is dropped, whatever the other filters say.
  def self.query(endpoints : Array(Endpoint), filters : Filters, full : Bool,
                 excludes : Array(Filters) = [] of Filters) : Array(Row)
    filters = with_gateway_rules(filters, endpoints)
    rules = filters.behind_gateway ? filters.gateway_rules : nil
    endpoints.select { |e| filters.matches?(e) && excludes.none?(&.matches?(e, definite: true)) }.map do |e|
      row = Row.build(e, full)
      # The rule in front of the row, the evidence `--behind-gateway` rests on.
      if rules && (rule = gateway_rule(e, rules))
        row.via = [rule.via]
      end
      if principal = filters.reachable_by
        row.via.concat(unknown_access(e, principal))
      end
      row
    end
  end

  # The guards that leave `principal`'s cell unknown, one per unread check.
  # A kept row with none is a definite yes.
  def self.unknown_access(endpoint : Endpoint, principal : Access::Atom) : Array(Via)
    Access.of(endpoint).select { |clause| Access.cell([clause], principal).nil? }.flat_map do |clause|
      clause.any_of.select(&.kind.unresolved?).map do |atom|
        Via.new("access_unknown", (atom.value || clause.source).gsub(/\s+/, " ").presence, clause.line, clause.path)
      end
    end.uniq!
  end

  # `filter_warnings` for the kept filters, then for each `--exclude`: an
  # excluded value no endpoint carries (`protocol=cil`) drops nothing, and
  # the unfiltered answer would pass for the filtered one.
  def self.query_warnings(endpoints : Array(Endpoint), filters : Filters,
                          excludes : Array(Filters) = [] of Filters) : Array(String)
    warnings = filter_warnings(endpoints, filters)
    excludes.each do |excluded|
      filter_warnings(endpoints, excluded).each do |warning|
        next if warnings.includes?(warning)
        prefixed = "--exclude: #{warning}"
        warnings << prefixed unless warnings.includes?(prefixed)
      end
    end
    warnings
  end

  # The `--from / -f / --full / --limit / --count` block every verb's help
  # page shares.
  def self.common_help : String
    <<-HELP
        --from <report>        Read endpoints from a `noir scan -f json|jsonl` report instead of scanning
        -f, --format <fmt>     jsonl (default), json, or text
        --full                 Emit the full endpoint record (jsonl/json; text keeps its one line)
        --limit <n>            Print at most n rows
        --count                Print only the number of matches
        Any `noir scan` flag (-b, --exclude-path, --only-techs, -t, -u, --config-file, ...);
                             not with --from, which scans nothing

      #{Noir::CLI.section("EXIT CODES:")}
        0 matched, 1 nothing matched, 2 usage error
      HELP
  end
end
