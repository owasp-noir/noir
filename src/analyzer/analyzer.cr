require "./analyzers/**"
require "./analyzers/file_analyzers/*"
require "../miniparsers/extraction_result_cache"
require "../models/analyzer_failure"
require "../models/locator_keys"
require "../models/skipped_files"
require "../techs/techs"
require "../utils/redact"

def initialize_analyzers(logger : NoirLogger, openapi_coverage : Noir::OpenAPICoverage? = nil)
  # Initializing analyzers
  analyzers = {} of String => Proc(Hash(String, YAML::Any), Array(Endpoint))

  # The registry is read off the analyzer classes themselves — each one
  # names its tech with `analyzer_for` — rather than from a hand-maintained
  # list. That list was a second place every new analyzer had to be added,
  # and forgetting it produced no error and no failing spec: the integrity
  # spec compares *registered* analyzers against the catalog, so a class that
  # was never registered was invisible to it. An analyzer now joins the
  # registry by existing.
  #
  # The `Analyzer::` filter is the production contract; `FileAnalyzer` (run
  # separately, via its own hooks) and the `AnalyzerExample` template sit
  # outside the namespace. Shared base classes are `abstract`, so they are
  # excluded — and any concrete class under `Analyzer::` that forgets
  # `analyzer_for` is a compile error here rather than a silent no-op.
  #
  # Sorted by class name so the order is a property of the source rather
  # than of `require "./analyzers/**"`. Order is not load-bearing: the techs
  # actually run are chosen by detection, each analyzer is spawned
  # concurrently, and the optimizer sorts endpoints before output.
  {% for klass in Analyzer.all_subclasses.select { |sub| !sub.abstract? && sub.name.starts_with?("Analyzer::") }.sort_by(&.name) %}
    analyzers[{{ klass }}.tech_name] = ->(options : Hash(String, YAML::Any)) do
      instance = {{ klass }}.new(options)
      instance.openapi_coverage = openapi_coverage if instance.is_a?(Analyzer::Specification::SpecificationEngine)
      instance.analyze
    end
  {% end %}

  logger.debug "#{analyzers.size} Analyzers initialized"
  analyzers.each do |key, _|
    logger.debug_sub "#{key} initialized"
  end
  analyzers
end

# CFML frameworks that own their application's route table.
CFML_FRAMEWORK_TECHS = Set{
  "cfml_taffy",
  "cfml_coldbox",
  "cfml_wheels",
  "cfml_fw1",
}

# Whether the generic CFML analyzer should narrow to components-only mode.
#
# This is a *narrowing*, not a supersede, which is why it stays here rather
# than moving to the catalog's `:supersedes` alongside the four
# framework-shadows-framework rules. A CFML framework owns the `.cfm` page
# surface, so dropping `cfml_pure` outright would lose the half no framework
# analyzer covers — the `access="remote"` methods on a ColdBox app's proxy
# components, which are HTTP-callable whatever framework fronts them.
# Narrowing keeps those and still leaves the page surface to its owner.
#
# Extracted from `analysis_endpoints` so it can be tested at all: in place
# it sat inside the function that runs every analyzer.
def cfml_components_only?(selected_techs : Array(String)) : Bool
  selected_techs.includes?("cfml_pure") &&
    selected_techs.any? { |tech| CFML_FRAMEWORK_TECHS.includes?(tech) }
end

# Publishes the narrowing decision into the options hash, which is how
# `Analyzer::Cfml::Pure` receives it.
#
# **Assigns on every pass, never only when true.** The key is written into the
# *caller's* options hash and nothing clears it — `CodeLocator`'s lifecycle
# resets cannot reach it, because it is not a locator key. Written
# conditionally (the previous `if cfml_components_only? ... = true` shape), a
# `true` from one scan survived into the next `analysis_endpoints` call on the
# same hash: a library embedder that scanned a ColdBox app and then a
# plain-CFML app got the second scan silently narrowed to components-only and
# lost its entire `.cfm` page surface. Same shape as the scan-lifecycle leak
# #2503 fixed, in the one remaining channel that carries state between passes.
#
# The CLI never hit it — `cli/commands/scan.cr` dups the hash before the diff
# scan — so only embedders reusing one hash were affected.
#
# Extracted from `analysis_endpoints` for the same reason
# `cfml_components_only?` was: in place, the only way to exercise it was to
# run every analyzer.
def apply_cfml_components_only!(options : Hash(String, YAML::Any), selected_techs : Array(String)) : Nil
  options[Analyzer::Cfml::Pure::COMPONENTS_ONLY_OPTION] =
    YAML::Any.new(cfml_components_only?(selected_techs))
