require "json"
require "yaml"
require "./service_call"
require "./access"
require "./code_ownership"

struct Endpoint
  include JSON::Serializable
  include YAML::Serializable
  property url, method, params, protocol, kind, details, tags, callees, internal
  property ai_context : AIContext?

  protected def on_to_json(json : JSON::Builder)
    requires = Access.of(self)
    json.field("requires", requires) unless requires.empty?
  end

  protected def on_to_yaml(yaml : YAML::Nodes::Builder)
    requires = Access.of(self)
    unless requires.empty?
      "requires".to_yaml(yaml)
      requires.to_yaml(yaml)
    end
  end

  # Distinguishes request-condition variants in serialized service references.
  @[JSON::Field(ignore_serialize: service_variant.nil?)]
  @[YAML::Field(ignore_serialize: service_variant.nil?)]
  property service_variant : String?

  @[JSON::Field(ignore_serialize: calls.empty?)]
  @[YAML::Field(ignore_serialize: calls.empty?)]
  property calls : Array(ServiceCall) = [] of ServiceCall

  @[JSON::Field(ignore_serialize: called_by.empty?)]
  @[YAML::Field(ignore_serialize: called_by.empty?)]
  property called_by : Array(ServiceEdge) = [] of ServiceEdge

  # Non-HTTP mobile deep-link protocols. These endpoints are app URLs you
  # open (myapp://, intent://, verified https app links) or ContentResolver
  # surfaces you address (content://authority), not HTTP requests you send —
  # so they are excluded from HTTP-shaped output (curl/httpie/powershell,
  # OpenAPI) and from active probing / proxy delivery.
  MOBILE_PROTOCOLS = Set{"mobile-scheme", "android-intent", "universal-link", "android-provider"}

  def mobile? : Bool
    MOBILE_PROTOCOLS.includes?(@protocol)
  end

  # Non-HTTP command-line entry points. A CLI endpoint models the
  # invocation surface of a command-line program: a (sub)command addressed
  # as `cli://<binary>/<subcommand>` whose inputs are flags/options
  # (param_type "flag"), positional arguments ("argument"), and consumed
  # environment variables ("env"). The method is the synthetic verb "CLI".
  # Like mobile endpoints these are not HTTP requests, so they are excluded
  # from HTTP-shaped output (curl/httpie/powershell, OpenAPI, Postman) and
  # from active probing / proxy delivery, and the optimizer keeps their URL
  # verbatim instead of normalizing it as an HTTP path.
  CLI_PROTOCOLS = Set{"cli"}

  def cli? : Bool
    CLI_PROTOCOLS.includes?(@protocol)
  end

  # Realtime / event-driven entry points (SignalR hubs, Socket.IO
  # namespaces, Phoenix channels, Action Cable channels). A realtime
  # endpoint models one callable event/action/message handler on a
  # long-lived socket, addressed as `ws://<hub-or-namespace-or-channel-
  # or-topic>/<event>` (bare `ws://<surface>` when no discrete event is
  # discoverable). The method is the synthetic verb "SEND" — the
  # allow-listed messaging verb the optimizer keeps (matching Spring's
  # `@MessageMapping → SEND`) — and the protocol is "ws", so the existing
  # websocket tagger tags them with no changes. Message/argument fields are
  # params (param_type "json").
  #
  # Keyed on the `ws://` / `wss://` URL scheme rather than the protocol so
  # AsyncAPI's bare-channel `ws` endpoints and HAR's normalized
  # `https://…` + `protocol=ws` handshakes (both real, resolvable HTTP
  # surfaces) stay HTTP-shaped, while these abstract source-analyzed
  # surfaces — which can't be exercised as plain HTTP requests — are kept
  # out of HTTP-shaped output and preserved verbatim by the optimizer.
  def realtime? : Bool
    @url.starts_with?("ws://") || @url.starts_with?("wss://")
  end

  # Model Context Protocol entry points: what an MCP server offers a client.
  # One endpoint per tool, resource or prompt, addressed as
  # `mcp://<server>/tools/<name>`, `mcp://<server>/resources/<name>` or
  # `mcp://<server>/prompts/<name>`. The method is the synthetic verb "MCP".
  # Tool and prompt arguments are params of type "json" (they travel as the
  # JSON-RPC `arguments` object); the variables of a resource URI template
  # are params of type "path", and the template itself is `metadata["uri"]`.
  # A client reaches these over JSON-RPC, not as HTTP requests, so they are
  # handled like CLI endpoints: kept out of HTTP-shaped output and probing,
  # with the URL kept verbatim by the optimizer.
  MCP_PROTOCOLS = Set{"mcp"}

  def mcp? : Bool
    MCP_PROTOCOLS.includes?(@protocol)
  end

  # Source-declared consumers address a broker destination. Imported
  # AsyncAPI operations retain their existing address and rendering.
  def message_consumer? : Bool
    @kind == "message-consumer" && @method == "SUBSCRIBE"
  end

  # True for endpoints whose URL is not an HTTP path and must be preserved
  # verbatim — mobile deep links, CLI commands, MCP tools, WebSocket
  # events, message consumers and Dubbo RPC methods. The optimizer skips
  # URL normalization and HTTP-specific output builders skip these entries.
  def non_http? : Bool
    mobile? || cli? || mcp? || realtime? || message_consumer? || @protocol == "dubbo"
  end

  # True when the URL is a regular expression rather than a path: a regex
  # location from an infra config (`kind == "regex"`, set by the nginx,
  # Apache, Envoy, ... analyzers) or a verbatim JavaScript RegExp literal
  # (escaped slashes). Reports keep it; OpenAPI, Postman, curl/httpie/
  # powershell and the probes skip it, since nobody can request a pattern.
  def regex_path? : Bool
    @kind == "regex" || @url.includes?("\\/")
  end

  # Free-form metadata for non-HTTP entry points (mobile deep-link
  # schemes, Android intents, universal links: action/category/host/
  # package/...). nil for ordinary endpoints and suppressed from
  # serialization so the JSON/YAML schema is unchanged for them.
  @[JSON::Field(ignore_serialize: metadata.nil?)]
  @[YAML::Field(ignore_serialize: metadata.nil?)]
  property metadata : Hash(String, String)?

  # The function that serves the route, attributed to a definition (see
  # `Handler`). nil when the analyzer cannot resolve it, and omitted from
  # JSON/YAML then so reports without one are unchanged.
  @[JSON::Field(ignore_serialize: handler.nil?)]
  @[YAML::Field(ignore_serialize: handler.nil?)]
  property handler : Handler?

  # How a claim about the endpoint was read, for the claims that were not
  # followed to a definition: claim name => `RESOLUTION_HEURISTIC` (matched
  # by name, shape or proximity) or `RESOLUTION_UNRESOLVED` (the reference
  # was seen but not followed). A resolved claim is not listed, so an
  # endpoint with nothing marked has no map and its JSON/YAML is unchanged.
  # Absence means nothing was marked, not that every claim was verified.
  # Go marks unread path/group prefixes (`prefix`), guessed handler
  # definitions (`handler`) and guarded status based only on matches (`guard`).
  @[JSON::Field(ignore_serialize: !resolution.try(&.present?))]
  @[YAML::Field(ignore_serialize: !resolution.try(&.present?))]
  property resolution : Hash(String, String)?

  # Code owners matched from the repository's CODEOWNERS file (--codeowners),
  # kept distinct per matched repository-relative source path. Omitted when
  # lookup was not requested or ownership is unassigned.
  @[JSON::Field(ignore_serialize: !ownership.try(&.present?))]
  @[YAML::Field(ignore_serialize: !ownership.try(&.present?))]
  property ownership : Array(CodeOwnership)?

  # Defaults from one registration share this object. Distinct calls can
  # have the same template URL, even on the same source line.
  class PrefixTemplate
    getter url : String

    def initialize(@url)
    end
  end

  # Recover this spelling if merging the default loses call-site evidence.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  property prefix_template : PrefixTemplate?

  RESOLUTION_HEURISTIC  = "heuristic"
  RESOLUTION_UNRESOLVED = "unresolved"
  RESOLUTION_VALUES     = [RESOLUTION_HEURISTIC, RESOLUTION_UNRESOLVED]

  # Endpoints are value types, but copies may share their resolution map.
  def mark_resolution(claim : String, how : String = RESOLUTION_UNRESOLVED) : self
    @resolution = (@resolution || {} of String => String).merge({claim => how})
    self
  end

  # Per-endpoint context for AI code reviewers: 1-hop callees from the
  # handler body. Best-effort, intentionally incomplete on dynamic
  # dispatch / middleware / decorators. Populated by analyzers that
  # opt in; empty for the rest.
  @callees : Array(Callee) = [] of Callee

  # Request conditions beyond method + URL that pick one handler among
  # several at the same address (Spring `params=` / `headers=`). The
  # optimizer keeps endpoints whose conditions differ apart instead of
  # unioning their params. Not serialized: the params already carry them.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  property route_conditions : Array(Param) = [] of Param

  def initialize(@url : String, @method : String, params : Array(Param) = [] of Param,
                 details : Details = Details.new, @internal : Bool = false)
    @params = params.map(&.detached_copy)
    @details = details.detached_copy
    @protocol = "http"
    @kind = ""
    @tags = [] of Tag
    @callees = [] of Callee
    @ai_context = nil
    @metadata = nil
  end

  def initialize(@url : String, @method : String, details : Details)
    @params = [] of Param
    @details = details.detached_copy
    @protocol = "http"
    @kind = ""
    @tags = [] of Tag
    @callees = [] of Callee
    @internal = false
    @ai_context = nil
    @metadata = nil
  end

  def details=(details : Details)
    @details = details.detached_copy
  end

  # Dedup by (name, tagger) like push_callee/push_param do for their
  # collections, so re-tagging the same target (e.g. a match in two
  # code_paths) can't surface a duplicate "auth auth" in the text output.
  # A second tag from one tagger keeps the first one's text, and both
  # requirements hold, so the kept tag takes the clauses of both. A tag that
  # records no requirement still stands for a guard nobody read, so it joins
  # with its default reading: otherwise the other tag's clauses would pass
  # for the whole requirement.
  def add_tag(tag : Tag)
    if index = @tags.index { |existing| existing.name == tag.name && existing.tagger == tag.tagger }
      kept = @tags[index]
      if kept.requires || tag.requires
        kept.requires = ((kept.requires || Access.of(kept)) + (tag.requires || Access.of(tag))).uniq
        @tags[index] = kept
      end
      return
    end
    @tags << tag
  end

  # Dedup by (name, request_type) like push_callee/add_tag do for their
  # collections. Aliases such as `body` and `json` share one request bucket,
  # so a handler that reports the same field through both spellings must not
  # emit it twice. A handler that reads the same canonical input twice
  # (`params[:id]` on two lines, a path param re-read in the body) used to
  # surface duplicate params in the raw list and text output.
  # `params_to_hash`/`==` already collapse on name+request_type, so deduping
  # here only trims redundant entries.
  def push_param(param : Param)
    if index = @params.index { |existing| existing.name == param.name && existing.request_type == param.request_type }
      existing = @params[index]
      if existing.logging_only? && !param.logging_only?
        # Copies can share tags with a sibling route.
        existing.tags = existing.tags.reject { |tag| Param.logging_tag?(tag) }
      elsif param.schema.nil? && param.required.nil?
        return
      end
      existing.schema ||= param.schema
      existing.required = param.required if existing.required.nil?
      @params[index] = existing
    else
      @params << param
    end
  end

  # Add a callee, deduping by (name, path) and enforcing the
  # `Callee::MAX_PER_ENDPOINT` cap. Both checks are kept here so
  # individual analyzers can't forget them and let the list balloon.
  def push_callee(callee : Callee)
    return if @callees.size >= Callee::MAX_PER_ENDPOINT
    return if @callees.any? { |c| c.name == callee.name && c.path == callee.path }
    @callees << callee
  end

  def params_to_hash
    # Seed the six canonical buckets so consumers (mermaid, ==, etc.)
    # can read `params_hash["query"]` without a `has_key?` guard.
    # Auto-create any additional bucket on insert so a stray Param with
    # an unconventional `param_type` (e.g. "websocket", framework-
    # specific shapes) doesn't raise KeyError on write.
    params_hash = {} of String => Hash(String, String)
    %w[query json form header cookie path].each do |type|
      params_hash[type] = {} of String => String
    end

    @params.each do |param|
      type = param.request_type
      params_hash[type] = {} of String => String unless params_hash.has_key?(type)
      params_hash[type][param.name] = param.value
    end

    params_hash
  end

  def ==(other : Endpoint) : Bool
    return false unless @url == other.url
    return false unless @method == other.method

    self_params = params_to_hash
    other_params = other.params_to_hash

    # Ensure both hashes have the same set of keys before comparing values
    common_keys = self_params.keys & other_params.keys
    return false unless common_keys.size == self_params.keys.size && common_keys.size == other_params.keys.size

    common_keys.each do |key|
      return false unless self_params[key] == other_params[key]
    end

    true
  end
