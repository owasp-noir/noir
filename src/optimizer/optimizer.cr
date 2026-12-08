require "../analyzer/engines/python_engine"
require "../models/access"
require "../models/code_locator"
require "../models/endpoint"
require "../models/logger"
require "../mobile/linker"
require "../techs/techs"
require "../utils/media_filter"
require "../utils/*"
require "./optimizer/graphql"
require "./optimizer/path_params"
require "./optimizer/pvalue"
require "./optimizer/url_shapes"

# Endpoint optimization module that handles endpoint deduplication,
# URL combination, and path parameter extraction
class EndpointOptimizer
  # Generic request headers a browser/HTTP client always sends; they carry no
  # endpoint-specific signal, so collection imports that surface them as params
  # are treated as noise during dedup.
  COLLECTION_NOISE_HEADERS = Set{"user-agent", "accept", "content-type", "host", "origin", "referer", "x-requested-with", "cookie"}

  # HTTP API contracts whose operations a code analyzer can report too. An
  # endpoint only these (and other declarations) produced, in a scan where
  # code analyzers did report routes, is tagged `spec-only`. gRPC, Thrift,
  # GraphQL, WSDL and AsyncAPI are left out: no code analyzer emits their
  # operations in a comparable form, so the tag would be on every one of them.
  SPEC_ONLY_TECHNOLOGIES = Set{"oas2", "oas3", "openrpc", "raml", "smithy", "typespec"}
  # Proxy configs whose `ANY` route is folded into the code routes at its
  # path (`expand_proxy_routes`).
  PROXY_ROUTE_TECHNOLOGIES = Set{"k8s_ingress", "envoy"}
  SPEC_ONLY_ACCESS_TAGGERS = SPEC_ONLY_TECHNOLOGIES.map { |technology| Tag.declared_access_tagger(technology) }.to_set

  # `:id`, `:id?`, `:id(\d+)`, `*`, `*path`, `{id}`, `<int:id>`, `[id]`.
  AI_FOLD_PLACEHOLDER_RE = /\A(?::\w.*|\*\w*|\{[^}]*\}|<[^>]*>|\[[^\]]*\])\z/
  URL_AUTHORITY_RE       = /\A[a-zA-Z][a-zA-Z0-9+.\-]*:\/\/[^\/]*/

  private alias RouteScope = {String, String?, String?, String?}
  private alias RouteKey = {String, String, RouteScope, String, String}

  @logger : NoirLogger
  @options : Hash(String, YAML::Any)
  @pvalue_rules : Hash(String, Array(PValueRule))
  @source_scope_cache : Hash(String, String)
  @bases : Array(String)

  # A URL that already carries its own scheme + authority
  # (e.g. `https://host/path`). The HAR / OAS detectors emit these, so
  # the optimizer must not prepend a target, collapse the `//` after the
  # scheme, or treat the leading segment as a path.
  ABSOLUTE_URL_RE        = /\A[a-zA-Z][a-zA-Z0-9+.\-]*:\/\//
  PROJECT_MANIFEST_FILES = {
    "pom.xml",
    "build.gradle",
    "build.gradle.kts",
    "settings.gradle",
    "settings.gradle.kts",
    "shard.yml",
    "package.json",
    "composer.json",
    "Gemfile",
    "deno.json",
    "deno.jsonc",
    "Package.swift",
    "pubspec.yaml",
    "go.mod",
    "Cargo.toml",
    "pyproject.toml",
    "requirements.txt",
    "setup.py",
    "setup.cfg",
    "Pipfile",
    "mix.exs",
  }

  # A bare `BUILD` file is not a project. Every Bazel package has one, so
  # treating the filename as a manifest would split one app per directory.
  # The directory counts only when the file invokes a `*_binary` or `*_image` rule.
  BAZEL_DEPLOYABLE_RE = /\b[A-Za-z_]\w*_(?:binary|image)\s*\(/

  # How far into a Go file `go_main_package?` looks for the package clause.
  GO_PACKAGE_PROBE_BYTES = 64 * 1024

  # Python app instances: `app = FastAPI()`, `app: Flask = flask.Flask(__name__)`,
  # indented too, for a `create_app()` factory.
  PYTHON_APP_TECHNOLOGIES   = {"python_fastapi", "python_flask"}
  PYTHON_APP_CONSTRUCTOR_RE = /^[ \t]*[A-Za-z_][\w.]*[ \t]*(?::[^=\n]*)?=[ \t]*(?:fastapi\.|flask\.)?(?:FastAPI|Flask)[ \t]*\(/m
  PYTHON_TRIPLE_QUOTED_RE   = /"""[\s\S]*?"""|'''[\s\S]*?'''/

  def initialize(@logger : NoirLogger, @options : Hash(String, YAML::Any))
    @pvalue_rules = initialize_pvalue_rules
    @source_scope_cache = Hash(String, String).new
    @go_program_counts = Hash(String, Int32).new
    @python_split_roots = Set(String).new
    @python_app_owners = Hash(String, Tuple(String, String)?).new
    @python_app_dirs = Hash(String, Bool).new
    @bases = [] of String
  end

  # Main optimization workflow - calls all optimization steps
  def optimize(endpoints : Array(Endpoint)) : Array(Endpoint)
    optimized = optimize_endpoints(endpoints)
    optimized = combine_url_and_endpoints(optimized)
    optimized = normalize_url_shapes(optimized)
    optimized = add_path_parameters(optimized)
    optimized
  end

  # Stable ordering key: source location first, then technology as a
  # tiebreak for endpoints that carry no code path (static/public-dir
  # serving endpoints, spec-derived ones, etc). `url`/`method` alone
  # cannot break such ties — every endpoint sharing a dedup key already
  # has the same url and method, by definition — so without `technology`
  # here, endpoints with an empty code path (a common shape: multiple
  # frameworks each serving an identically-named asset from their own
  # public/ dir) all collapse to the same `("", -1, url, method)` key.
  # `Array#sort_by` is not a stable sort in Crystal, so those ties would
  # still resolve to "whichever fiber won" — the exact non-determinism
  # this sort exists to remove — making the winning `technology` flip
  # between runs on a single machine, not just across machines.
  private def endpoint_order_key(endpoint : Endpoint) : Tuple(String, Int32, String, String, String, String)
    code_path = endpoint.details.code_paths.first?
    {
      code_path.try(&.path) || "",
      code_path.try(&.line) || -1,
      endpoint.url,
      endpoint.method,
      endpoint.details.technology || "",
      endpoint.details.primary_origin.try(&.variant) || "",
    }
  end

  # Remove duplicated endpoints and parameters, validate HTTP methods, clean URLs
  def optimize_endpoints(endpoints : Array(Endpoint)) : Array(Endpoint)
    @bases = resolve_scan_bases
    @source_scope_cache.clear
    @go_program_counts.clear
    @go_main_dirs = nil
    @python_app_owners.clear
    @python_app_dirs.clear
    @python_files_by_dir = nil
    @ios_app_dirs = nil

    @logger.info "Optimizing endpoints."
    @logger.sub "➔ Removing duplicated endpoints and params."
    final_map = {} of RouteKey => Endpoint
    duplicate_count = 0
    @python_split_roots = split_python_app_roots(endpoints)
    endpoints = endpoints.map { |endpoint| record_origin(normalize_method(endpoint)) }
    endpoints = fold_ai_into_static(endpoints)
    declaration_scopes = infer_declaration_scopes(endpoints)
    cross_tech_keys = cross_technology_duplicate_keys(endpoints, declaration_scopes)
    code_paths = code_route_paths(endpoints)
    held = [] of {RouteKey, Endpoint}
    prefix_templates = Hash({Endpoint::PrefixTemplate, RouteKey}, Array({RouteKey, Endpoint})).new

    # `parallel_analyze` does not preserve input order: files go to N
    # workers through a bounded channel, so collection order depends on
    # the worker count, which is derived from `System.cpu_count`. The
    # dedup below is first-wins — the first endpoint seen for a key keeps
    # its `details` and later duplicates only merge params/tags into it —
    # so without a stable order the reported file:line for a duplicated
    # route changes with the machine's core count, and JSON/YAML output
    # diffs between machines for no real reason.
    #
    # Sorting on the source location makes "first" mean "earliest in the
    # codebase, by path then line" instead of "whichever fiber won".
    ordered_endpoints = endpoints.sort_by { |endpoint| endpoint_order_key(endpoint) }

    ordered_endpoints.each do |endpoint|
      tiny_tmp = endpoint

      # Drop param names that cannot be sent as-is: one containing a space,
      # and one that is blank. A blank name renders as `--cookie '='` in the
      # curl builder, an empty `└──` node in plain output and a
      # `{"name": ""}` entry that makes the OAS document invalid, so an
      # analyzer that knows a param exists but not what it is called must
      # not leak that hole into the report.
      #
      # Repeats of the same (name, request_type) are collapsed here too,
      # first-wins. `Endpoint#push_param`, `merge_params` and the graphql
      # merges dedup on this key, as do `params_to_hash` / `Endpoint#==`.
      # An analyzer may append straight to `params`, bypassing those checks;
      # duplicates then reach the report and render as conflicting values for
      # one field (`-H 'Host: a' -H 'Host: b'`), which is not a request any
      # server can answer. Deduping here makes the emitted list agree with
      # what every consumer already computes from it.
      #
      # The arrays are always rebuilt, even when empty: an analyzer that
      # emits one struct per mount prefix (`ep = endpoint`) hands over copies
      # sharing one `params`/`tags`/`callees` array, and the path-param pass
      # and the taggers append in place — so a param or an auth tag added to
      # `/admin/x` showed up on its `/public/x` sibling.
      tiny_tmp.params = [] of Param
      tiny_tmp.tags = endpoint.tags.dup
      tiny_tmp.callees = endpoint.callees.dup
      seen_params = Set(Tuple(String, String)).new
      endpoint.params.each do |param|
        next if param.name.includes?(" ") || param.name.blank?
        unless seen_params.add?({param.name, param.request_type})
          tiny_tmp.push_param(param) if param.schema || !param.required.nil?
          next
        end
        # `request_type`, not `param_type`: the fourteen analyzers that
        # spell a request body `body` rather than `json` produce params no
        # `--pvalue json=` (or `--pvalue any=`) rule ever matched, so their
        # fields stayed empty in every output and in the probe payload.
        # Every other consumer already dispatches on the canonical bucket.
        param.value = apply_pvalue(param.request_type, param.name, param.value).to_s
        tiny_tmp.params << param
      end

      # An endpoint with no URL is not addressable, so it cannot be reported.
      # But reaching here means an analyzer or a path-composition helper
      # produced one, which is a bug upstream rather than something to
      # swallow: `join_trimmed` returning `""` for a root-mounted prefix hid
      # exactly that for every root-mapped JAX-RS / http4k / Micronaut /
      # Elysia / AdonisJS route. Debug level so normal runs stay quiet.
      if tiny_tmp.url.empty?
        @logger.debug_sub "  - Dropping endpoint with an empty URL: '#{tiny_tmp.method}' (#{tiny_tmp.details.technology || "unknown"})"
        next
      end

      # Duplicate check
      absolute_url = tiny_tmp.url.matches?(ABSOLUTE_URL_RE)

      # Ensure a leading slash for relative URLs. Compare against the
      # `'/'` char literal — comparing the `Char` returned by `[]` to
      # the `"/"` string is always true, which would prepend a slash
      # even to already-rooted URLs (the double-slash collapse below
      # papered over it). Mobile deep links are exempt: an unresolved
      # `@string/...://` or `${...}://` scheme isn't a relative path, so
      # rooting it (`/@string/...`) would corrupt the URL. Nor is a regex
      # that splits on a top-level `|` or opens with an anchored group: `/`
      # before nginx `~ (^/a$)|(^/b$)` makes it match nothing. `.htaccess`
      # `^(api|v1)/(.*)$` is still the path `/(api|v1)/(.*)`.
      unrooted_regex = tiny_tmp.kind == "regex" && (tiny_tmp.url.starts_with?("(^") || Noir::URLPath.top_level_alternation?(tiny_tmp.url))
      if !absolute_url && tiny_tmp.url[0] != '/' && !tiny_tmp.non_http? && !unrooted_regex
        tiny_tmp.url = "/#{tiny_tmp.url}"
      end

      # Mobile deep-link URLs are kept verbatim: a `${...}` there is an
      # unresolved gradle manifest placeholder, not a JS template literal
      # for the shape-normalizer to rewrite. Nor is a regex route (`kind:
      # "regex"`): `(?<id>\d+)` there is a pattern, not a placeholder.
      verbatim = tiny_tmp.non_http? || tiny_tmp.kind == "regex"
      keep_constraints = regex_placeholders?(tiny_tmp)
      tiny_tmp.url = normalize_url_shape(tiny_tmp.url, keep_constraints: keep_constraints) unless verbatim
      key, unified_url = dedup_key(tiny_tmp, verbatim, keep_constraints, declaration_scopes, cross_tech_keys)
      if template = tiny_tmp.prefix_template
        tiny_tmp.prefix_template = nil
        fallback = tiny_tmp
        fallback.mark_resolution("prefix")
        fallback.url = normalize_url_shape(template.url)
        # Merging the concrete route mutates its arrays. Keep this call's
        # evidence independent until we know which handler and inputs survive.
        fallback.details = tiny_tmp.details
        fallback.params = tiny_tmp.params.dup
        fallback.tags = tiny_tmp.tags.dup
        fallback.callees = tiny_tmp.callees.dup
        fallback_key, _ = dedup_key(fallback, false, false, declaration_scopes, cross_tech_keys)
        (prefix_templates[{template, fallback_key}] ||= [] of {RouteKey, Endpoint}) << {key, fallback}
      end

      # Folded into the code routes at its path once they are all merged.
      if proxy_route?(tiny_tmp) && code_paths.includes?(unified_url)
        held << {key, tiny_tmp}
        next
      end

      if final_map.has_key?(key)
        dup = final_map[key]
        @logger.debug_sub "  - Found duplicated endpoint: #{tiny_tmp.method} #{tiny_tmp.url}"
        duplicate_count += 1
        if dup.internal != tiny_tmp.internal
          # A Feign / `@HttpExchange` client declares a request the app
          # sends; it says nothing about the served route at that address, so
          # only its location and technology ride along.
          served, client = dup.internal ? {tiny_tmp, dup} : {dup, tiny_tmp}
          client.details.code_paths.each do |path_info|
            served.details.add_path(path_info) unless served.details.code_paths.includes?(path_info)
          end
          final_map[key] = absorb_technologies(served, client)
          next
        end
        final_map[key] = merge_duplicate(dup, tiny_tmp)
      else
        final_map[key] = tiny_tmp
      end
    end
    restore_unrepresented_templates(final_map, prefix_templates)
    fold_proxy_routes(final_map, held)

    @logger.verbose_sub "➔ Total duplicated endpoints: #{duplicate_count}"
    merged = merge_concrete_example_endpoints(final_map.values)
    tag_spec_only_endpoints(prune_collection_graphql_transport_endpoints(merged))
  end

  private def dedup_key(endpoint, verbatim, keep_constraints, declaration_scopes, cross_tech_keys)
    dedup_url = verbatim ? endpoint.url : normalize_url_shape(endpoint.url, collection_endpoint?(endpoint), keep_constraints)
    unified_url = verbatim ? dedup_url : unify_path_placeholders(dedup_url)
    # Placeholder spellings are unified only where another technology
    # reports the route too (code + spec/collection). Within one analyzer,
    # `/users/{id}` and `/users/{user}` are kept as it reported them.
    scope = route_scope(endpoint, unified_url, declaration_scopes)
    dedup_url = unified_url if cross_tech_keys.includes?({endpoint.method, unified_url, scope})
    # A lone SDL file falls back to `/graphql`; Django mounts the same
    # schema at `graphql/`. One operation either way.
    dedup_url = dedup_url.sub("/#", "#") if graphql_endpoint?(endpoint)

    { {endpoint.method, dedup_url, scope, route_condition_key(endpoint), proxy_route_key(endpoint)}, unified_url }
  end

  # A default can share an address with a separately registered handler.
  # Drop a call's symbolic spelling only if a merged row for one of its
  # concrete defaults still carries the evidence of that particular call.
  private def restore_unrepresented_templates(final_map, prefix_templates) : Nil
    prefix_templates.each do |(_, key), alternatives|
      alternatives.each do |_, fallback|
        covered = alternatives.any? do |concrete_key, _|
          concrete = final_map[concrete_key]
          concrete.handler == fallback.handler &&
            fallback.details.code_paths.all? { |location| concrete.details.code_paths.includes?(location) } &&
            fallback.params.all? { |param| concrete.params.includes?(param) }
        end
        next if covered
        existing = final_map[key]?
        final_map[key] = existing ? merge_duplicate(existing, fallback) : fallback
      end
    end
  end

  private def resolve_scan_bases : Array(String)
    raw = @options["base"]?
    return [] of String unless raw
    (raw.as_a?.try(&.map(&.to_s)) || [raw.to_s]).reject(&.empty?).map { |base| Noir::PathScope.normalize_root(base) }.uniq!
  end

  private def project_label(scope : String) : String?
    return if scope.empty?
    return unless root = Noir::PathScope.longest_base(scope, @bases)

    relative = scope[root.size..].lstrip('/')
    return relative.presence || "." if @bases.size == 1

    # Explicit roots are paired by their argument order in diff scans.
    # Their names on disk can differ between the two source trees.
    name = "base #{@bases.index!(root) + 1}"
    relative.empty? ? name : "#{name}/#{relative}"
  end

  private def record_origin(endpoint : Endpoint) : Endpoint
    details = endpoint.details
    return endpoint unless technology = details.technology.presence
    path = details.code_paths.first?.try(&.path)
    project = project_label(framework_source_scope(endpoint)) || details.project.presence
    platform = if technology.in?("ios", "android")
                 technology
               elsif technology == "well_known_applinks"
                 case File.basename(path || "")
                 when "assetlinks.json"                                               then "android"
                 when "apple-app-site-association", "apple-app-site-association.json" then "ios"
                 end
               end
    kind = case NoirTechs.view(technology)
           when "gateway" then "infra"
           when "spec"    then "spec"
           when "traffic" then "traffic"
           else
             if technology == "well_known_applinks" || (platform && path && path.ends_with?(/\.(?:xml|plist|entitlements)\z/))
               "config"
             else
               "code"
             end
           end

    if details.origins.empty?
      variant_path = path.try { |file| Noir::PathScope.base_relative(file, @bases) } if platform == "android"
      variant = variant_path.try(&.match(%r{(?:^|/)src/([^/]+)/(?:AndroidManifest\.xml|res/)}).try(&.[1])) if platform == "android"
      variant = nil if variant == "main"
      app = endpoint.metadata.try(&.["package"]?).presence if platform
      details.origins = [Origin.new(technology, kind, project, platform, variant, app)]
    else
      # An analyzer can supply configuration identity before project scope is known.
      details.origins = details.origins.map do |origin|
        Origin.new(origin.technology, origin.kind, origin.project || project, origin.platform, origin.variant, origin.application)
      end
    end
    details.add_technology(technology)
    details.project = project if project && project != "." && !NoirTechs::DECLARATION_TECHS.includes?(technology)
    endpoint.details = details
    endpoint
  end

  private def origin_scope(endpoint : Endpoint) : RouteScope
    project, platform, application, variant = endpoint.details.origin_identity
    {project.presence || framework_source_scope(endpoint), platform, application, variant}
  end

  private def declaration_for_scope?(endpoint : Endpoint) : Bool
    kind = endpoint.details.primary_origin.try(&.kind)
    !endpoint.non_http? && (kind.in?("spec", "traffic") || graphql_endpoint?(endpoint) && source_document_endpoint?(endpoint))
  end

  # A project-less API document can describe a single implementation at the
  # matching address. An unscoped implementation is itself a distinct scope.
  private def infer_declaration_scopes(endpoints : Array(Endpoint)) : Hash({String, String}, String)
    scopes = Hash({String, String}, Set(String)).new
    endpoints.each do |endpoint|
      next unless declaration_for_scope?(endpoint) && origin_scope(endpoint)[0].empty?
      url = unify_path_placeholders(normalized_dedup_url(endpoint)).sub("/#", "#")
      scopes[{endpoint.method, url}] ||= Set(String).new
    end
    return {} of {String, String} => String if scopes.empty?

    endpoints.each do |endpoint|
      next if endpoint.non_http? || source_document_endpoint?(endpoint)
      url = unify_path_placeholders(normalized_dedup_url(endpoint)).sub("/#", "#")
      if candidates = scopes[{endpoint.method, url}]?
        candidates << origin_scope(endpoint)[0]
      end
    end
    result = {} of {String, String} => String
    scopes.each do |key, values|
      result[key] = values.first if values.size == 1
    end
    result
  end

  private def route_scope(endpoint : Endpoint, url : String, inferred : Hash({String, String}, String)) : RouteScope
    scope = origin_scope(endpoint)
    return scope unless scope[0].empty? && declaration_for_scope?(endpoint)
    {inferred[{endpoint.method, url.sub("/#", "#")}]? || "", nil, nil, nil}
  end

  # A repository can carry an API document because it implements it or
  # because it publishes it for others. When code analyzers ran and none of
  # them reported a spec operation, say so instead of dropping it.
  private def tag_spec_only_endpoints(endpoints : Array(Endpoint)) : Array(Endpoint)
    code_projects = endpoints.compact_map { |endpoint| origin_scope(endpoint)[0] if code_technology_contributed?(endpoint) }.to_set
    return endpoints if code_projects.empty?

    endpoints.each_with_index do |endpoint, idx|
      next unless endpoint.details.contributing_technologies.any? { |technology| SPEC_ONLY_TECHNOLOGIES.includes?(technology) }
      next if code_technology_contributed?(endpoint)
      next unless code_projects.includes?(origin_scope(endpoint)[0])
      endpoint.add_tag(Tag.new("spec-only", "Declared by an API specification; no code analyzer reported this route", "optimizer"))
      endpoints[idx] = endpoint
    end
    endpoints
  end

  private def code_technology_contributed?(endpoint : Endpoint) : Bool
    endpoint.details.contributing_technologies.any? { |technology| !NoirTechs::DECLARATION_TECHS.includes?(technology) }
  end

  # An AI endpoint that names a static route under another path-param
  # spelling (see AI_FOLD_PLACEHOLDER_RE) folds into the static one: its
  # technology, code path and params stay primary; the AI's non-path params,
  # code paths in other files and its `ai` technology ride along as evidence.
  # Only AI-vs-static pairs are compared, so static-vs-static dedup is
  # unchanged.
  private def fold_ai_into_static(endpoints : Array(Endpoint)) : Array(Endpoint)
    ai, static = endpoints.partition { |endpoint| endpoint.details.technology == "ai" }
    return endpoints if ai.empty? || static.empty?

    static = static.sort_by { |endpoint| endpoint_order_key(endpoint) }
    index = {} of {String, String, RouteScope} => Int32
    static.each_with_index { |endpoint, idx| index[ai_fold_key(endpoint)] ||= idx }

    unmatched = ai.reject do |endpoint|
      next false unless idx = index[ai_fold_key(endpoint)]?
      endpoint.params = endpoint.params.reject { |param| param.param_type == "path" }
      merge_params(static[idx], endpoint)
      endpoint.details.code_paths.each do |path_info|
        static[idx].details.add_path(path_info) unless static[idx].details.code_paths.any? { |existing| existing.path == path_info.path }
      end
      static[idx] = absorb_technologies(static[idx], endpoint)
      true
    end
    static + unmatched
  end

  private def ai_fold_key(endpoint : Endpoint) : {String, String, RouteScope}
    segments = comparable_path_segments(endpoint.url.sub(URL_AUTHORITY_RE, ""))
    {endpoint.method, "/" + segments.map { |seg| seg.matches?(AI_FOLD_PLACEHOLDER_RE) ? "{}" : seg }.join('/'), origin_scope(endpoint)}
  end

  private def merge_params(target : Endpoint, source : Endpoint, drop_collection_noise : Bool = false, skip_path : Bool = false) : Nil
    drop_sample_body = drop_collection_noise && collection_endpoint?(source) && declares_inputs?(target)
    source.params.each do |param|
      next if drop_collection_noise && collection_noise_param?(source, param)
      next if drop_sample_body && collection_body_param?(param)
      next if skip_path && param.param_type == "path"

      target.push_param(param)
    end
  end

  # Folds each concrete collection request (`/users/42`) into the first
  # templated endpoint (`/users/{id}`) it instantiates.
  #
  # A template matches when its literal segments equal the request's and each
  # placeholder sits on an example value (`42`, a UUID, `:id`). Templates are
  # indexed by {method, size}, then placeholder mask, then literal segments,
  # so a request looks up one list per mask instead of testing every template:
  # a collection's `:id` URLs are all templates, and that scan was O(n²).
  private def merge_concrete_example_endpoints(endpoints : Array(Endpoint)) : Array(Endpoint)
    templates = Hash({String, Int32}, Hash(Array(Bool), Hash(Array(String), Array(Int32)))).new
    endpoints.each_with_index do |endpoint, idx|
      next unless templated_endpoint?(endpoint)
      segments = comparable_path_segments(endpoint.url)
      mask = segments.map { |seg| placeholder_segment?(seg) }
      next unless mask.includes?(true)
      by_mask = templates[{endpoint.method, segments.size}] ||= Hash(Array(Bool), Hash(Array(String), Array(Int32))).new
      by_literals = by_mask[mask] ||= Hash(Array(String), Array(Int32)).new
      (by_literals[masked_segments(segments, mask)] ||= [] of Int32) << idx
    end
    return endpoints if templates.empty?

    # A merge can change a template's origins, so its cached scope is dropped.
    scopes = Hash(Int32, RouteScope).new
    removed = Set(Int32).new
    endpoints.each_with_index do |source, source_idx|
      next unless concrete_example_source?(source)
      concrete_segments = comparable_path_segments(source.url)
      next unless by_mask = templates[{source.method, concrete_segments.size}]?

      examples = concrete_segments.map { |seg| example_path_value?(seg) }
      source_scope = scopes[source_idx] ||= origin_scope(source)
      best = nil
      by_mask.each do |mask, by_literals|
        next unless mask.each_with_index.all? { |placeholder, idx| !placeholder || examples[idx] }
        next unless candidates = by_literals[masked_segments(concrete_segments, mask)]?

        # A collection `:id` URL is both a source and a template, so two of
        # them would fold into each other and both vanish; a template that
        # already folded away is gone too.
        hit = candidates.find do |target_idx|
          target_idx != source_idx && !removed.includes?(target_idx) &&
            (scopes[target_idx] ||= origin_scope(endpoints[target_idx])) == source_scope
        end
        best = hit if hit && (best.nil? || hit < best)
      end
      next unless best

      endpoints[best] = merge_endpoint_context(endpoints[best], source)
      scopes.delete(best)
      removed << source_idx
    end

    merged = [] of Endpoint
    endpoints.each_with_index do |endpoint, idx|
      merged << endpoint unless removed.includes?(idx)
    end
    merged
  end

  # Placeholder positions blanked out; path segments are never empty.
  private def masked_segments(segments : Array(String), mask : Array(Bool)) : Array(String)
    segments.map_with_index { |seg, idx| mask[idx] ? "" : seg }
  end

  private def concrete_example_source?(endpoint : Endpoint) : Bool
    return false if endpoint.url.empty?
    return false if endpoint.url.matches?(ABSOLUTE_URL_RE)
    # Only `{}` disqualifies: a collection's `/users/:userId` is a path
    # variable the request fills in, so it still folds into a code template.
    return false if endpoint.url.includes?("{") && endpoint.url.includes?("}")
    return false if graphql_endpoint?(endpoint)
    collection_endpoint?(endpoint)
  end

  private def templated_endpoint?(endpoint : Endpoint) : Bool
    return false if endpoint.url.empty?
    return false if endpoint.url.matches?(ABSOLUTE_URL_RE)
    return false if graphql_endpoint?(endpoint)
    templated_url?(endpoint.url)
  end

  private def templated_url?(url : String) : Bool
    (url.includes?("{") && url.includes?("}")) || url.matches?(Noir::URLPath::WHOLE_SEGMENT_PLACEHOLDER_RE)
  end

  private def collection_endpoint?(endpoint : Endpoint) : Bool
    {"insomnia", "postman", "http_file"}.includes?(endpoint.details.technology || "")
  end

  private def source_document_endpoint?(endpoint : Endpoint) : Bool
    technology = endpoint.details.technology || ""
    return true if NoirTechs::DECLARATION_TECHS.includes?(technology)
    # A Strapi content-type schema is a `.json` file, but Strapi serves it.
    return false if NoirTechs::IMPLEMENTATION_TECHS.includes?(technology)

    code_paths = endpoint.details.code_paths
    !code_paths.empty? && code_paths.all? { |path_info| MediaFilter.spec_document?(path_info.path) }
  end

  private def source_collection_pair?(target : Endpoint, source : Endpoint) : Bool
    collection_endpoint?(target) != collection_endpoint?(source)
  end

  private def collection_noise_param?(endpoint : Endpoint, param : Param) : Bool
    return false unless collection_endpoint?(endpoint)

    collection_noise_header_param?(param)
  end

  # A collection request's body is sample data, and a test may send fields
  # the handler never reads to check that they are ignored. Once the code
  # names its own inputs, only those describe the endpoint; a handler the
  # analyzer read no inputs from keeps the sample as its only hint. Path,
  # header and cookie params say nothing about the body (`db.insert(req.body)`
  # beside one `req.headers[...]` read).
  private def collection_body_param?(param : Param) : Bool
    {"json", "form"}.includes?(param.request_type)
  end

  private def declares_inputs?(endpoint : Endpoint) : Bool
    endpoint.params.any? { |param| !{"path", "header", "cookie"}.includes?(param.param_type) }
  end

  private def collection_noise_header_param?(param : Param) : Bool
    return false unless param.param_type == "header"

    COLLECTION_NOISE_HEADERS.includes?(param.name.downcase)
  end

  private def comparable_path_segments(url : String) : Array(String)
    path = url.split('?').first.split('#').first
    path.split('/').reject(&.empty?)
  end

  private def placeholder_segment?(segment : String) : Bool
    # `{id}` / `{id:regex}`, Express/Rails `:id`, Flask `<id>` / `<int:id>`.
    segment.matches?(/\A(?:\{[A-Za-z_][A-Za-z0-9_]*(?::[^{}]+)?\}|:[A-Za-z_]\w*|<(?:[A-Za-z_]\w*:)?[A-Za-z_]\w*>)\z/)
  end

  private def example_path_value?(segment : String) : Bool
    return true if segment.matches?(/\A\d+\z/)
    return true if segment.matches?(/\A[0-9a-fA-F]{24}\z/)
    return true if segment.matches?(/\A[^\/{}]*:[A-Za-z_][A-Za-z0-9_]*[^\/{}]*\z/)
    segment.matches?(/\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z/)
  end

  private def merge_duplicate(dup : Endpoint, tiny_tmp : Endpoint) : Endpoint
    if graphql_endpoint?(dup) || graphql_endpoint?(tiny_tmp)
      dup = merge_graphql_params(dup, tiny_tmp)
    else
      # The key unifies placeholder spellings, so the duplicate may name
      # its slots differently (`/items/{item_id}` vs `/items/:itemId`).
      # The winner's URL is the one reported (a foreign `{name:regex}` is
      # dropped below); the loser's path params would name slots that URL
      # does not have.
      merge_params(dup, tiny_tmp, source_collection_pair?(dup, tiny_tmp), skip_path: dup.url != tiny_tmp.url)
    end
    merge_declared_access(dup, tiny_tmp)
    tiny_tmp.tags.each { |tag| merge_tag(dup, tag) }
    tiny_tmp.callees.each do |callee|
      dup.push_callee(callee)
    end
    # Decided before the paths merge: once the handler's path is in
    # `code_paths`, the "every path is a document" check no longer holds.
    dup = promote_source_context(dup, tiny_tmp)
    tiny_tmp.details.code_paths.each do |path_info|
      dup.details.add_path(path_info) unless dup.details.code_paths.any? { |existing| existing == path_info }
    end
    dup = promote_scalar_context(dup, tiny_tmp)
    dup = absorb_technologies(dup, tiny_tmp)
    if handler = tiny_tmp.handler
      dup.handler = dup.handler.try(&.with_locations_from(handler)) || handler
    end
    # After promotion, so a specification's bare `{id}` does not erase the
    # code constraint it was just replaced with.
    drop_foreign_placeholder_constraint(dup, tiny_tmp)
  end

  # `{id:[0-9]+}` and `{id}` are the same slot. The constraint stays when
  # every code registration carries one (chi, gorilla/mux, Laravel): it
  # selects the route, and a specification's bare `{id}` only describes
  # that route. It does not stay when another code analyzer registered the
  # slot without the regex. Go 1.22 ServeMux's `{id}` is not `{id:[0-9]+}`,
  # and reporting the chi spelling on a merged `go_http` route hands
  # consumers a pattern the mux rejects. Two constrained spellings are
  # left on the winner — `{type:issues}` and `{type:pulls}` are different
  # routes, not one slot with a foreign regex.
  private def drop_foreign_placeholder_constraint(target : Endpoint, source : Endpoint) : Endpoint
    return target if target.url == source.url

    relaxed_target = strip_brace_constraints(target.url)
    relaxed_source = strip_brace_constraints(source.url)
    return target unless relaxed_target == relaxed_source

    target_bare = target.url == relaxed_target
    source_bare = source.url == relaxed_source
    return target if target_bare == source_bare

    bare = target_bare ? target : source
    return target if source_document_endpoint?(bare)

    target.url = relaxed_target
    target
  end

  # An Ingress rule or an Envoy route without a `:method` matcher sends every
  # method to its backend, so it is `ANY`; the code behind it says which
  # methods exist. Where code serves its path, the row is merged into each
  # of those routes, as it was while these analyzers reported `GET` (#3081):
  # its host, TLS and guard hold in front of that code. It is held out of
  # the dedup until then, so it does not first merge into another `ANY`
  # declaration (nginx) at the path. Elsewhere it stays `ANY`.
  private def proxy_route?(endpoint : Endpoint) : Bool
    endpoint.method == "ANY" && PROXY_ROUTE_TECHNOLOGIES.includes?(endpoint.details.technology || "")
  end

  # An `ANY` Ingress or Envoy row stays apart from another technology's `ANY`
  # row (an nginx location) at its path: a guard only one of them states
  # would cover the other's open route, and its TLS the other's http one.
  # Ingress rules for different Services front different workloads, so
  # they stay apart too.
  private def proxy_route_key(endpoint : Endpoint) : String
    return "" unless proxy_route?(endpoint)
    backend = proxy_backend(endpoint)
    "|proxy:#{endpoint.details.technology}#{"|svc:#{backend}" unless backend.empty?}"
  end

  private def proxy_backend(endpoint : Endpoint) : String
    endpoint.tags.find(&.name.==("ingress-backend")).try(&.description) || ""
  end

  # Dedup-key URLs (placeholders unified) a code analyzer reports.
  private def code_route_paths(endpoints : Array(Endpoint)) : Set(String)
    paths = Set(String).new
    return paths unless endpoints.any? { |endpoint| proxy_route?(endpoint) }
    endpoints.each do |endpoint|
      technology = endpoint.details.technology
      next if endpoint.non_http? || technology.nil? || NoirTechs::DECLARATION_TECHS.includes?(technology)
      paths << unify_path_placeholders(normalized_dedup_url(endpoint))
    end
    paths
  end

  private def fold_proxy_routes(final_map : Hash(RouteKey, Endpoint), held : Array({RouteKey, Endpoint})) : Nil
    return if held.empty?

    opened = Set(RouteKey).new
    code = Hash({String, RouteScope}, Array(RouteKey)).new
    final_map.each do |key, endpoint|
      next if endpoint.non_http? || !code_technology_contributed?(endpoint)
      (code[{unify_path_placeholders(key[1]), key[2]}] ||= [] of RouteKey) << key
    end
    entries = held.map do |key, proxy|
      {key, proxy, unify_path_placeholders(key[1]), key[2]}
    end
    # Ingress rules that send one path to different Services front different
    # workloads, and nothing says which of them is the code: none folds. Only
    # client-facing rules vote: a defaultBackend never serves a path a rule
    # claims, and a rewrite row is the upstream path, not a competing route.
    # ponytail: no Service-to-code tie (a Service manifest beside the code
    # is not in the Ingress file set); add one to fold the matching rule.
    backends = Hash({String, RouteScope}, Set(String)).new
    entries.each do |_, proxy, path, scope|
      backend = proxy_backend(proxy)
      next if backend.empty? || proxy.tags.none? { |tag| tag.name == "ingress-source" && tag.description == "rule" }
      (backends[{path, scope}] ||= Set(String).new) << backend
    end
    entries.each do |key, proxy, path, scope|
      targets = [] of RouteKey
      unless proxy.details.technology == "k8s_ingress" && backends[{path, scope}]?.try(&.size.> 1)
        targets = (code[{path, scope}]? || targets)
          .group_by(&.[0]).values.compact_map { |rows| rows[0] if rows.size == 1 }
      end
      targets = [key] if targets.empty?
      open = proxy.tags.none? { |tag| tag.name == "auth" && tag.tagger == Tag.declared_access_tagger(proxy.details.technology || "") }
      targets.each do |target|
        opened << target if open
        # Each merge takes the row's arrays, so every route gets its own copy.
        copy = proxy
        copy.tags = proxy.tags.dup
        copy.params = proxy.params.dup
        copy.callees = proxy.callees.dup
        details = copy.details
        details.code_paths = details.code_paths.dup
        details.technologies = details.technologies.dup
        copy.details = details
        final_map[target] = (existing = final_map[target]?) ? merge_duplicate(existing, copy) : copy
      end
    end

    # `merge_declared_access` lifts a guard only for an open declaration of
    # the same technology; an open Envoy route in front of the route an
    # Ingress guards is a way in all the same.
    taggers = PROXY_ROUTE_TECHNOLOGIES.map { |technology| Tag.declared_access_tagger(technology) }
    opened.each do |target|
      next unless endpoint = final_map[target]?
      endpoint.tags.reject! { |tag| tag.name == "auth" && taggers.includes?(tag.tagger) }
    end
  end

  private def merge_endpoint_context(target : Endpoint, source : Endpoint) : Endpoint
    if graphql_endpoint?(target) || graphql_endpoint?(source)
      target = merge_graphql_params(target, source)
    else
      # The template's URL is kept, so the example's path params (a
      # collection's `:userId` variable) would name slots it does not have.
      merge_params(target, source, source_collection_pair?(target, source), skip_path: target.url != source.url)
    end

    source.tags.each { |tag| merge_tag(target, tag) }
    source.callees.each do |callee|
      target.push_callee(callee)
    end
    target = promote_source_context(target, source)
    source.details.code_paths.each do |path_info|
      target.details.add_path(path_info) unless target.details.code_paths.any? { |existing| existing == path_info }
    end
    target = absorb_technologies(target, source)

    target
  end

  # Preserve all contributing origins when one endpoint supplies the display
  # fields and another supplies parameters, paths or tags.
  private def absorb_technologies(target : Endpoint, source : Endpoint) : Endpoint
    details = target.details
    details.add_technology(details.technology)
    source.details.contributing_technologies.each { |technology| details.add_technology(technology) }
    details.origins = (details.origins + source.details.origins).uniq!
    if details.project.empty? && !source.details.project.empty?
      details.project = source.details.project
    end
    target.details = details
    target
  end

  # Declarations in one scope routing one path merge into one row. The access
  # rule each declares guards only its own, so a guarded and an open
  # declaration of the same technology make an open row: the guard is kept
  # only while every declaration of that technology merged so far states
  # one. Runs before the tags merge, which would otherwise union them.
  #
  # nginx and an Ingress enforce their rule in front of whatever serves the
  # route, so it holds over the code behind them too. An OAS `security`
  # only documents the API, and a generator's global default (swaggo's
  # `@security`) covers the login and share-link routes the code leaves
  # open. Once code serves the route, its own guards decide.
  private def merge_declared_access(target : Endpoint, source : Endpoint) : Nil
    if code_technology_contributed?(target) || code_technology_contributed?(source)
      SPEC_ONLY_TECHNOLOGIES.each do |documented|
        tagger = Tag.declared_access_tagger(documented)
        target.tags.reject!(&.tagger.==(tagger))
        source.tags.reject!(&.tagger.==(tagger))
      end
    end

    # The first declaration of a technology brings its guard in as is.
    technology = source.details.technology
    if technology && target.details.technologies.includes?(technology)
      tagger = Tag.declared_access_tagger(technology)
      guard = ->(tag : Tag) { tag.name == "auth" && tag.tagger == tagger }
      if target.tags.any?(&guard) && source.tags.any?(&guard)
        join_declared_requires(target, source, guard) unless SPEC_ONLY_TECHNOLOGIES.includes?(technology)
      else
        target.tags.reject!(&guard)
        source.tags.reject!(&guard)
      end
    end

    # A Swagger 2 and an OpenAPI 3 document of one route are alternatives
    # like two documents of one contract.
    join_declared_requires(target, source, ->(tag : Tag) { SPEC_ONLY_ACCESS_TAGGERS.includes?(tag.tagger) })
  end

  # Each declaration guards the calls it routes, so a caller either one
  # admits reaches the merged row. Every access tag `selects` of the row
  # carries the joined requirement, which also lets `merge_tag` fold two
  # tags with one text into one, as it did before tags carried `requires`.
  private def join_declared_requires(target : Endpoint, source : Endpoint, selects : Tag -> Bool) : Nil
    side = ->(endpoint : Endpoint) { endpoint.tags.select(&selects).flat_map { |tag| Access.of(tag) }.uniq! }
    sides = {side.call(target), side.call(source)}
    return if sides.any?(&.empty?) || (target.tags + source.tags).none? { |tag| selects.call(tag) && tag.requires }

    joined = Access.either(sides[0].map(&.any_of), sides[1].map(&.any_of))
    # Past the cap the requirement is the guard's text, which still refuses
    # anonymous callers when both sides do.
    floor = joined.size > Access::MAX_CLAUSES && sides.all? { |clauses| Access.cell(clauses, Access::Atom.new(:anonymous)) == false }
    {target, source}.each do |endpoint|
      endpoint.tags.map! do |tag|
        next tag unless selects.call(tag)
        tag.requires = if floor
                         [Access::Clause.new([Access::Atom.new(:authenticated)], tag.description, tag.path, tag.line),
                          Access::Clause.unresolved(tag.description, tag.description, tag.path, tag.line)]
                       else
                         Access.clauses(joined, tag.description, tag.path, tag.line)
                       end
        tag
      end
    end
  end

  private def merge_tag(target : Endpoint, tag : Tag) : Nil
    return if duplicate_graphql_operation_tag?(target, tag)

    # `add_tag` keeps one tag per (name, tagger); a merge keeps every distinct
    # value, since two Ingress hosts routing one path are both facts.
    target.tags << tag unless target.tags.includes?(tag)
  end

  private def promote_source_context(target : Endpoint, source : Endpoint) : Endpoint
    # Imported collections and specification documents are declarations of an
    # endpoint, not its executable handler. If one sorts first, make the
    # implementation the primary context while retaining every contributing
    # path for reporting and later AI-context scans.
    return target unless source_document_endpoint?(target)
    return target if source_document_endpoint?(source)

    # Read before `technology` below turns into the code's.
    drop_sample_body = collection_endpoint?(target) && declares_inputs?(source)
    details = target.details
    details.technology = source.details.technology if source.details.technology
    # The document's path params name the document's slots; once the URL is
    # the code's spelling (`/users/:id`, not `/users/:userId`), only the
    # code's path params describe it. `merge_params` skipped the source's
    # path params for exactly this mismatch, so take them now.
    if target.url != source.url
      target.params.reject! { |param| param.param_type == "path" }
      source.params.each { |param| target.params << param if param.param_type == "path" }
    end
    target.url = source.url

    promoted = [] of PathInfo
    source.details.code_paths.each do |path_info|
      promoted << path_info unless promoted.any? { |existing| existing == path_info }
    end
    target.details.code_paths.each do |path_info|
      promoted << path_info unless promoted.any? { |existing| existing == path_info }
    end
    details.code_paths = promoted
    target.details = details
    # Strip the collection's boilerplate headers and sample body fields, but
    # not one the handler itself reads (`req.headers['origin']`): that one
    # is real input.
    target.params.reject! do |param|
      (collection_noise_header_param?(param) || (drop_sample_body && collection_body_param?(param))) &&
        source.params.none? { |own| own.name == param.name && own.request_type == param.request_type }
    end
    target
  end

  # Carry the losing duplicate's scalar fields onto the winner.
  #
  # The dedup merges four collections (params, tags, callees, code_paths) and
  # used to discard everything else the loser knew. Which of two endpoints
  # with the same `(method, url, scope)` wins is decided by source location,
  # so the facts below were kept or lost depending on which file happened to
  # sort first:
  #
  # - `protocol`: ~20 analyzers set `ws` on endpoints that also have an
  #   ordinary HTTP path (`python/fastapi.cr`, `python/starlette.cr`,
  #   `java/spring.cr`, `elixir/phoenix_channel.cr`, …). the `websocket` tagger
  #   keys off exactly this field and the taggers run *after* the optimizer,
  #   so losing it dropped the `websocket` tag from the report.
  # - `metadata`: the mobile deep-link facts (action/category/host/package).
  # - `details.status_code`: recorded by spec/capture-derived analyzers.
  # - `kind`: Next.js marks server actions here; the plain report prints it.
  # - `resolution`: a claim either row marks stays marked. A row without the
  #   mark has not been shown to resolve that claim (no producer may read it
  #   at all; a spec's path can lack the same base), so a merge never makes a
  #   claim more certain. On the same claim the winner's value is kept.
  #
  # `internal` is not carried: a client declaration never merges into a
  # served route here (see `optimize_endpoints`), so both sides agree on it.
  #
  # Returns the endpoint: `Endpoint` is a struct, so these writes land on a
  # copy unless the caller assigns the result back.
  private def promote_scalar_context(target : Endpoint, source : Endpoint) : Endpoint
    target.protocol = source.protocol if target.protocol == "http" && source.protocol != "http"
    target.metadata = source.metadata if target.metadata.nil?
    target.kind = source.kind if target.kind.empty?
    if marks = source.resolution
      target.resolution = target.resolution.try { |own| marks.merge(own) } || marks
    end

    if target.details.status_code.nil? && (status_code = source.details.status_code)
      details = target.details
      details.status_code = status_code
      target.details = details
    end

    target
  end

  private def cross_technology_duplicate_keys(endpoints : Array(Endpoint),
                                              inferred : Hash({String, String}, String)) : Set({String, String, RouteScope})
    spellings_by_key = Hash({String, String, RouteScope}, Hash(String, String?)).new

    endpoints.each do |endpoint|
      raw_url = endpoint.url
      # Literal URLs already deduplicate by the same key across technologies.
      # Normalization can create a slot from a named capture or interpolation.
      next unless raw_url.includes?('{') || raw_url.includes?(':') || raw_url.includes?('<')

      shaped_url = normalized_dedup_url(endpoint)
      next if shaped_url.empty?
      url = endpoint.non_http? ? shaped_url : unify_path_placeholders(shaped_url)
      # Keep literal `{}` rows too: that spelling can share a key with a
      # named slot from another analyzer.
      next if url == shaped_url && !url.includes?("{}")

      key = {endpoint.method, url, route_scope(endpoint, url, inferred)}
      technology = endpoint.details.technology || ""
      spellings = spellings_by_key[key] ||= Hash(String, String?).new
      # Once one analyzer reports multiple spellings, keep that ambiguity.
      prior = spellings.fetch(technology, shaped_url)
      spellings[technology] = prior == shaped_url ? shaped_url : nil
    end

    keys = Set({String, String, RouteScope}).new
    spellings_by_key.each do |key, spellings|
      keys << key if spellings.size > 1 && !spellings.has_value?(nil)
    end
    keys
  end

  private def normalized_dedup_url(endpoint : Endpoint) : String
    url = endpoint.url
    return "" if url.empty?

    normalized = url
    absolute_url = normalized.matches?(ABSOLUTE_URL_RE)
    normalized = "/#{normalized}" if !absolute_url && normalized[0] != '/' && !endpoint.non_http?
    return normalized if endpoint.non_http?
    normalize_url_shape(normalized, collection_endpoint?(endpoint), regex_placeholders?(endpoint))
  end

  # Dedup-key form of a URL: every whole-segment placeholder becomes `{}`, so
  # one route reported by its code (`/users/:id`) and by a spec or collection
  # (`/users/{userId}`) is one endpoint. A literal segment (`/users/new`)
  # stays distinct. Only the key changes. Applied only across technologies
  # (see `cross_technology_duplicate_keys`).
  # ponytail: placeholders differing only by constraint (`{id:[0-9]+}` vs
  # `{name:[a-z]+}`) also unify, since the key ignores the constraint.
  # The reported spelling is chosen at the merge: a code registration
  # with no constraint wins over `{id:[0-9]+}`
  # (`drop_foreign_placeholder_constraint`).
  private def unify_path_placeholders(url : String) : String
    Noir::URLPath.unify_path_placeholders(url)
  end

  # Handlers that share an address but match different request conditions
  # (Spring `params="ticket"` vs `params="relink"`) are separate endpoints:
  # unioning them would send every handler's selector in one request.
  private def route_condition_key(endpoint : Endpoint) : String
    return "" if endpoint.route_conditions.empty?
    "|" + endpoint.route_conditions.map { |param| "#{param.param_type}:#{param.name}=#{param.value}" }.sort!.join("&")
  end

  # The project of the declaring file, or the deployable app within it.
  private def framework_source_scope(endpoint : Endpoint) : String
    first_path = endpoint.details.code_paths.first?.try(&.path)
    return "" unless first_path

    if endpoint.details.technology == "ios"
      ios_scope = ios_project_scope(first_path)
      return ios_scope if ios_scope
    end

    scope = source_project_scope(first_path)
    return scope if @python_split_roots.empty?
    owner = python_app_owner(endpoint)
    owner && @python_split_roots.includes?(owner[0]) ? owner[1] : scope
  end

  private def ios_project_scope(path : String) : String?
    locator = CodeLocator.instance
    dirs = @ios_app_dirs ||= locator.all(Noir::LocatorKeys::IOS_INFO_PLIST).map do |plist|
      File.dirname(locator.expanded_path_for(plist))
    end.uniq!
    expanded = locator.expanded_path_for(path)
    owner = Noir::PathScope.longest_base(expanded, dirs)
    return owner if owner

    NoirMobileLinker::IosHandlers.xcode_project_root(path)
  end

  @ios_app_dirs : Array(String)?

  # Two FastAPI / Flask apps under one Python manifest (an API and a sidecar
  # deployed apart) are two deployables, like the `package main` dirs of one
  # Go module: a route belongs to the nearest directory that constructs an
  # app. A project is split only where two of its apps serve the same route,
  # so one app with routers in many files, or a sub-app it mounts under its
  # own prefix, stays whole. Once a project is split, every route with an app
  # owner takes that app's directory as its scope; a route with no owner
  # above it (a sibling router package, say) keeps the project scope.
  # Returns the split project roots.
  private def split_python_app_roots(endpoints : Array(Endpoint)) : Set(String)
    roots = Set(String).new
    # Owner lookup reads files, so only a route declared from two directories gets one.
    endpoints.select { |endpoint| python_app_path(endpoint) }
      .group_by { |endpoint| {endpoint.method, normalized_dedup_url(endpoint)} }
      .each_value do |group|
        next if group.map { |endpoint| File.dirname(python_app_path(endpoint) || "") }.uniq!.size < 2
        group.compact_map { |endpoint| python_app_owner(endpoint) }.group_by(&.[0]).each do |root, owners|
          roots << root if owners.map(&.[1]).uniq!.size > 1
        end
      end
    roots
  end

  private def python_app_path(endpoint : Endpoint) : String?
    return unless PYTHON_APP_TECHNOLOGIES.includes?(endpoint.details.technology || "")
    endpoint.details.code_paths.first?.try(&.path).try { |path| path if path.ends_with?(".py") }
  end

  # {project root, app dir} of a FastAPI / Flask endpoint: the nearest
  # directory at or above its file, within its project, that constructs an app.
  private def python_app_owner(endpoint : Endpoint) : Tuple(String, String)?
    return unless path = python_app_path(endpoint)

    start_dir = Noir::PathScope.expand(File.dirname(path))
    @python_app_owners.put_if_absent(start_dir) do
      root = source_project_scope(path).presence ||
             Noir::PathScope.longest_base(start_dir, @bases).try { |base| Noir::PathScope.normalize_root(base) }
      next unless root

      dir = start_dir
      loop do
        break {root, dir} if python_app_dir?(dir)
        parent = File.dirname(dir)
        break if dir == root || parent == dir || !Noir::PathScope.under_normalized_root?(parent, root)
        dir = parent
      end
    end
  end

  private def python_app_dir?(dir : String) : Bool
    @python_app_dirs.put_if_absent(dir) do
      (python_files_by_dir[dir]? || [] of String).any? do |file|
        content = CodeLocator.instance.read_source(file) || next false
        next false unless content.includes?("FastAPI") || content.includes?("Flask")
        content.scrub.gsub(PYTHON_TRIPLE_QUOTED_RE, "").matches?(PYTHON_APP_CONSTRUCTOR_RE)
      rescue IO::Error
        false
      end
    end
  end

  @python_files_by_dir : Hash(String, Array(String))?

  # Scanned `.py` files by expanded directory. Tests, installed packages,
  # `build/` / `dist/` output and copies under hidden directories are left out: a
  # test's own `app = FastAPI()` is no deployable, and a copy of an app is
  # the same app, so its routes keep merging with the original's.
  private def python_files_by_dir : Hash(String, Array(String))
    @python_files_by_dir ||= begin
      locator = CodeLocator.instance
      bases = @bases
      index = Hash(String, Array(String)).new
      locator.files_by_extension(".py").each do |file|
        base = Noir::PathScope.longest_base(file, bases)
        next if file.includes?("/site-packages/") || File.basename(file) == "conftest.py" || Analyzer::Python::PythonEngine.python_test_path?(file, base)
        next if Noir::PathScope.relative_under(file, base).split('/')[0...-1].any? { |dir| dir.starts_with?('.') || dir.in?("build", "dist") }
        (index[File.dirname(locator.expanded_path_for(file))] ||= [] of String) << file
      end
      index
    end
  end

  private def source_project_scope(path : String) : String
    return "" if path.empty?
    # Walked expanded, from the file up to the scan base that owns it. A
    # relative walk ended at `.` (its own dirname) without looking at the
    # root manifest of a `-b .` scan, and an absolute one ran on past the
    # base into whatever holds the checkout, so the scope hung on how the
    # base was spelled and where it sits.
    start_dir = Noir::PathScope.expand(File.directory?(path) ? path : File.dirname(path))
    # Keyed by directory: every code endpoint is scoped now, and its files
    # share far fewer directories than paths.
    project_scope = @source_scope_cache[start_dir] ||= begin
      scope = ""
      dir = start_dir
      bases = @bases
      floor = Noir::PathScope.longest_base(start_dir, bases).try { |base| Noir::PathScope.normalize_root(base) }

      loop do
        break if floor && !Noir::PathScope.under_normalized_root?(dir, floor)
        if project_manifest?(dir) || bazel_deployable_dir?(dir)
          scope = dir
          break
        end

        parent = File.dirname(dir)
        break if parent == dir
        dir = parent
      end

      # No manifest inside the base (`-b app/src`, `-b module/cmd`): with
      # several bases, each one is its own project, so two of them never
      # fold into one row. A single base stays unscoped.
      if scope.empty? && floor && bases.size > 1
        scope = floor
      end

      scope
    end

    # Go executables can own distinct scopes inside one module. Keep this
    # language-specific decision outside the directory-level manifest memo.
    return project_scope unless path.ends_with?(".go")
    module_root = project_scope.presence || Noir::PathScope.longest_base(start_dir, @bases)
    module_root && go_program_dir?(start_dir, module_root) ? start_dir : project_scope
  end

  private def project_manifest?(dir : String) : Bool
    locator = CodeLocator.instance
    if locator.scan_files_active?
      locator.source_files_in(dir).any? do |file|
        PROJECT_MANIFEST_FILES.includes?(File.basename(file)) || file.ends_with?(/\.(?:csproj|fsproj|vbproj)\z/)
      end
    else
      PROJECT_MANIFEST_FILES.any? { |manifest| locator.source_file?(File.join(dir, manifest)) }
    end
  end

  private def bazel_deployable_dir?(dir : String) : Bool
    {"BUILD", "BUILD.bazel"}.any? do |name|
      path = File.join(dir, name)
      next false unless CodeLocator.instance.source_file?(path)
      CodeLocator.instance.read_source(path).try(&.matches?(BAZEL_DEPLOYABLE_RE)) || false
    rescue IO::Error | InvalidByteSequenceError
      false
    end
  end

  # Whether `dir` holds a `package main` and the module at `module_root`
  # holds more than one such directory. A single-binary module keeps the
  # module as its scope, whatever directory its routes are declared in.
  private def go_program_dir?(dir : String, module_root : String) : Bool
    return false unless go_main_dirs.includes?(dir)
    count = @go_program_counts[module_root] ||= go_main_dirs.count { |main_dir| Noir::PathScope.under_normalized_root?(main_dir, module_root) }
    count > 1
  end

  @go_main_dirs : Set(String)?

  # Expanded directories of every scanned `package main`. Read off the
  # detector's file index rather than a glob, so `--exclude-path` and the
  # walk's pruning (`node_modules`, `.git`) hold here too.
  private def go_main_dirs : Set(String)
    @go_main_dirs ||= begin
      locator = CodeLocator.instance
      found = Set(String).new
      locator.files_by_extension(".go").each do |file|
        next if file.ends_with?("_test.go") || file.includes?("/vendor/") || file.includes?("/testdata/")
        dir = File.dirname(locator.expanded_path_for(file))
        found << dir if !found.includes?(dir) && go_main_package?(file)
      end
      found
    end
  end

  # The package clause is the first code in a Go file: skip the BOM, line
  # comments and `/* */` spans above it, however long the license header
  # runs, within the first `GO_PACKAGE_PROBE_BYTES`. Scrubbed: the cut can
  # split a character, and PCRE refuses invalid UTF-8.
  private def go_main_package?(file : String) : Bool
    content = CodeLocator.instance.read_source(file) || return false
    head = Noir::TextFile.byte_window(content, 0, GO_PACKAGE_PROBE_BYTES)
    in_block = false
    head.lchop('\uFEFF').each_line do |line|
      if in_block
        close = line.index("*/") || next
        line = line[close + 2..]
        in_block = false
      end
      line = line.lstrip
      while line.starts_with?("/*")
        unless close = line.index("*/", 2)
          in_block = true
          break
        end
        line = line[close + 2..].lstrip
      end
      next if in_block || !line.starts_with?("package")
      clause = line.match(/\Apackage\s+(\w+)/) || next
      return clause[1] == "main"
    end
    false
  rescue IO::Error
    false
  end

  # Normalize before any route keys are built, including the AI and spec folds.
  private def normalize_method(endpoint : Endpoint) : Endpoint
    if endpoint.method.matches?(HTTP_METHOD_TOKEN_RE)
      endpoint.method = endpoint.method.upcase(:ascii)
    else
      @logger.debug_sub "  - Invalid HTTP method #{endpoint.method.inspect} for #{endpoint.url.inspect} (#{endpoint.details.technology || "unknown"})"
      # A space keeps this label distinct from every possible extension method.
      endpoint.method = "UNKNOWN METHOD"
      marks = {"method" => Endpoint::RESOLUTION_UNRESOLVED}
      endpoint.resolution = endpoint.resolution.try(&.merge(marks)) || marks
    end
    endpoint
  end
end