end

# Drops techs that another detected tech supersedes. The rules live on the
# superseding tech's catalog entry as `:supersedes`; see the doc on
# `NoirTechs::SUPERSEDES` for what belongs there and — more importantly —
# what must never be added.
#
# Presence is evaluated against the *input* list rather than the array being
# filtered, so the result no longer depends on the order the rules happen to
# be written in. `SUPERSEDES` chains are rejected by the tech-registry
# integrity spec, which keeps that equivalence true.
def filter_redundant_generic_techs(techs : Array(String)) : Array(String)
  drop = Set(String).new
  techs.each { |tech| NoirTechs.supersedes(tech).each { |target| drop << target } }
  techs.reject { |tech| drop.includes?(tech) }
end

# `failures` is an out-parameter rather than a second return value so the
# existing signature keeps working: library embedders and specs call this
# positionally and have no interest in the failure list. Callers that do care
# (the CLI, via `NoirRunner`) pass an array and get every tech that raised.
def analysis_endpoints(options : Hash(String, YAML::Any), techs, logger : NoirLogger,
                       failures : Array(AnalyzerFailure)? = nil, openapi_coverage : Noir::OpenAPICoverage? = nil)
  CodeLocator.instance.with_scan_files { analyze_scanned_endpoints(options, techs, logger, failures, openapi_coverage) }
end