end

# Shape metadata is optional so inventory from older analyzers and saved
# reports keeps its existing representation.
class ParamSchema
  include JSON::Serializable
  include YAML::Serializable

  alias Scalar = String | Bool | Int64 | Float64

  getter data_type : String
  @[JSON::Field(key: "enum")]
  @[YAML::Field(key: "enum")]
  getter enum_values : Array(Scalar)?
  getter properties : Array(Param)?
  getter items : ParamSchema?
  # Nullable values and optional fields are independent. For a type
  # union, types holds all non-null choices and data_type supplies a
  # stable representative for consumers that generate a single example.
  getter nullable : Bool?
  getter types : Array(String)?

  def initialize(@data_type : String, *, @enum_values : Array(Scalar)? = nil,
                 @properties : Array(Param)? = nil, @items : ParamSchema? = nil,
                 @nullable : Bool? = nil, @types : Array(String)? = nil)
  end

  def detached_copy : ParamSchema
    ParamSchema.new(@data_type, enum_values: @enum_values.try(&.dup),
      properties: @properties.try(&.map(&.detached_copy)), items: @items.try(&.detached_copy),
      nullable: @nullable, types: @types.try(&.dup))
  end
end

struct Param
  include JSON::Serializable
  include YAML::Serializable
  getter name, value
  property param_type, tags

  # param_type can be "query", "json", "form", "header", "cookie"

  # Name and value are scrubbed to valid UTF-8: a percent-decoded `%FF` or a
  # Latin-1 `r%E9sum%E9` from captured traffic (HAR, Burp, mitmproxy, Postman,
  # .http) is not, and the YAML emitter traps on it while every JSON-shaped
  # output emits the raw byte. Assigned in declaration order, which is the
  # key order of the serialized param.
  def initialize(name : String, value : String, param_type : String)
    @name = Param.scrub(name)
    @value = Param.scrub(value)
    @param_type = param_type
    @tags = [] of Tag
  end

  property schema : ParamSchema? = nil
  property required : Bool? = nil

  def name=(name : String)
    @name = Param.scrub(name)
  end

  def value=(value : String)
    @value = Param.scrub(value)
  end

  # `valid_encoding?` first: almost every value is already valid, and
  # `scrub` walks it char by char to find that out.
  def self.scrub(s : String) : String
    s.valid_encoding? ? s : s.scrub
  end

  def ==(other : Param) : Bool
    @name == other.name && @value == other.value && @param_type == other.param_type
  end

  # Request-body param types that share the `json` bucket. Fourteen analyzers
  # (NestJS, Next.js, Rocket, tRPC, Servant, Play, Scotty, Wisp, Cowboy, Elli,
  # plumber, Nuxt, Nitro, …) spell a body field `body` rather than `json`, but
  # every HTTP-shaped consumer dispatches on the six canonical types — the
  # curl / httpie / PowerShell / mermaid builders take a request body from
  # `json` + `form`, the OAS and Postman builders map anything else to a query
  # parameter, and the probe deliverers post `json` or `form`. So `body`
  # params were invisible in every HTTP-shaped output: 98 of them across the
  # fixture tree, giving `curl -i -X 'POST' '/submit'` with no `--data-raw` at
  # all and POST body fields emitted as `in: query` in the OpenAPI document.
  BODY_TYPE_ALIASES = {"body" => "json"}

  # The canonical bucket this param belongs to. Consumers dispatch on this
  # rather than on `param_type`, which stays exactly what the analyzer
  # recorded so the JSON/YAML inventory is unchanged.
  def request_type : String
    BODY_TYPE_ALIASES[@param_type]? || @param_type
  end

  # Dedup by (name, tagger) like push_callee/push_param do for their
  # collections, so re-tagging the same target (e.g. a match in two
  # code_paths) can't surface a duplicate "auth auth" in the text output.
  def add_tag(tag : Tag)
    return if @tags.any? { |existing| existing.name == tag.name && existing.tagger == tag.tagger }
    @tags << tag
  end

  # Preserve these reads in the source inventory. Only contract
  # exporters omit them, and only while no other source uses the field.
  def self.logging_tag?(tag : Tag) : Bool
    tag.name == "logging-only" && tag.tagger == "python_fastapi"
  end

  def logging_only? : Bool
    @tags.any? { |tag| Param.logging_tag?(tag) }
  end

  def detached_copy : Param
    copy = Param.new(@name, @value, @param_type)
    @tags.each { |tag| copy.add_tag(tag) }
    copy.schema = @schema.try(&.detached_copy)
    copy.required = @required
    copy
  end
