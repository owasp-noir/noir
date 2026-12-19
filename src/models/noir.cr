require "../detector/detector.cr"
require "../analyzer/analyzer.cr"
require "../tagger/tagger.cr"
require "../passive_scan/rules.cr"
require "../deliver/*"
require "../output_builder/*"
require "../optimizer/llm_optimizer.cr"
require "../llm/cache.cr"
require "../ai_context/augmentor.cr"
require "../ai_context/service_graph"
require "../mobile/linker.cr"
require "./analyzer_failure.cr"
require "./skipped_files.cr"
require "./endpoint.cr"
require "./logger.cr"
require "../utils/*"
require "json"
require "yaml"

class NoirRunner
  @options : Hash(String, YAML::Any)
  @techs : Array(String)
  @endpoints : Array(Endpoint)
  @logger : NoirLogger
  @probe_via : String
  @probe : Bool
  @export_es : String
  @export_webhook : String
  @is_debug : Bool
  @passive_scans : Array(PassiveScan)
  @passive_results : Array(PassiveScanResult)
  # Tech analyzers that raised during the last `analyze`, plus the files
  # individual analyzers skipped. Filled by `analysis_endpoints`.
  @tech_failures = [] of AnalyzerFailure
  # Coverage the scan lost outside the analysis pass: directories the walk
  # could not list, files it could not read, exports that never landed, a
  # passive rule set that loaded nothing. Snapshotted from
  # `Noir::SkippedFiles` at the end of each phase rather than read live, so
  # the diff runner's own detect pass cannot wipe this runner's findings.
  @scan_failures = [] of AnalyzerFailure
  # Routes `--exclude-codes` dropped from this scan's report. They are still
  # in the code, so the diff must not call the old side's copy "removed".
  @status_excluded = Set({String, String}).new
  @skipped_probe_origins = Set(String).new

  getter openapi_coverage : Noir::OpenAPICoverage?
  getter options, techs, endpoints, logger, passive_results
  setter endpoints, techs

  # Everything this scan did not cover, from any phase. Empty is the positive
  # statement "the scan read what it was pointed at and delivered what it was
  # asked to", which is what tells a degraded scan from a clean one — and what
  # `--strict` exits 2 on.
  def analyzer_failures : Array(AnalyzerFailure)
    @scan_failures + @tech_failures
  end

  getter? service_graph_evaluated = false

  def initialize(options, *, @impact_baseline : Bool = false)
    @options = options
    # `@noir_home = Noir::Home.path` used to run here. Nothing ever read the
    # field, but `Noir::Home.path` dies when neither NOIR_HOME nor HOME is
    # set — so every scan in a HOME-less environment (distroless image,
    # `--user` container, hardened CI runner) died on this line even with an
    # explicit `--config-file`. The callers that genuinely need the home
    # directory (LLM cache, `-f html` template, passive rules) resolve it
    # themselves, at the point of use.
    @passive_scans = [] of PassiveScan
    @passive_results = [] of PassiveScanResult

    # `--config-file PATH` is applied earlier by ConfigInitializer
    # (the CLI layer hands it in as the override path), so the
    # file's contents are already merged into `options` before CLI
    # flags run. Re-merging here used to *re-overwrite* every CLI
    # flag the user had just set — a `noir --probe -u http://x
    # --config-file probe-off.yaml` invocation silently dropped
    # `--probe` because the file's `probe: false` won the merge.
    # Library callers that bypass the CLI can pre-merge YAML
    # themselves before constructing NoirRunner.

    @techs = [] of String
    @endpoints = [] of Endpoint
    @probe_via = @options["probe_via"].to_s
    @probe = any_to_bool(@options["probe"])
    @export_es = @options["export_es"].to_s
    @export_webhook = @options["export_webhook"].to_s
    @is_debug = any_to_bool(@options["debug"])

    @logger = NoirLogger.from_options(@options, no_spinner: any_to_bool(@options["no_spinner"]))

    # The LLM disk cache swallows its own IO failures and has no logger of
    # its own (it is a module of class methods reached from several
    # layers). Hand it this run's logger so those failures follow `--debug`
    # onto STDERR like every other Noir diagnostic — they used to be
    # written to Crystal's global `Log`, whose backend is STDOUT.
    LLM::Cache.logger = @logger
    LLM::HttpTransport.max_requests = @options["ai_max_requests"]?.try(&.as_i?) || 0
    LLM::General.stream = any_to_bool(@options["ai_stream"]?)
    # `--ai-temperature` / `--ai-seed`: "" (the default) means unset, and
    # CliValidation has already rejected anything that does not parse.
    LLM::Sampling.temperature = @options["ai_temperature"]?.to_s.strip.to_f?
    LLM::Sampling.seed = @options["ai_seed"]?.to_s.strip.to_i64?

    if ai_context_enabled? || @impact_baseline
      @options["include_callee"] = YAML::Any.new(true)
    end

    if any_to_bool(@options["passive_scan"])
      @logger.info "Passive scanner enabled."

      custom_rule_paths = @options["passive_scan_path"].as_a

      # Only bootstrap/refresh the bundled ruleset when this run will
      # actually read it. With `--passive-scan-path` the very next log line
      # says the bundled rules are skipped, yet this used to `git clone`
      # the upstream rules repository into $NOIR_HOME and then `git fetch`
      # it over the network — an unasked-for download, and a hang in an
      # air-gapped or credential-less environment, for rules the run then
      # threw away.
      if custom_rule_paths.empty? && !any_to_bool(@options["passive_scan_no_update_check"])
        # Initialize rules if they don't exist
        PassiveRulesUpdater.initialize_rules(@logger)

        # Check for updates (auto-update if enabled)
        # `--passive-scan-auto-update` asks for the latest rules, so it
        # always fetches; a plain `-P` reuses a recent fetch.
        auto_update = any_to_bool(@options["passive_scan_auto_update"])
        fetch_interval = auto_update ? nil : PassiveRulesUpdater::SCAN_FETCH_INTERVAL
        PassiveRulesUpdater.check_for_updates(@logger, auto_update, fetch_interval)
      end

      if !custom_rule_paths.empty?
        @logger.sub "├── Using custom passive rules only (bundled rules skipped)."
        # Concatenate rules from every passive_scan_path. The previous
        # assignment (`@passive_scans = NoirPassiveScan.load_rules …`)
        # inside the loop silently dropped every path except the last
        # one whenever the user passed multiple --passive-scan-path
        # entries.
        custom_rule_paths.each do |rule_path|
          @passive_scans.concat(NoirPassiveScan.load_rules(rule_path.to_s, @logger))
        end
        # `load_rules` deduplicates within one directory; the same rule id
        # arriving from two different `--passive-scan-path` entries has to
        # be caught here or every one of its findings is reported twice.
        @passive_scans = NoirPassiveScan.reject_duplicate_ids(@passive_scans, @logger)
      else
        # Resolve the effective rules path — prefers the user-managed
        # `$NOIR_HOME/passive_rules` when populated, falls back to the
        # image-baked snapshot at `/opt/noir/passive_rules` (present
        # in the official Docker image) so `-P` works out of the box
        # without network/git.
        rules_dir = PassiveRulesUpdater.effective_rules_path
        @logger.sub "├── Using default passive rules (#{rules_dir})."
        @passive_scans = NoirPassiveScan.load_rules rules_dir, @logger
      end
    end
  end

  def detect
    # Every path expansion in this phase resolves against one working
    # directory lookup instead of two `stat`s per call; see `PathScope.expand`.
    Noir::PathScope.with_pinned_cwd { detect_phase }
  end

  private def detect_phase
    base_paths = options["base"].as_a.map(&.to_s)
    # Publish the scan roots before anything walks a file: the shared
    # parser layer relativises convention filters against them (see
    # `CodeLocator#base_relative`).
    CodeLocator.instance.scan_base_paths = base_paths
    coverage = @openapi_coverage = Noir::OpenAPICoverage.new
    @tech_failures.clear
    detected_techs = detect_techs base_paths, options, @passive_scans, @logger, coverage
    @techs = detected_techs[0]
    @passive_results = detected_techs[1]

    # `-P` with an empty rule set is a guaranteed false negative that is
    # indistinguishable from a clean scan: zero rules produce zero findings.
    # Recorded here rather than in `load_rules` because rules are loaded in
    # the constructor, before `detect_techs` clears the scan-phase gaps.
    if any_to_bool(@options["passive_scan"]) && @passive_scans.empty?
      Noir::SkippedFiles.record_gap(
        Noir::SkippedFiles::PASSIVE_SCAN_SCOPE,
        "passive scan requested but 0 rules were loaded; no passive findings can be reported"
      )
    end

    @scan_failures = Noir::SkippedFiles.failures(Noir::SkippedFiles::Phase::Scan)

    # Build extension index eagerly after file_map is finalized
    # to avoid concurrent lazy-build race in analyzers
    CodeLocator.instance.build_extension_index

    if @is_debug
      @logger.debug("CodeLocator Table:")
      locator = CodeLocator.instance
      locator.show_table

      @logger.debug("Detected Techs: #{@techs}")
      @logger.debug("Passive Results: #{@passive_results}")
    end
  end

  def analyze
    # Same as `detect`: one working-directory lookup for the whole phase.
    Noir::PathScope.with_pinned_cwd do
      CodeLocator.instance.with_scan_files { analyze_phase }
    end
  end

  private def analyze_phase
    # Cleared before the pass, not merely appended to. Diff mode builds a
    # second runner, but an embedder can call `analyze` twice on one runner —
    # and a failure list carrying the previous scan's entries would report a
    # clean run as degraded (and, under `--strict`, fail the build) forever
    # after. Same class of leak as the options-hash one
    # `apply_cfml_components_only!` documents.
    @service_graph_evaluated = false
    @tech_failures.clear
    @skipped_probe_origins.clear
    excluded = NoirTechs.resolve_tech_list(options["exclude_techs"]?.to_s)
    @techs = @techs - excluded unless excluded.empty?
    @openapi_coverage.try(&.reset_documents)
    @endpoints = analysis_endpoints options, @techs, @logger, @tech_failures, @openapi_coverage

    # Use the new optimizer module
    optimizer = any_to_bool(@options["ai_dry_run"]?) ? EndpointOptimizer.new(@logger, @options) : LLMEndpointOptimizer.new(@logger, @options)
    @endpoints = optimizer.optimize(@endpoints)

    # Link mobile deep-link endpoints to their handler source (callees +
    # handler code_path) so taggers and AI context see the real surface.
    @endpoints = NoirMobileLinker.apply(@endpoints, @logger)

    # Set status code
    if any_to_bool(@options["status_codes"]) || !@options["exclude_codes"].to_s.empty?
      probed = StatusCodeProbe.new(@options, @logger, @skipped_probe_origins).apply(@endpoints)
      kept = probed.map { |endpoint| {endpoint.url, endpoint.method} }.to_set
      @endpoints.each do |endpoint|
        route = {endpoint.url, endpoint.method}
        @status_excluded << route unless kept.includes?(route)
      end
      @endpoints = probed
    end

    # Taggers and the AI-context builder match route text; see
    # `with_route_paths`.
    with_route_paths do |canonical_urls|
      # Run tagger
      if any_to_bool(@options["all_taggers"])
        @logger.success "Running all taggers."
        NoirTaggers.run_tagger @endpoints, @options, "all"
        if @is_debug
          NoirTaggers::PLAIN_ENTRIES.each do |tagger|
            @logger.debug "Tagger: #{tagger.key} (#{tagger.name})"
          end
        end
      elsif !@options["use_taggers"].to_s.empty?
        taggers = @options["use_taggers"].to_s
        @logger.success "Running #{taggers} taggers."
        if @options["format"].to_s == "access-matrix" && !NoirTaggers.auth_tagging?(taggers)
          # Without a tagger that emits guard tags, every row would read as
          # open to everyone, a denied route included.
          @logger.info "Adding the auth taggers because -f access-matrix reads the guard tags."
          taggers = ([taggers] + NoirTaggers::AUTH_ENTRIES.map(&.key)).join(",")
        end
        NoirTaggers.run_tagger @endpoints, @options, taggers
      elsif ai_context_enabled?
        @logger.success "Running AI-context taggers."
        NoirTaggers.run_tagger @endpoints, @options, "all"
      elsif (format = @options["format"].to_s).in?("only-tag", "access-matrix")
        # These formats have nothing to print unless a tagger populated tags.
        # Without this, the format silently produced empty output unless the
        # user also passed -T/--use-taggers — an easy trap. Imply all taggers
        # when no explicit tagger option was given.
        @logger.success "Running all taggers (implied by -f #{format})."
        NoirTaggers.run_tagger @endpoints, @options, "all"
      elsif @options["tagger_rules_path"]?.try(&.as_a?).try(&.present?)
        # Custom rules run on their own; the branches above run them too.
        @logger.success "Running custom tag rules."
        NoirTaggers.run_tagger @endpoints, @options, ""
      end

      if ai_context_enabled? || @impact_baseline
        @logger.success "Building aggregated AI context."
        NoirAIContext.apply(@endpoints)
        features = apply_ai_context_feature_filter if ai_context_enabled?
        NoirAIContext::ServiceGraph.apply(@endpoints, canonical_urls)
        @service_graph_evaluated = features.nil? || features.includes?("sinks")

        # Impact alone needs only incoming links. Don't imply taggers or
        # expose context snippets and outbound calls on removed endpoints.
        unless ai_context_enabled?
          @endpoints.map! do |endpoint|
            endpoint.ai_context = nil
            endpoint.calls.clear
            endpoint
          end
        end
      end
    end

    # Run deliver
    deliver

    # Deliver runs inside the analysis pass but records into the scan phase,
    # so re-snapshot now that it is done. A full replace rather than a
    # concat: `analyze` can be called twice on one runner, and appending
    # would report the detect-phase gaps once per call.
    @scan_failures = Noir::SkippedFiles.failures(Noir::SkippedFiles::Phase::Scan)
  end

  private def ai_context_enabled? : Bool
    any_to_bool(@options["ai_context"]?)
  end

  # The optimizer has already joined `-u` onto every endpoint URL, but
  # taggers and the AI-context builder match route text: tokenised path
  # words, Ant patterns, group prefixes, auth/admin namespaces. Fed
  # `http://admin.example.com/a` they tagged every endpoint `admin`, a
  # `/api/public/**` permitAll rule stopped matching, and `-u http://h/auth`
  # made every route look like an auth route. Show them the route path for
  # the block, then put the URL back.
  private def with_route_paths(&)
    target = @options["url"]?.to_s
    return yield nil if target.empty?

    originals = @endpoints.map(&.url)
    @endpoints.each_with_index do |endpoint, idx|
      next unless endpoint.url.starts_with?(target)
      rest = endpoint.url[target.size..]
      # `combine_url_and_endpoints` leaves `/` at the seam unless the target
      # ends in one, so anything else is an absolute URL whose host merely
      # starts with the target's text (`http://h` vs `http://host2/x`).
      next unless rest.empty? || rest.starts_with?('/') || target.ends_with?('/')
      endpoint.url = rest.starts_with?('/') ? rest : "/#{rest}"
      @endpoints[idx] = endpoint
    end

    begin
      yield originals
    ensure
      @endpoints.each_with_index do |endpoint, idx|
        next unless original = originals[idx]?
        endpoint.url = original
        @endpoints[idx] = endpoint
      end
    end
  end

  # `--ai-context=guards,sinks` narrows the user's view. The
  # augmentor populates every bucket anyway (patterns aren't scoped
  # by category), so we trim after the fact. Json/yaml/sarif/postman/
  # oas serialize the struct directly, which is why this trim has
  # to happen at the data layer — the plain-text builder's filter
  # alone left structured outputs leaking every bucket.
  private def apply_ai_context_feature_filter
    raw = @options["ai_context_features"]?.try(&.to_s) || ""
    features = NoirAIContext.parse_feature_set(raw)
    NoirAIContext.apply_feature_filter(@endpoints, features)
    features
  end

  def deliver
    unless @probe_via.empty?
      @logger.info "Probing endpoints through proxy #{Noir::Redact.url(@probe_via)}."
      deliver = SendWithProxy.new(@options, @logger, @skipped_probe_origins)
      deliver.run(@endpoints)
    end

    if @probe != false
      @logger.info "Probing endpoints directly."
      deliver = SendReq.new(@options, @logger, @skipped_probe_origins)
      deliver.run(@endpoints)
    end

    unless @export_es.empty?
      @logger.info "Exporting endpoints to Elasticsearch."
      deliver = SendElasticSearch.new(@options)
      deliver.run(@endpoints, @export_es)
    end

    unless @export_webhook.empty?
      @logger.info "Exporting endpoints to webhook #{Noir::Redact.webhook(@export_webhook)}."
      deliver = SendWebhook.new(@options)
      deliver.run(@endpoints, @export_webhook)
    end
  end

  # The diff against the old side, unrendered: what `diff_report` prints and
  # what `noir query` filters. A route the status-code probe dropped from
  # this side is dropped from the old one too, or it would read as removed
  # although the code still has it.
  def diff(diff_app, impact : OutputBuilderDiff::ConsumerImpact? = nil) : OutputBuilderDiff::Result
    old_endpoints = diff_app.endpoints.reject { |endpoint| @status_excluded.includes?({endpoint.url, endpoint.method}) }
    OutputBuilderDiff.new(@options).diff(@endpoints, old_endpoints, impact)
  end

  # Renders the diff in the requested format and returns it, so the caller
  # can apply `--fail-on` to the same result instead of computing it twice.
  def diff_report(diff_app) : OutputBuilderDiff::Result
    builder = OutputBuilderDiff.new @options
    # Either scan dying makes the diff unreliable; SARIF says so through
    # `executionSuccessful`.
    builder.analyzer_failures = analyzer_failures + diff_app.analyzer_failures
    if any_to_bool(@options["diff_impact"]?)
      impact = OutputBuilderDiff::ConsumerImpact.new(diff_app.endpoints, evaluated: diff_app.service_graph_evaluated?)
    end
    result = diff(diff_app, impact)

    case options["format"]
    when "yaml"
      builder.print_yaml result
    when "json"
      builder.print_json result, impact
    when "toml"
      builder.print_toml result
    when "markdown-table"
      builder.print_markdown result, impact
    when "sarif"
      builder.print_sarif result
    else
      # Diff mode implements only the formats above. Any other explicit
      # format (only-url, curl, oas3, …) was silently rendered as the
      # decorated text diff, corrupting automation pipelines that expected the
      # requested format.
      fmt = options["format"].to_s
      unless fmt.empty? || fmt == "plain"
        # Straight to STDERR rather than through `@logger.warning`, which
        # `--no-log` silences wholesale — and `--no-log` is exactly the run
        # that needs to hear this. `noir scan new --diff-path old -f oas3
        # --no-log -o report.json` in CI otherwise writes the text diff
        # into the file with nothing on either stream saying the
        # format request was dropped. A "your flag was ignored" notice about
        # the result stream itself belongs with the `--concurrency` clamp
        # and the other always-visible CliValidation warnings, not with the
        # progress log.
        STDERR.puts "WARNING: diff mode does not support -f #{fmt}; showing the text diff instead. Supported diff formats: plain, json, yaml, toml, markdown-table, sarif.".colorize(:yellow)
      end
      builder.print result
    end
    result
  end

  # Renders the report in the requested format. Which builder that is, and
  # which formats exist at all, is the annotated-builder catalog's business
  # (`Noir::OutputFormats`) — this used to be a 70-line `case` that was the
  # fourth place a format had to be listed.
  def report
    format = options["format"].to_s
    return if Noir::OutputFormats.render(format, @options, @endpoints, @passive_results, analyzer_failures, @openapi_coverage, @techs)

    # `CliValidation` rejects an unknown `-f` before a scan starts, so this
    # only catches a library caller that built the options hash itself:
    # fall back to the default format rather than printing nothing at all.
    Noir::OutputFormats.render(Noir::OutputFormats::DEFAULT, @options, @endpoints, @passive_results, analyzer_failures)
  end
end