private def analyze_scanned_endpoints(options, techs, logger, failures, openapi_coverage)
  result = [] of Endpoint
  file_analyzer = FileAnalyzer.new options
  logger.info "Initializing analyzers"

  # Drop process-wide extraction memos from any previous scan (diff mode
  # / repeated library use) so fingerprints cannot serve stale tables.
  Noir::ExtractionResultCache.clear_all

  # Same reasoning: a per-file skip tallied by the previous pass would be
  # reported against this one, and under `--strict` would fail every
  # subsequent build.
  #
  # Only the analysis phase. The detection walk's gaps belong to the scan
  # that produced `techs`, are reported in the same `errors` array, and are
  # cleared by the next `detect_techs` — clearing them here would erase the
  # walk's findings before anything got to read them.
  Noir::SkippedFiles.clear(Noir::SkippedFiles::Phase::Analysis)

  # Same reasoning, for the locator slots written and read inside one
  # analysis pass (the Express router prefixes). Detector-written keys are
  # deliberately NOT cleared here — this pass is what drains them.
  Noir::LocatorKeys.reset(Noir::LocatorKey::Lifecycle::AnalyzeScoped)

  analyzer = initialize_analyzers(logger, openapi_coverage)

  logger.verbose "Loaded #{analyzer.size} analyzers"

  logger.info "Analysis Started"
  logger.sub "➔ Code Analyzer: #{techs.size} in use"

  if (!options["ai_provider"].to_s.empty?) && ((!options["ai_model"].to_s.empty?) || LLM::ACPClient.acp_provider?(options["ai_provider"].to_s))
    provider = options["ai_provider"].to_s
    raw_model = options["ai_model"].to_s
    model = if LLM::ACPClient.acp_provider?(provider)
              LLM::ACPClient.default_model(provider, raw_model)
            else
              raw_model
            end
    logger.sub "➔ AI Analyzer: Server=#{Noir::Redact.url(provider)}, Model=#{model}"
    techs << "ai" unless techs.includes?("ai")
  end

  # Run tech analyzers concurrently to avoid long stalls from a single analyzer
  selected_techs = filter_redundant_generic_techs(techs).select { |t| analyzer.has_key?(t) }

  apply_cfml_components_only!(options, selected_techs)

  mutex = Mutex.new

  # Pre-build extension index synchronously to avoid concurrent mutation in multiple threads/fibers
  CodeLocator.instance.build_extension_index

  # `--ai-scope unmatched` skips files a static analyzer already covered,
  # so the AI analyzer waits for the others; by default it runs with them.
  ai_last = options["ai_scope"]?.to_s == "unmatched" && selected_techs.includes?("ai")
  phases = ai_last ? [selected_techs - ["ai"], ["ai"]] : [selected_techs]
  phases.each_with_index do |phase, phase_index|
    phase_options = options
    if phase_index == 1
      covered = result.flat_map(&.details.code_paths.map { |path_info| Noir::PathScope.expand(path_info.path) }).uniq!
      phase_options = options.merge({Analyzer::AI::Unified::COVERED_FILES_OPTION => YAML::Any.new(covered.map { |path| YAML::Any.new(path) })})
    end

    WaitGroup.wait do |wg|
      phase.each do |tech|
        wg.spawn do
          logger.debug "Analyzer[#{tech}] start"
          endpoints = analyzer[tech].call(phase_options)
          endpoints = Analyzer::Go::GoEngine.drop_unslotted_path_params(endpoints) if tech.starts_with?("go_")
          # Set technology on each endpoint using map to handle struct copy
          endpoints_with_tech = endpoints.map do |ep|
            details = ep.details
            details.technology = tech
            ep.details = details
            ep
          end
          mutex.synchronize { result.concat(endpoints_with_tech) }
          logger.debug "Analyzer[#{tech}] done (#{endpoints.size})"
        rescue e
          logger.warning "Analyzer[#{tech}] failed: #{e.message}"
          if collected = failures
            # `e.message` is nilable and can be empty (`IndexError.new`,
            # `raise ""`), and a report that reads `go_gin: ` names no cause
            # at all — the class name is at least something to search for.
            reason = e.message.presence || e.class.name
            # Same mutex as the result concat above, not a second one: this
            # runs on a spawned fiber and `collected` is shared by all of them.
            mutex.synchronize { collected << AnalyzerFailure.new(tech, reason) }
          end
        end
      end
    end
  end

  # A file an analyzer opened and could not finish is coverage lost just as
  # surely as an analyzer that never ran, so it joins the same list. Added
  # after the tech-level failures so a dead analyzer still reads first.
  #
  # Analysis-phase gaps only: the detection and delivery ones are collected
  # by `NoirRunner`, which is the layer that knows when those phases are
  # over. A library caller driving this function directly reads them off
  # `Noir::SkippedFiles.failures` itself.
  if collected = failures
    Noir::SkippedFiles.failures(Noir::SkippedFiles::Phase::Analysis).each { |failure| collected << failure }
  end

  # `hooks_count` reports only the hooks that can produce something for
  # this scan: without `-u/--url` the url-matching hooks sit out and the
  # url-independent ones (graphql operation documents) still run. This used
  # to be `unless options["url"].empty?`, which skipped the whole
  # FileAnalyzer — and with it GraphQL operations — on every default scan.
  file_analyzer_hooks = file_analyzer.hooks_count
  if file_analyzer_hooks > 0
    logger.sub "➔ File-based Analyzer: #{file_analyzer_hooks} hook#{'s' unless file_analyzer_hooks == 1} in use"
    result = result + file_analyzer.analyze
  end

  # The legacy I/O exceptions may still produce attributed paths. Keep
  # exclusion semantics at the shared boundary until those callers migrate.
  exclusions = Noir::ExcludePath.new(options["exclude_path"]?.to_s)
  if exclusions.active?
    bases = options["base"]?.try(&.as_a?).try(&.map(&.to_s)) || [] of String
    result.reject! do |endpoint|
      paths = endpoint.details.code_paths
      !paths.empty? && paths.all? do |location|
        owners = bases.select { |base| Noir::PathScope.under_root?(location.path, base) }
        !owners.empty? && owners.all? { |base| exclusions.excluded?(Noir::PathScope.relative_under(location.path, base)) }
      end
    end
  end

  logger.info "Found #{result.size} endpoints"
  result
end