end

# The source of one contribution to a route. A nil project is unscoped;
# "." means the project owns the scan root.
struct Origin
  include JSON::Serializable
  include YAML::Serializable

  getter technology : String
  getter kind : String
  getter project : String?
  getter platform : String?
  getter variant : String?
  getter application : String?

  def initialize(@technology : String, @kind : String, @project : String? = nil,
                 @platform : String? = nil, @variant : String? = nil, @application : String? = nil)
  end

  def_equals_and_hash @technology, @kind, @project, @platform, @variant, @application
end

struct Details
  include JSON::Serializable
  include YAML::Serializable
  property code_paths : Array(PathInfo) = [] of PathInfo
  property status_code : Int32?
  property technology : String?

  # Every technology that produced this endpoint, sorted, deduplicated.
  #
  # The optimizer collapses endpoints on `(method, url, scope)`, and the
  # winning duplicate keeps `technology` while the loser's is discarded —
  # `code_paths` records that a second file also declared the route, but
  # nothing records which analyzer read that file. Scanning casdoor whole
  # therefore attributed 9 endpoints to `oas2` when its swagger document
  # alone yields 235: the fact was destroyed at the merge, in proportion to
  # how well the sources agreed. This list keeps it. `technology` is
  # unchanged (still the winner) and is always a member of this list.
  #
  # Serialized only when two or more technologies contributed. A single
  # entry would repeat `technology` on every endpoint of every report, so
  # legacy list stays compact. Consumers of reports that predate `origins`
  # can read `technologies` and fall back to `[technology]`.
  @[JSON::Field(ignore_serialize: technologies.size < 2)]
  @[YAML::Field(ignore_serialize: technologies.size < 2)]
  property technologies : Array(String) = [] of String

  # The project (nearest build manifest: `pyproject.toml`, `package.json`,
  # `go.mod`, ...) the endpoint's first code path belongs to, relative to the
  # scan base. It tells apart the same route served by two apps of a
  # monorepo, which the optimizer already keeps as two endpoints.
  #
  # Empty when there is no project to name: no manifest above the source,
  # the manifest sits at the scan base itself (a single-project scan), or the
  # endpoint is a declaration (spec, collection). Serialized only when
  # non-empty for compatibility. `origins` also records root projects,
  # declaration scopes and every contribution to a merged row.
  @[JSON::Field(ignore_serialize: project.empty?)]
  @[YAML::Field(ignore_serialize: project.empty?)]
  property project : String = ""

  @[JSON::Field(ignore_serialize: origins.empty?)]
  @[YAML::Field(ignore_serialize: origins.empty?)]
  property origins : Array(Origin) = [] of Origin

  def contributing_technologies : Array(String)
    (@origins.map(&.technology) + @technologies + [@technology || ""]).reject(&.empty?).uniq!
  end

  # AI-only means "ai" is the sole recorded analyzer technology, across
  # origins and both legacy technology fields. An endpoint folded into a
  # static result has a static contribution even if it also has AI evidence.
  def ai_only? : Bool
    contributing_technologies == ["ai"]
  end

  def primary_origin : Origin?
    @origins.find { |origin| origin.technology == @technology } || @origins.first?
  end

  def origin_identity : {String, String?, String?, String?}
    origin = primary_origin
    {origin.try(&.project) || @project, origin.try(&.platform), origin.try(&.application), origin.try(&.variant)}
  end

  def origin_projects : Array(String)
    projects = @origins.compact_map(&.project).uniq!
    projects.empty? && !@project.empty? ? [@project] : projects
  end

  # New details types can be added in the future.

  def initialize(code_path : PathInfo? = nil)
    @code_paths << code_path if code_path
  end

  def add_path(code_path : PathInfo)
    @code_paths << code_path
  end

  # Every `Endpoint#details=` goes through here, and the optimizer's dedup
  # calls it once per merged duplicate, so it copies in bulk: `technologies`
  # in one sort instead of re-sorting after every `add_technology`. The
  # result is what those calls produced — empty names dropped, duplicates
  # collapsed, sorted — whatever state the source list was left in.
  def detached_copy : Details
    copy = Details.new
    copy.code_paths = @code_paths.dup
    if status_code = @status_code
      copy.status_code = status_code
    end
    if technology = @technology
      copy.technology = technology
    end
    copy.technologies = @technologies.reject(&.empty?).uniq!.sort!
    copy.project = @project
    copy.origins = @origins.dup
    copy
  end

  # Record a contributing technology. Idempotent; keeps the list sorted so
  # the emitted order does not depend on which duplicate the optimizer saw
  # first.
  def add_technology(technology : String?) : Nil
    return if technology.nil? || technology.empty?
    return if @technologies.includes?(technology)
    @technologies << technology
    @technologies.sort!
  end

  def ==(other : Details) : Bool
    return false if @status_code != other.status_code
    return false if @technology != other.technology
    return false if @project != other.project
    return false if @code_paths.size != other.code_paths.size
    return false unless @code_paths.all? { |path| other.code_paths.any? { |other_path| path == other_path } }
    true
  end
