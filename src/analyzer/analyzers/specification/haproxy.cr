require "../../engines/specification_engine"
require "../../../utils/url_path"

module Analyzer::Specification
  # HAProxy: every path pattern an ACL matches on (`path`, `path_beg`,
  # `path_reg`, `path_dir`, and their older `url*` forms) is a path the proxy routes, whether it is declared
  # as a named `acl` or inline as `{ path_beg /x }`. Rules that use it add
  # context: `use_backend` names the backend, `http-request deny` (and
  # `reject`, `tarpit`, `silent-drop`, legacy `block`) marks it denied. ACLs
  # are scoped to their section. HAProxy rules carry no verb, so every
  # endpoint is `ANY`.
  class Haproxy < SpecificationEngine
    analyzer_for "haproxy"

    SECTION_RE = /^(?:global|defaults|frontend|backend|listen|resolvers|peers|userlist|program|cache|mailers|ring|http-errors)\b/
    FETCH      = /(?:path|url)(?:_beg|_end|_reg|_dir|_sub)?/
    ACL_RE     = /^acl\s+(\S+)\s+(#{FETCH})(,\S+)?(?:\s+(.*))?$/
    # HAProxy needs whitespace before an anonymous ACL's closing `}`, so a
    # regex quantifier (`{1,2}`) inside the pattern does not end it.
    ANON_RE    = /(!?)\s*\{\s*(#{FETCH})(,\S+)?\s+(.*?)\s+\}/
    RULE_RE    = /\s(if|unless)\s+(.+)$/
    BACKEND_RE = /^use_backend\s+(\S+)/
    DENY_RE    = /^(?:http-request\s+(deny|reject|tarpit|silent-drop)|tcp-request\s+\S+\s+(reject)|block)\b/
    COMMENT_RE = /(?:^|\s)#.*$/

    # Match mode by fetch suffix (`path_beg`, `url_beg`); `-m <mode>` overrides it.
    MODES = {"" => "str", "_beg" => "beg", "_end" => "end",
             "_reg" => "reg", "_dir" => "dir", "_sub" => "sub"}
    # Modes whose pattern is a routable path, with the tag each one gets.
    PATH_TYPES = {"str" => "exact", "beg" => "prefix", "reg" => "regex", "dir" => "dir"}

    private record Rec, path : String, path_type : String, line : Int32, tags : Array(Tag), ignore_case : Bool, raw_path : Bool

    def analyze
      each_spec_file_with_details(Noir::LocatorKeys::HAPROXY_SPEC) do |path, details|
        process(read_file_content(path), details)
      end

      @result
    end

    private def process(content : String, details : Details)
      recs = [] of Rec
      acls = {} of String => Array(Int32)

      content.each_line.with_index(1) do |raw, number|
        line = raw.sub(COMMENT_RE, "").strip
        next if line.empty?

        if line.matches?(SECTION_RE)
          acls.clear
        elsif m = ACL_RE.match(line)
          indexes = acls[m[1]] ||= [] of Int32
          raw_path = m[2].starts_with?("path") && m[3]?.nil?
          patterns(m[2], m[4]? || "").each do |pattern, path_type, ignore_case|
            indexes << recs.size
            recs << Rec.new(pattern, path_type, number, [] of Tag, ignore_case, raw_path)
          end
        elsif rule = RULE_RE.match(line)
          tag = rule_tag(line)
          keyword_if = rule[1] == "if"
          condition = rule[2]

          condition.scan(ANON_RE) do |anon|
            positive = keyword_if == anon[1].empty?
            raw_path = anon[2].starts_with?("path") && anon[3]?.nil?
            patterns(anon[2], anon[4]).each do |pattern, path_type, ignore_case|
              recs << Rec.new(pattern, path_type, number, positive && tag ? [tag] : [] of Tag, ignore_case, raw_path)
            end
          end
          next unless tag

          condition.gsub(ANON_RE, " ").split.each do |token|
            negated = token.starts_with?('!')
            next unless indexes = acls[token.lchop('!')]?
            next unless keyword_if != negated
            indexes.each { |i| recs[i].tags << tag unless recs[i].tags.includes?(tag) }
          end
        end
      end

      recs.each do |rec|
        endpoint = Endpoint.new(rec.path, "ANY", details_at(details, rec.line))
        endpoint.kind = "regex" if rec.path_type == "regex" && Noir::URLPath.regex_route?(rec.path)
        endpoint.add_tag(Tag.new("haproxy-path-type", rec.path_type, "haproxy_analyzer"))
        if rec.ignore_case && rec.path_type.in?("exact", "prefix")
          endpoint.add_tag(Tag.new("haproxy-ignore-case", rec.path_type, "haproxy_analyzer", endpoint.details.code_paths.first?.try(&.path), rec.line))
        end
        if rec.raw_path && rec.path_type.in?("exact", "prefix")
          mode = rec.ignore_case ? "#{rec.path_type}-i" : rec.path_type
          endpoint.add_tag(Tag.new("haproxy-raw-path", "#{mode} #{rec.path}", "haproxy_analyzer", endpoint.details.code_paths.first?.try(&.path), rec.line))
        end
        # `add_tag` keeps one tag per name: an ACL behind two `use_backend`
        # rules names both backends in one tag.
        rec.tags.group_by(&.name).each do |name, group|
          endpoint.add_tag(Tag.new(name, group.map(&.description).uniq!.join(", "), "haproxy_analyzer"))
        end
        @result << endpoint
      end
    end

    private def rule_tag(line : String) : Tag?
      if m = BACKEND_RE.match(line)
        Tag.new("haproxy-backend", m[1], "haproxy_analyzer")
      elsif m = DENY_RE.match(line)
        Tag.new("haproxy-action", m[1]? || m[2]? || "block", "haproxy_analyzer")
      end
    end

    # Keep each literal pattern's case flag with its match type.
    private def patterns(fetch : String, args : String) : Array({String, String, Bool})
      mode = MODES[fetch.lchop("path").lchop("url")]
      ignore_case = false
      values = [] of String
      tokens = args.split
      i = 0
      while i < tokens.size
        token = tokens[i]
        if token == "-m"
          mode = tokens[i + 1]? || mode
          i += 2
        elsif token == "-i"
          ignore_case = true if values.empty?
          i += 1
        elsif token.in?("-f", "-u") # take a file / an ACL id; `-M` is a bare flag
          i += 2
        elsif token.starts_with?('-')
          i += 1
        else
          values << token
          i += 1
        end
      end

      return [] of {String, String, Bool} unless path_type = PATH_TYPES[mode]?
      values.compact_map do |value|
        value = value.strip('"').strip('\'')
        value = Noir::URLPath.strip_regex_anchors(value) if mode == "reg"
        {value, path_type, ignore_case} if value.starts_with?('/')
      end
    end
  end
end
