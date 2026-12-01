require "../../engines/specification_engine"
require "../../../utils/top_level_split"
require "set"

module Analyzer::Specification
  class Traefik < SpecificationEngine
    analyzer_for "traefik"

    METHOD_ANY = "ANY"
    MATCHER_RE = /([A-Za-z]+)\s*\(((?:\s*+(?:`[^`]*+`|'[^']*+'|"[^"]*+")\s*+,?)*+)\s*\)/

    def analyze
      # Shared across every file so one route defined in two providers
      # (a TOML and a YAML dynamic-config pair) is emitted once.
      seen = Hash({String, String}, Int32).new

      each_spec_file_with_details(Noir::LocatorKeys::TRAEFIK_SPEC) do |path, details|
        content = read_file_content(path)
        if path.ends_with?(".toml")
          process_toml(content, details, seen)
        else
          process_yaml(content, details, seen)
        end
      end

      @result
    end

    private def process_yaml(content : String, details : Details, seen : Hash({String, String}, Int32))
      parse_all_yaml_template(content).each do |data|
        extract_dynamic_config_rules(data).each { |rule| parse_rule(rule, details, seen) }
        extract_compose_label_rules(data).each { |rule| parse_rule(rule, details, seen) }
        extract_ingress_route_rules(data).each { |rule| parse_rule(rule, details, seen) }
      end
    rescue e
      logger.debug "Failed to parse Traefik YAML document: #{e}"
    end

    private def process_toml(content : String, details : Details, seen : Hash({String, String}, Int32))
      current_section = ""

      content.each_line do |line|
        stripped = line.strip
        next if stripped.empty? || stripped.starts_with?('#')

        if section = stripped.match(/^\[(.+)\]$/)
          current_section = section[1]
          next
        end

        next unless current_section.starts_with?("http.routers.")

        if rule_match = stripped.match(/^rule\s*=\s*["'](.*)["']\s*$/)
          parse_rule(unescape_toml_string(rule_match[1]), details, seen)
        end
      end
    end

    private def extract_dynamic_config_rules(data : YAML::Any) : Array(String)
      rules = [] of String
      return rules unless root = data.as_h?

      http = root[YAML::Any.new("http")]?
      return rules unless http_h = http.try(&.as_h?)
      routers = http_h[YAML::Any.new("routers")]?
      return rules unless routers_h = routers.try(&.as_h?)

      routers_h.each_value do |router_any|
        next unless router = router_any.as_h?
        rule = router[YAML::Any.new("rule")]?.try(&.to_s)
        rules << rule if rule
      end

      rules
    end

    private def extract_compose_label_rules(data : YAML::Any) : Array(String)
      rules = [] of String
      return rules unless root = data.as_h?
      services = root[YAML::Any.new("services")]?
      return rules unless services_h = services.try(&.as_h?)

      services_h.each_value do |service_any|
        next unless service = service_any.as_h?
        # Swarm mode reads only `deploy.labels`.
        deploy_labels = service[YAML::Any.new("deploy")]?.try(&.as_h?).try(&.[YAML::Any.new("labels")]?)
        [service[YAML::Any.new("labels")]?, deploy_labels].each { |labels| collect_label_rules(labels, rules) if labels }
      end

      rules
    end

    private def collect_label_rules(labels : YAML::Any, rules : Array(String))
      if labels_h = labels.as_h?
        labels_h.each do |k, v|
          key = k.to_s
          next unless traefik_rule_label?(key)
          rules << v.to_s
        end
      elsif labels_a = labels.as_a?
        labels_a.each do |entry|
          value = entry.to_s
          next unless match = value.match(/^(traefik\.http\.routers\.[^.]+\.rule)\s*=\s*(.+)$/)
          key = match[1]
          next unless traefik_rule_label?(key)
          rules << strip_quotes(match[2].strip)
        end
      end
    end

    private def extract_ingress_route_rules(data : YAML::Any) : Array(String)
      rules = [] of String
      return rules unless root = data.as_h?

      kind = root[YAML::Any.new("kind")]?.try(&.to_s) || ""
      return rules unless kind == "IngressRoute"

      spec = root[YAML::Any.new("spec")]?
      return rules unless spec_h = spec.try(&.as_h?)
      routes = spec_h[YAML::Any.new("routes")]?
      return rules unless routes_a = routes.try(&.as_a?)

      routes_a.each do |route_any|
        next unless route = route_any.as_h?
        match = route[YAML::Any.new("match")]?.try(&.to_s)
        rules << match if match
      end

      rules
    end

    private def traefik_rule_label?(key : String) : Bool
      key.starts_with?("traefik.http.routers.") && key.ends_with?(".rule")
    end

    private def parse_rule(rule : String, details : Details, seen : Hash({String, String}, Int32))
      alternatives = split_top_level(rule, "||")
      alternatives.each do |alt|
        methods = [] of String
        paths = [] of String
        regex_paths = Set(String).new
        literal_prefix = false

        scan_matchers(alt) do |name, args|
          case name.downcase
          when "path"
            args.each { |arg| paths << Noir::URLPath.normalize(arg.strip) }
          when "pathprefix"
            args.each do |arg|
              literal_prefix = arg.starts_with?('/') && !arg.matches?(/[{}*?#]/)
              paths << Noir::URLPath.normalize(arg.strip)
            end
          when "pathregexp"
            args.each do |arg|
              path = Noir::URLPath.normalize(Noir::URLPath.strip_regex_anchors(arg).strip)
              paths << path
              regex_paths << path if Noir::URLPath.regex_route?(arg.strip)
            end
          when "method"
            args.each { |arg| methods << arg.upcase }
          end
        end

        # A second path/method matcher or a nested alternative changes the
        # scope of the prefix. Only mark a literal prefix that bounds the
        # whole branch, since the query uses it to cover other paths.
        prefix_tag = if literal_prefix && paths.size == 1 && methods.size <= 1 && !alt.includes?('!') && !alt.includes?("||")
                       location = details.code_paths.first?
                       Tag.new("traefik-path-type", "prefix", "traefik_analyzer", location.try(&.path), location.try(&.line))
                     end
        paths = ["/"] of String if paths.empty?
        # A rule with no `Method()` matcher matches every verb. `GET` claimed
        # the route answered one verb and hid the rest; `ANY` is the label the
        # rest of this analyzer group already uses for an unfiltered route.
        methods = [METHOD_ANY] of String if methods.empty?

        paths.each do |path|
          methods.each do |method|
            key = {method, path}
            if index = seen[key]?
              @result[index].add_tag(prefix_tag) if prefix_tag
              next
            end
            seen[key] = @result.size
            endpoint = Endpoint.new(path, method, [] of Param, details)
            endpoint.kind = "regex" if regex_paths.includes?(path)
            endpoint.add_tag(prefix_tag) if prefix_tag
            @result << endpoint
          end
        end
      end
    end

    private def scan_matchers(expression : String, & : String, Array(String) ->)
      # The argument list is read as quoted strings, so a `)` inside one
      # (`PathRegexp(`^/(v1|v2)/`)`) does not end the matcher.
      expression.scan(MATCHER_RE) do |match|
        next unless match.size >= 3
        name = match[1]
        args = extract_quoted_values(match[2])
        yield name, args unless args.empty?
      end
    end

    private def extract_quoted_values(input : String) : Array(String)
      values = [] of String
      input.scan(/`([^`]*)`|'([^']*)'|"([^"]*)"/) do |m|
        next unless m.size >= 4
        value = if !m[1].empty?
                  m[1]
                elsif !m[2].empty?
                  m[2]
                else
                  m[3]
                end
        values << value unless value.empty?
      end
      values
    end

    # Traefik router rules: `Host(`a.com`) && (PathPrefix(`/x`) ||
    # PathPrefix(`/y`))`. `quotes: ""` is load-bearing — matcher arguments are
    # written with backticks, single quotes and double quotes interchangeably
    # and routinely contain unbalanced ones (`Path(`/it's`)`, a regexp with a
    # lone quote), so any quote handling at all would swallow the rest of the
    # rule and lose every alternative after it. Only `()` nests; `[]`/`{}`
    # appear inside `HostRegexp` character classes and repetition counts, where
    # counting them would be actively wrong. No escape handling: the replaced
    # loop had none, and a `\` in a matcher regexp is a regexp escape, not a
    # string escape.
    SPLIT_RULES = Noir::TopLevelSplit::Rules.new(
      nest: Noir::TopLevelSplit::Nest::Paren,
      quotes: "",
      escape: Noir::TopLevelSplit::Escape::None,
      strip: true,
      empties: Noir::TopLevelSplit::Empties::DropAll,
      per_kind: false,
      clamp: true,
    )

    private def split_top_level(input : String, delimiter : String) : Array(String)
      Noir::TopLevelSplit.split(input, delimiter, SPLIT_RULES)
    end

    private def strip_quotes(value : String) : String
      return value[1...-1] if value.starts_with?('"') && value.ends_with?('"') && value.size >= 2
      return value[1...-1] if value.starts_with?('\'') && value.ends_with?('\'') && value.size >= 2
      value
    end

    private def unescape_toml_string(value : String) : String
      value.gsub("\\\"", "\"").gsub("\\\\", "\\")
    end
  end
end