end

# Source and registration position of one step in a framework's middleware chain.
record RouteMiddleware, source : String, file : String, origin : Symbol = :route,
  handler_position : Bool = false, receiver : String = "", prefix : String? = nil, verb : String = "use",
  line : Int32? = nil, scope_proven : Bool = false

# A declaration contributing to a handler's authorization. For a composed
# annotation the location is the definition of the effective annotation and
# composed_from identifies the annotation applied to the handler or type.
record RouteAnnotation, name : String, argument : String?, file : String, line : Int32,
  origin : Symbol, level : Int32 = 0, composed_from : String? = nil, uncertain : Bool = false

struct PathInfo
  include JSON::Serializable
  include YAML::Serializable
  property path, line

  # File-local byte offset used when resolving inputs before optimization.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  property registration_offset : Int32?

  # Ordered, scan-only evidence attached to this registration. An empty
  # array means the analyzer read the declaration; nil leaves it to the tagger.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  property route_evidence : (Array(RouteMiddleware) | Array(RouteAnnotation))?

  def route_middleware : Array(RouteMiddleware)?
    @route_evidence.as?(Array(RouteMiddleware))
  end

  def route_middleware=(chain : Array(RouteMiddleware)?)
    @route_evidence = chain
  end

  def route_annotations : Array(RouteAnnotation)?
    @route_evidence.as?(Array(RouteAnnotation))
  end

  # The registration arguments were read, but a caller or mount can
  # supply additional middleware the analyzer could not place.
  @[JSON::Field(ignore: true)]
  @[YAML::Field(ignore: true)]
  property? middleware_scope_unresolved = false

  def initialize(@path : String)
    @line = nil
  end

  # Line numbers here are 1-based, so `0` is not a line — it is how a handful
  # of analyzers spelled "this endpoint came from that file, but there is no
  # line to point at" (HAR / mitmproxy captures have no source line at all;
  # akka's nested route DSL had none to hand). `nil` is the representation the
  # rest of the codebase already uses for that, and every consumer branches on
  # it: the plain and HTML reports printed a meaningless `(line 0)`, and SARIF
  # emitted `region.startLine: 0`, which the format forbids — startLine must
  # be a positive integer, so the report failed validation.
  #
  # Normalized here rather than at the three call sites so a future analyzer
  # can't reintroduce it.
  def initialize(@path : String, line : Int32?)
    @line = line && line > 0 ? line : nil
  end

  def ==(other : PathInfo) : Bool
    @path == other.path && @line == other.line
  end
