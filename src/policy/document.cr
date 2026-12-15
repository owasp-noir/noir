require "yaml"
require "../cli/inspect"

module Noir::Policy
  class Invalid < ArgumentError
  end

  record Rule, id : String, severity : String, selection : CLI::Inspect::Filters,
    required_url : String?, documentation : String?

  # Walk nodes before converting to a hash so a duplicate field cannot
  # silently replace a requirement. Nothing here reads a scan or exits.
  module Document
    extend self
    private alias Node = YAML::Nodes::Node
    private alias Fields = Hash(String, Node)

    def parse(source : String) : Array(Rule)
      docs = YAML::Nodes.parse_all(source)
      raise Invalid.new("expected one policy document") unless docs.size == 1
      root = mapping(docs.first.nodes.first?, "policy")
      check_keys(root, %w[version rules], "policy")
      version = root["version"]?
      check_tag(version, "int", "policy.version")
      unless version.is_a?(YAML::Nodes::Scalar) && YAML::Schema::Core.parse_scalar(version).as?(Int64) == 1
        raise Invalid.new("unsupported or missing policy.version (expected integer 1)")
      end
      rules = root["rules"]?
      check_tag(rules, "seq", "policy.rules")
      unless rules.is_a?(YAML::Nodes::Sequence) && rules.nodes.present?
        raise Invalid.new("policy.rules must be a nonempty list")
      end
      ids = Set(String).new
      rules.nodes.map_with_index do |node, index|
        rule = parse_rule(node, "rules[#{index}]")
        raise Invalid.new("rules[#{index}].id duplicates #{rule.id}") unless ids.add?(rule.id)
        rule
      end
    rescue ex : YAML::Error
      raise Invalid.new("invalid YAML: #{ex.message}")
    end

    private def parse_rule(node : Node, at : String) : Rule
      fields = mapping(node, at)
      id = string(fields["id"]?, "#{at}.id")
      raise Invalid.new("#{at}.id must use letters, digits, dots, _ or -") unless id.matches?(/\A[a-zA-Z0-9_.-]+\z/)
      at = "rule #{id}"
      check_keys(fields, %w[id severity match require], at)
      severity = choice(fields["severity"]?, "#{at}.severity", %w[error warning])
      selection = selector(fields["match"]?, "#{at}.match")
      required = mapping(fields["require"]?, "#{at}.require")
      check_keys(required, %w[url seen_in], "#{at}.require")
      url = required["url"]?.try { |value| string(value, "#{at}.require.url") }
      documentation = required["seen_in"]?.try { |value| choice(value, "#{at}.require.seen_in", %w[openapi spec]) }
      Rule.new(id, severity, selection, url, documentation)
    end

    private def selector(node : Node?, at : String) : CLI::Inspect::Filters
      fields = mapping(node, at)
      check_keys(fields, %w[method url path tech protocol seen_in], at)
      views = list(fields, "seen_in", at)
      unknown = views - NoirTechs::VIEWS
      raise Invalid.new("#{at}.seen_in has unknown views: #{unknown.join(", ")}") unless unknown.empty?
      CLI::Inspect::Filters.routes(
        methods: list(fields, "method", at),
        url: fields["url"]?.try { |value| string(value, "#{at}.url") },
        path: fields["path"]?.try { |value| string(value, "#{at}.path") },
        techs: list(fields, "tech", at),
        protocols: list(fields, "protocol", at),
        seen_in: views.empty? ? [] of Array(String) : [views],
      )
    end

    private def mapping(node : Node?, at : String) : Fields
      check_tag(node, "map", at)
      unless node.is_a?(YAML::Nodes::Mapping) && node.nodes.present?
        raise Invalid.new("#{at} must be a nonempty mapping")
      end
      fields = Fields.new
      node.each do |key, value|
        name = string(key, "#{at} field name")
        raise Invalid.new("duplicate field #{at}.#{name}") if fields.has_key?(name)
        fields[name] = value
      end
      fields
    end

    private def check_keys(fields : Fields, allowed : Array(String), at : String)
      fields.each_key do |key|
        raise Invalid.new("unknown field #{at}.#{key}") unless allowed.includes?(key)
      end
    end

    # libyaml exposes custom tags but the core schema silently treats
    # their values as ordinary strings. A placeholder such as !env ROUTE
    # would then select nothing and an invalid policy would pass CI.
    private def check_tag(node : Node?, type : String, at : String)
      return unless tag = node.try(&.tag)
      raise Invalid.new("#{at} has unsupported YAML tag #{tag}") unless tag == "tag:yaml.org,2002:#{type}"
    end

    private def string(node : Node?, at : String) : String
      check_tag(node, "str", at)
      value = YAML::Schema::Core.parse_scalar(node) if node.is_a?(YAML::Nodes::Scalar)
      return value if value.is_a?(String) && !value.blank?
      raise Invalid.new("#{at} must be a nonempty string")
    end

    private def choice(node : Node?, at : String, allowed : Array(String)) : String
      value = string(node, at)
      raise Invalid.new("#{at} must be one of #{allowed.join(", ")}") unless allowed.includes?(value)
      value
    end

    private def list(fields : Fields, name : String, at : String) : Array(String)
      return [] of String unless node = fields[name]?
      check_tag(node, "seq", "#{at}.#{name}") if node.is_a?(YAML::Nodes::Sequence)
      items = node.is_a?(YAML::Nodes::Sequence) ? node.nodes : [node]
      raise Invalid.new("#{at}.#{name} cannot be empty") if items.empty?
      items.map do |item|
        value = string(item, "#{at}.#{name}").strip
        raise Invalid.new("#{at}.#{name} expects a YAML list for multiple values") if value.includes?(',')
        # Match the exact keys used by query. Detector aliases are only
        # resolved for scan options, never by the route matcher.
        if name == "tech" && NoirTechs.similar_to_tech(value) != value
          raise Invalid.new("#{at}.tech expects a canonical technology name, got #{value.inspect}. See noir list techs")
        end
        if name == "method" && !value.matches?(HTTP_METHOD_TOKEN_RE)
          raise Invalid.new("#{at}.method expects a method token, got #{value.inspect}")
        end
        value
      end
    end
  end
end
