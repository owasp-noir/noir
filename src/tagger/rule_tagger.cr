require "yaml"
require "uri/params"
require "../models/tagger"
require "../models/endpoint"
require "../utils/http_symbols"
require "../utils/utils"

# Taggers defined as data: one YAML file per tagger under
# `src/tagger/rules/`, embedded at compile time. A rule joins the same
# registry as the `Noir::TaggerFor` classes (`-T` key, `noir list taggers`,
# run order), so to users there is no difference between the two kinds.
#
# The format is documented in `src/tagger/rules/README.md`. Anything the
# vocabulary below can't express stays a Crystal tagger.
module NoirTagRules
  class RuleError < Exception
  end

  alias Matcher = Proc(Endpoint, Bool)

  record Rule,
    key : String,
    name : String,
    summary : String,
    order : Int32,
    tag_name : String,
    tag_tagger : String,
    tag_description : String,
    matcher : Matcher,
    match_examples : Array(Endpoint),
    no_match_examples : Array(Endpoint),
    source : String

  # One `param:` condition. A param passes when it satisfies every filter
  # that is set; `name` and `name_prefix` together mean "either".
  record ParamFilter,
    names : Set(String)?,
    prefixes : Array(String)?,
    types : Set(String)?,
    values : Array(String)? do
    def match?(param : Param) : Bool
      if t = types
        return false unless t.includes?(param.param_type.downcase)
      end
      if names || prefixes
        n = NoirTagRules.normalize_name(param.name)
        return false unless names.try(&.includes?(n)) || prefixes.try(&.any? { |pre| n.starts_with?(pre) })
      end
      if v = values
        lowered = param.value.downcase
        return false unless v.any? { |s| lowered.includes?(s) }
      end
      true
    end
  end

  RULE_KEYS    = %w[key name summary order tag match examples]
  TAG_KEYS     = %w[name tagger description]
  PARAM_KEYS   = %w[name name_prefix type value_contains min]
  EXAMPLE_KEYS = %w[method url protocol params]
  SEGMENT_SEP  = /[\/\-_.]/

  # `is_admin`, `isAdmin` and `is-admin` are one key.
  def self.normalize_name(name : String) : String
    name.downcase.gsub(/[-_]/, "")
  end

  # Same split as `Tagger#url_parts`: drops `?query` / `#fragment`, strips
  # `http(s)/ws(s)://host` authority so hostnames do not look like path
  # segments, and drops custom `scheme://` prefixes while keeping their path.
  def self.url_parts(url : String) : Array(String)
    Noir::URLPath.tag_path(url).split(/[\/\-_\.]+/, remove_empty: true)
  end

  # Extension of the last path segment, lowercased, without the dot and
  # ignoring any query or fragment (`/a/app.JS?v=2` is `js`). Empty when the
  # segment has none.
  def self.path_extension(url : String) : String
    last = Noir::URLPath.tag_path(url).split("/").last? || ""
    File.extname(last).lstrip('.').downcase
  end

  BUILTIN_SOURCES = {{ run("./rules/embed.cr", __DIR__ + "/rules") }}

  record Descriptor, key : String, name : String, summary : String, order : Int32, source : String
  CATALOG = {{ run("./rules/catalog.cr", __DIR__ + "/rules") }}

  # Only built-ins are shared. User rules can change between scans.
  private SOURCES_BY_NAME = BUILTIN_SOURCES.to_h
  private BY_KEY          = CATALOG.index_by(&.key)
  @@compiled = {} of String => Rule
  @@compile_lock = Mutex.new

  def self.find(key : String) : Rule?
    return unless entry = BY_KEY[key]?
    @@compile_lock.synchronize do
      @@compiled[key] ||= parse(SOURCES_BY_NAME[entry.source], entry.source)
    end
  end

  # The rules named by `--tagger-rules` / `tagger_rules_path`, each entry a
  # rule file or a directory walked for `**/*.{yml,yaml}`. A path that holds
  # no rule, an unreadable file or a key that is already taken raises: a
  # custom tagger that silently never runs is the failure this guards.
  # `taken` is every key already registered; a user rule can't shadow one.
  def self.user_rules(options : Hash(String, YAML::Any), taken : Set(String)) : Array(Rule)
    paths = options["tagger_rules_path"]?.try(&.as_a?).try(&.map(&.to_s).reject(&.empty?)) || [] of String
    load_paths(paths, taken)
  end

  def self.load_paths(paths : Array(String), taken : Set(String)) : Array(Rule)
    taken = taken.dup
    rules = [] of Rule
    paths.each do |path|
      files = if File.directory?(path)
                glob_under(path, "**/*.{yml,yaml}").sort!
              elsif File.file?(path)
                [path]
              else
                raise RuleError.new("--tagger-rules: no such file or directory: #{path}")
              end
      raise RuleError.new("--tagger-rules: no .yml/.yaml rule files under #{path}") if files.empty?

      files.each do |file|
        rule = begin
          parse(File.read(file), file)
        rescue ex : YAML::ParseException | File::Error
          raise RuleError.new("#{file}: #{ex.message}")
        end
        if taken.includes?(rule.key)
          raise RuleError.new("#{file}: key '#{rule.key}' is already used by another tagger")
        end
        taken << rule.key
        rules << rule
      end
    end
    rules
  end

  # The examples a rule gets wrong, described for a person: what the spec
  # fails on for built-in rules and what a scan warns about for user rules.
  def self.example_failures(rule : Rule) : Array(String)
    missed = rule.match_examples.reject { |ep| rule.matcher.call(ep) }.map { |ep| "not tagged: #{describe(ep)}" }
    hit = rule.no_match_examples.select { |ep| rule.matcher.call(ep) }.map { |ep| "tagged but listed under no_match: #{describe(ep)}" }
    missed + hit
  end

  private def self.describe(endpoint : Endpoint) : String
    params = endpoint.params.map { |p| " #{p.param_type}:#{p.name}=#{p.value}" }.join
    "#{endpoint.method} #{endpoint.url} (#{endpoint.protocol})#{params}"
  end

  def self.parse(content : String, source : String) : Rule
    doc = YAML.parse(content).as_h? || raise RuleError.new("#{source}: a rule file must be a mapping")
    h = string_keys(doc, RULE_KEYS, source)

    tag = string_keys(h["tag"]?.try(&.as_h?) || raise(RuleError.new("#{source}: 'tag' must be a mapping")), TAG_KEYS, "#{source} tag")
    key = required_string(h, "key", source)
    raise RuleError.new("#{source}: key '#{key}' must match [a-z0-9_]+") unless key.matches?(/\A[a-z0-9_]+\z/)
    order = h["order"]?.try(&.as_i?) || raise RuleError.new("#{source}: 'order' must be an integer")
    match = h["match"]? || raise RuleError.new("#{source}: 'match' is required")

    examples = h["examples"]?.try { |e| string_keys(e.as_h? || raise(RuleError.new("#{source}: 'examples' must be a mapping")), %w[match no_match], "#{source} examples") }

    Rule.new(
      key: key,
      name: required_string(h, "name", source),
      summary: required_string(h, "summary", source),
      order: order,
      tag_name: tag["name"]?.try { |value| nonblank_string(value, "name", "#{source} tag") } || key,
      tag_tagger: required_string(tag, "tagger", "#{source} tag"),
      tag_description: required_string(tag, "description", "#{source} tag"),
      matcher: compile(match, source),
      match_examples: parse_examples(examples.try(&.["match"]?), source),
      no_match_examples: parse_examples(examples.try(&.["no_match"]?), source),
      source: source,
    )
  end

  # A mapping with several keys means all of them.
  def self.compile(node : YAML::Any, where : String) : Matcher
    h = node.as_h? || raise RuleError.new("#{where}: a condition must be a mapping, got #{node.inspect}")
    raise RuleError.new("#{where}: empty condition") if h.empty?
    matchers = h.map do |k, v|
      compile_key(k.as_s? || raise(RuleError.new("#{where}: condition keys must be strings")), v, where)
    end
    return matchers[0] if matchers.size == 1
    ->(ep : Endpoint) { matchers.all?(&.call(ep)) }
  end

  private def self.compile_key(key : String, value : YAML::Any, where : String) : Matcher
    case key
    when "any", "all"
      list = value.as_a? || raise RuleError.new("#{where}: '#{key}' takes a list of conditions")
      raise RuleError.new("#{where}: '#{key}' is empty") if list.empty?
      subs = list.map { |c| compile(c, where) }
      key == "any" ? ->(ep : Endpoint) { subs.any?(&.call(ep)) } : ->(ep : Endpoint) { subs.all?(&.call(ep)) }
    when "not"
      inner = compile(value, where)
      ->(ep : Endpoint) { !inner.call(ep) }
    when "at_least"
      h = string_keys(value.as_h? || raise(RuleError.new("#{where}: 'at_least' takes { count: N, of: [conditions] }")), %w[count of], "#{where} at_least")
      count = h["count"]?.try(&.as_i?) || raise RuleError.new("#{where}: at_least 'count' must be an integer")
      list = h["of"]?.try(&.as_a?) || raise RuleError.new("#{where}: at_least 'of' takes a list of conditions")
      unless 1 <= count <= list.size
        raise RuleError.new("#{where}: at_least count #{count} must be between 1 and the #{list.size} conditions in 'of'")
      end
      subs = list.map { |c| compile(c, where) }
      ->(ep : Endpoint) do
        matched = 0
        subs.any? { |matcher| matcher.call(ep) && (matched += 1) >= count }
      end
    when "path_segment"
      words = strings(value, key, where).map(&.downcase).to_set
      if bad = words.find(&.matches?(SEGMENT_SEP))
        raise RuleError.new("#{where}: path_segment '#{bad}' contains a separator (/ - _ .) and can never match a single segment")
      end
      ->(ep : Endpoint) { url_parts(ep.url).any? { |part| words.includes?(part) } }
    when "path_extension"
      exts = strings(value, key, where).map(&.downcase.lstrip('.')).to_set
      ->(ep : Endpoint) { exts.includes?(path_extension(ep.url)) }
    when "url_contains"
      needles = strings(value, key, where).map(&.downcase)
      ->(ep : Endpoint) { url = ep.url.downcase; needles.any? { |s| url.includes?(s) } }
    when "query_key"
      names = strings(value, key, where).map(&.downcase).to_set
      ->(ep : Endpoint) { query_key_matches?(ep, names) }
    when "method", "method_not"
      methods = strings(value, key, where).flat_map { |m| m.downcase == "safe" ? SAFE_HTTP_METHODS.to_a : [m.upcase] }.to_set
      negate = key == "method_not"
      ->(ep : Endpoint) { methods.includes?(ep.method.upcase) != negate }
    when "protocol"
      protocols = strings(value, key, where).map(&.downcase).to_set
      ->(ep : Endpoint) { protocols.includes?(ep.protocol.downcase) }
    when "param"
      compile_param(value, where)
    else
      raise RuleError.new("#{where}: unknown condition '#{key}'")
    end
  end

  private def self.query_key_matches?(endpoint : Endpoint, names : Set(String)) : Bool
    return true if endpoint.params.any? { |param| param.param_type == "query" && names.includes?(param.name.downcase) }

    address = endpoint.url.partition('#')[0]
    start = address.index(Noir::URLPath::TAG_QUERY_START)
    return false unless start

    URI::Params.parse(address[(start + 1)..]) do |key, _|
      return true if names.includes?(key.downcase)
    end
    false
  end

  private def self.compile_param(value : YAML::Any, where : String) : Matcher
    h = string_keys(value.as_h? || raise(RuleError.new("#{where}: 'param' takes a mapping")), PARAM_KEYS, "#{where} param")
    raise RuleError.new("#{where}: 'param' needs at least one filter") if h.reject("min").empty?
    min = h["min"]?.try { |m| m.as_i? || raise RuleError.new("#{where}: param 'min' must be an integer") } || 1
    raise RuleError.new("#{where}: param 'min' must be >= 1") if min < 1

    filter = ParamFilter.new(
      names: h["name"]?.try { |v| strings(v, "name", where).map { |s| normalize_name(s) }.to_set },
      prefixes: h["name_prefix"]?.try { |v| strings(v, "name_prefix", where).map { |s| normalize_name(s) } },
      types: h["type"]?.try { |v| strings(v, "type", where).map(&.downcase).to_set },
      values: h["value_contains"]?.try { |v| strings(v, "value_contains", where).map(&.downcase) },
    )
    ->(ep : Endpoint) do
      matched = 0
      ep.params.size >= min && ep.params.any? { |param| filter.match?(param) && (matched += 1) >= min }
    end
  end

  private def self.parse_examples(node : YAML::Any?, source : String) : Array(Endpoint)
    return [] of Endpoint unless node
    list = node.as_a? || raise RuleError.new("#{source}: examples must be lists")
    list.map do |ex|
      h = string_keys(ex.as_h? || raise(RuleError.new("#{source}: an example must be a mapping")), EXAMPLE_KEYS, "#{source} example")
      raw_params = h["params"]?
      params_list = raw_params ? raw_params.as_a? || raise(RuleError.new("#{source}: example 'params' must be a list")) : [] of YAML::Any
      params = params_list.map do |p|
        ph = string_keys(p.as_h? || raise(RuleError.new("#{source}: an example param must be a mapping")), %w[name value type], "#{source} example param")
        Param.new(
          required_string(ph, "name", "#{source} example param"),
          example_value(ph, "value", "#{source} example param"),
          optional_string(ph, "type", "query", "#{source} example param"),
        )
      end
      endpoint = Endpoint.new(
        required_string(h, "url", "#{source} example"),
        optional_string(h, "method", "GET", "#{source} example"),
        params,
      )
      endpoint.protocol = optional_string(h, "protocol", "http", "#{source} example")
      endpoint
    end
  end

  # Re-keys a YAML mapping by string and rejects keys outside `allowed`,
  # so a typo fails the load instead of silently doing nothing.
  private def self.string_keys(h : Hash(YAML::Any, YAML::Any), allowed : Array(String), where : String) : Hash(String, YAML::Any)
    h.each_with_object({} of String => YAML::Any) do |(k, v), acc|
      key = k.as_s? || raise RuleError.new("#{where}: keys must be strings")
      raise RuleError.new("#{where}: unknown key '#{key}' (allowed: #{allowed.join(", ")})") unless allowed.includes?(key)
      acc[key] = v
    end
  end

  private def self.required_string(h : Hash(String, YAML::Any), key : String, where : String) : String
    value = h[key]?.try(&.as_s?)
    raise RuleError.new("#{where}: '#{key}' is required and must be a string") if value.nil? || value.blank?
    value
  end

  private def self.optional_string(h : Hash(String, YAML::Any), key : String, default : String, where : String) : String
    value = h[key]?
    return default unless value
    nonblank_string(value, key, where)
  end

  private def self.nonblank_string(value : YAML::Any, key : String, where : String) : String
    string = value.as_s?
    raise RuleError.new("#{where}: '#{key}' must be a non-empty string") if string.nil? || string.blank?
    string
  end

  private def self.example_value(h : Hash(String, YAML::Any), key : String, where : String) : String
    value = h[key]?
    return "" unless value
    raw = value.raw
    raise RuleError.new("#{where}: '#{key}' must be a scalar") if raw.is_a?(Array) || raw.is_a?(Hash)
    value.to_s
  end

  private def self.strings(value : YAML::Any, key : String, where : String) : Array(String)
    list = if values = value.as_a?
             values.map do |item|
               item.as_s? || raise(RuleError.new("#{where}: '#{key}' takes only strings"))
             end
           elsif string = value.as_s?
             [string]
           else
             raise RuleError.new("#{where}: '#{key}' takes a string or a list of strings")
           end
    raise RuleError.new("#{where}: '#{key}' takes a non-empty list of strings") if list.empty?
    list
  end
end

# The `Tagger` that runs one `NoirTagRules::Rule`. It carries no
# `Noir::TaggerFor` annotation on purpose: `NoirTaggers` registers each rule
# by its own key, not this class.
class RuleTagger < Tagger
  def initialize(options : Hash(String, YAML::Any), @rule : NoirTagRules::Rule)
    super(options)
    @name = @rule.key
  end

  protected def check_endpoint(endpoint : Endpoint)
    return unless @rule.matcher.call(endpoint)
    endpoint.add_tag(Tag.new(@rule.tag_name, @rule.tag_description, @rule.tag_tagger))
  end
end