end

struct Tag
  include JSON::Serializable
  include YAML::Serializable
  property name : String
  property description : String
  property tagger : String
  @[JSON::Field(emit_null: false)]
  @[YAML::Field(emit_null: false)]
  property path : String?
  @[JSON::Field(emit_null: false)]
  @[YAML::Field(emit_null: false)]
  property line : Int32?
  # What the guard this tag reports requires; nil when its tagger reads none.
  @[JSON::Field(emit_null: false)]
  @[YAML::Field(emit_null: false)]
  property requires : Array(Access::Clause)?

  def initialize(@name : String, @description : String, @tagger : String, @path : String? = nil, line : Int32? = nil, @requires : Array(Access::Clause)? = nil)
    @line = line && line > 0 ? line : nil
  end

  def guard? : Bool
    return true if name == "auth" || name == "authz"
    return false if name == "anonymous" || name == "denied"
    tagger.downcase.ends_with?("_auth")
  end

  def guard_name : String
    description.starts_with?("Protected by ") ? description.sub(/^Protected by\s+/, "") : name
  end

  # Tagger of an access rule a declaration states for its own route (nginx
  # `auth_basic`, an Ingress `auth-url`, OAS `security`). It names the
  # technology because the rule belongs to one declaration: the optimizer
  # keeps it on a merged route only when every declaration of that
  # technology states one (`Optimizer#merge_declared_access`).
  def self.declared_access_tagger(technology : String) : String
    "#{technology}_access"
  end
end

# A function/method invoked directly from an endpoint's handler body
# (1-hop only). `name` is the textual callee as it appears in source
# (e.g. `User.create`, `raw_sql_query`). `path` and `line` are
# best-effort location metadata: analyzers with definition resolution use
# the callee's definition when reachable; the rest keep the call site.
#
# The list is intentionally incomplete: dynamic dispatch (Rails
# `before_action`, JS middleware, Python decorators) bypasses the body
# walk by design. AI consumers should treat callees as a useful prior,
# not a complete dependency graph.
struct Callee
  include JSON::Serializable
  include YAML::Serializable
  property name, path, line

  # A handler with ten framework calls before its one repository write
  # (Spring's `POST .../pets/{petId}/edit`: validation, model, redirect,
  # then `saveAndFlush`) lost the write at 10, and the write is what an
  # agent asks for.
  MAX_PER_ENDPOINT = 20

  def initialize(@name : String, @path : String? = nil, @line : Int32? = nil)
  end

  def ==(other : Callee) : Bool
    @name == other.name && @path == other.path && @line == other.line
  end
end

# The function that serves a route, as the route names it (`listUsers`,
# `h.Show`, `articles#show`), with its definition site when the analyzer
# could resolve one. `details.code_paths` is where the route is *declared*;
# this is where its body *lives* — the file an agent opens next. Best-effort:
# Go marks a definition picked without following its reference in
# `resolution["handler"]`; inline closures can be named `closure`.
#
# A class, not a struct: `Endpoint` carries it inline otherwise, and every
# byte `Endpoint` grows lands in the spec binary's `__crystal_main` frame
# (one by-value slot per top-level endpoint), which sits at the edge of the
# 8 MB main stack.
class Handler
  include JSON::Serializable
  include YAML::Serializable
  property name, path, line

  record Location, name : String, path : String?, line : Int32?, dispatch_path : String? = nil do
    include JSON::Serializable
    include YAML::Serializable
  end

  # The file of the class the route dispatches to, when that is not `path`:
  # a Rails action defined in a concern or a parent class runs with the
  # routed controller's callback chain.
  @[JSON::Field(emit_null: false)]
  @[YAML::Field(emit_null: false)]
  property dispatch_path : String? = nil

  # Other definitions or routed controllers recorded before registrations
  # collapsed into the same endpoint. Keep the primary handler's fields.
  @[JSON::Field(emit_null: false)]
  @[YAML::Field(emit_null: false)]
  property other_locations : Array(Location)? = nil

  def initialize(@name : String, @path : String? = nil, @line : Int32? = nil)
  end

  def location : Location
    Location.new(@name, @path, @line, @dispatch_path)
  end

  def with_locations_from(other : Handler) : Handler
    primary = location
    alternate = other.location
    return self if alternate == primary && other.other_locations.nil?

    existing = @other_locations || [] of Location
    additions = [alternate]
    other.other_locations.try { |locations| additions.concat(locations) }
    additions.reject! do |candidate|
      candidate == primary || existing.includes?(candidate) ||
        (candidate.path.to_s.empty? && candidate.dispatch_path.to_s.empty?)
    end
    return self if additions.empty?

    # A handler can be shared by multiple endpoints before optimization.
    copy = dup
    copy.other_locations = (existing + additions).uniq!
    copy
  end

  def_equals_and_hash @name, @path, @line
end

struct AIContext
  include JSON::Serializable
  include YAML::Serializable

  MAX_PER_SECTION = 16

  # Empty buckets are omitted from JSON/YAML. An explicit `"guards":[]`
  # reads as "confirmed none", which is wrong after `--ai-context=`
  # clears unrequested buckets — and disagrees with plain/Postman, which
  # already skip empty labels. Absence of the key means "no entries
  # (or not requested)", matching those formats.
  @[JSON::Field(ignore_serialize: guards.empty?)]
  @[YAML::Field(ignore_serialize: guards.empty?)]
  property guards : Array(AIContextEntry) = [] of AIContextEntry

  @[JSON::Field(ignore_serialize: callees.empty?)]
  @[YAML::Field(ignore_serialize: callees.empty?)]
  property callees : Array(AIContextEntry) = [] of AIContextEntry

  @[JSON::Field(ignore_serialize: sources.empty?)]
  @[YAML::Field(ignore_serialize: sources.empty?)]
  property sources : Array(AIContextEntry) = [] of AIContextEntry

  @[JSON::Field(ignore_serialize: sinks.empty?)]
  @[YAML::Field(ignore_serialize: sinks.empty?)]
  property sinks : Array(AIContextEntry) = [] of AIContextEntry

  @[JSON::Field(ignore_serialize: validators.empty?)]
  @[YAML::Field(ignore_serialize: validators.empty?)]
  property validators : Array(AIContextEntry) = [] of AIContextEntry

  @[JSON::Field(ignore_serialize: signals.empty?)]
  @[YAML::Field(ignore_serialize: signals.empty?)]
  property signals : Array(AIContextEntry) = [] of AIContextEntry

  # Entry fields taken from the scanned repo as-is (snippets keep comments
  # and string literals). A consumer that feeds this report to an LLM keys on
  # this to fence them off as untrusted data.
  UNTRUSTED_FIELDS = {"name", "path", "snippet"}

  @[JSON::Field(ignore_serialize: empty?)]
  @[YAML::Field(ignore_serialize: empty?)]
  getter untrusted_fields : Tuple(String, String, String) = UNTRUSTED_FIELDS

  def initialize
  end

  def empty? : Bool
    @guards.empty? &&
      @callees.empty? &&
      @sources.empty? &&
      @sinks.empty? &&
      @validators.empty? &&
      @signals.empty?
  end

  def push_guard(entry : AIContextEntry)
    push_entry(@guards, entry)
  end

  def push_callee(entry : AIContextEntry)
    push_entry(@callees, entry)
  end

  def push_source(entry : AIContextEntry)
    push_entry(@sources, entry)
  end

  def push_sink(entry : AIContextEntry)
    push_entry(@sinks, entry)
  end

  def push_validator(entry : AIContextEntry)
    push_entry(@validators, entry)
  end

  def push_signal(entry : AIContextEntry)
    push_entry(@signals, entry)
  end

  private def push_entry(bucket : Array(AIContextEntry), entry : AIContextEntry)
    return if bucket.any? { |existing| existing == entry }

    if bucket.size >= MAX_PER_SECTION
      lowest_index = 0
      lowest_priority = entry_priority(bucket[0])
      bucket.each_with_index do |existing, index|
        priority = entry_priority(existing)
        next unless priority < lowest_priority

        lowest_index = index
        lowest_priority = priority
      end

      # Keep the original first-arrival behavior for equal-priority
      # entries, but let a late high-value heuristic displace a noisy
      # parameter-derived entry.
      return if entry_priority(entry) <= lowest_priority
      bucket[lowest_index] = entry
      return
    end

    bucket << entry
  end

  # AI context is populated in dependency order: parameter evidence arrives
  # before the derived heuristics that interpret it. Once a bucket is full,
  # preserve the late roll-ups and absence findings instead of letting the
  # order of parameter names decide which security evidence survives.
  private def entry_priority(entry : AIContextEntry) : Int32
    case entry.kind
    when "priority_review"
      1000
    when "ssrf", "open_redirect", "path_traversal", "sensitive_response",
         "object_lookup", "object_write", "unsafe_method", "log_injection"
      950
      # Keep the prerequisite for the outbound/redirect roll-ups available
      # even when that parameter arrives after other high-confidence inputs.
      # The higher-priority derived entries can still displace duplicate
      # redirect_input entries once they are emitted.
    when "redirect_input"
      920
    when "guard_absence", "authz_absence", "rate_limit_absence", "idor_review",
         "foreign_identifier_write"
      900
    when "csrf_exempt", "jwt_unsafe", "cors_open", "credential_input",
         "server_secret_source"
      850
    else
      entry.confidence || 0
    end
  end
end

struct AIContextEntry
  include JSON::Serializable
  include YAML::Serializable

  property kind, name, source, description, path, line, confidence, snippet

  def initialize(@kind : String,
                 @name : String,
                 @source : String? = nil,
                 @description : String? = nil,
                 @path : String? = nil,
                 @line : Int32? = nil,
                 @confidence : Int32? = nil,
                 @snippet : String? = nil)
  end

  def ==(other : AIContextEntry) : Bool
    @kind == other.kind &&
      @name == other.name &&
      @source == other.source &&
      @path == other.path &&
      @line == other.line
  end
end
