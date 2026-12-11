require "../ext/tree_sitter/tree_sitter"

module Noir
  # The `rewrites()` and `redirects()` tables of a Next.js config, read off
  # the syntax tree. Only what is certain is returned: a same-file object
  # literal exported in place, through a binding or through one plugin call,
  # a table method that returns one array (or a phase object of arrays), and
  # rules whose `source` and `destination` are plain string literals.
  module NextConfigRoutes
    extend self

    alias TS = Noir::TreeSitter
    alias Node = LibTreeSitter::TSNode

    # `phase` is "afterFiles" for a plain rewrites array and "" for redirects;
    # `base_path` is false for `basePath: false`, `conditional` for `has`/`missing`.
    record Rule, table : String, phase : String, source : String, destination : String,
      base_path : Bool, conditional : Bool, line : Int32

    TABLES   = {"rewrites", "redirects"}
    PHASES   = {"beforeFiles", "afterFiles", "fallback"}
    MAX_HOPS = 4
    # `:name`, with an optional `(constraint)` and `?` / `*` / `+` modifier.
    PARAM_SEGMENT = /\A:([A-Za-z_]\w*)(\((?:[^()\\]|\\.)*\))?([?*+])?\z/
    # A constraint that cannot span a `/` (no negated set, no slash).
    SEGMENT_CONSTRAINT = /\A\((?:\\[dw]|[A-Za-z0-9_|+*?{},-]|\[[^\]\/^\\]*\])*\)\z/
    LITERAL_SEGMENT    = /\A[^:*+?(){}\\\[\]]+\z/
    SAMPLE_VALUE       = "__noir_sample__"

    record Segment, literal : String?, name : String, modifier : String

    def extract(source : String, path : String) : Array(Rule)
      rules = [] of Rule
      TS.parse_js_family(source, path) do |root|
        config = config_object(root, source) || next
        config_tables(config, source).each do |table, fn|
          value = returned_value(fn) || next
          read_table(table, value, source, rules)
        end
      end
      rules
    end

    # The Noir URLs a path-to-regexp `source` serves, each with the names of
    # the params it binds: `/old/:path*` serves `/old` and `/old/{*path}`.
    # Nil for syntax outside the plain `:name` forms.
    def alternatives(pattern : String) : Array({String, Set(String)})?
      segments = parse_segments(pattern) || return
      optional = segments.index(&.modifier.in?("?", "*"))
      return if optional && optional != segments.size - 1
      url = "/" + segments.join("/") { |seg| seg.literal || (seg.modifier.in?("*", "+") ? "{*#{seg.name}}" : "{#{seg.name}}") }
      names = segments.compact_map { |seg| seg.name unless seg.literal }.to_set
      alts = [{url, names}]
      if optional
        bare = url.rpartition('/')[0]
        alts.unshift({bare.empty? ? "/" : bare, names - Set{segments.last.name}})
      end
      alts
    end

    # A request path for `pattern` with the params in `present` filled in; nil
    # when it binds a param the source does not supply, or is external.
    def sample_path(pattern : String, present : Set(String)) : String?
      segments = parse_segments(pattern) || return
      parts = [] of String
      segments.each do |seg|
        if literal = seg.literal
          parts << literal
        elsif present.includes?(seg.name)
          parts << SAMPLE_VALUE
        elsif !seg.modifier.in?("?", "*")
          return
        end
      end
      "/" + parts.join("/")
    end

    private def parse_segments(pattern : String) : Array(Segment)?
      return unless pattern.starts_with?('/')
      return [] of Segment if pattern == "/"
      pattern[1..].split('/').map do |part|
        if part.matches?(LITERAL_SEGMENT)
          Segment.new(part, "", "")
        elsif (m = part.match(PARAM_SEGMENT)) && (!m[2]? || m[2].matches?(SEGMENT_CONSTRAINT))
          Segment.new(nil, m[1], m[3]? || "")
        else
          return
        end
      end
    end

    private def config_object(root : Node, source : String) : Node?
      exported = [] of Node
      each_assignment(root, source) { |left, right| exported << right if left == "module.exports" }
      TS.each_named_arg(root) do |statement|
        # `export default <expression>`: the only export with a `value`.
        TS.field(statement, "value").try { |value| exported << value } if TS.node_type(statement) == "export_statement"
      end
      resolve_object(root, exported[0], source, 0, false) if exported.size == 1
    end

    private def resolve_object(root : Node, node : Node, source : String, hops : Int32, wrapped : Bool) : Node?
      return if hops > MAX_HOPS
      node = TS.unwrap_expression(node)
      case TS.node_type(node)
      when "object"
        node
      when "identifier"
        value = binding(root, TS.node_text(node, source), source) || return
        resolve_object(root, value, source, hops + 1, wrapped)
      when "call_expression"
        return if wrapped
        first = TS.field(node, "arguments").try { |arguments| TS.first_named_arg(arguments) } || return
        resolve_object(root, first, source, hops + 1, true)
      end
    end

    # The value of the single top-level declaration of `name`; nil when it is
    # declared twice, or it or a member of it is assigned at the top level.
    private def binding(root : Node, name : String, source : String) : Node?
      each_assignment(root, source) { |left| return if left == name || left.starts_with?("#{name}.") || left.starts_with?("#{name}[") }
      values = [] of Node
      TS.each_named_arg(root) do |statement|
        next unless TS.node_type(statement).in?("lexical_declaration", "variable_declaration")
        TS.each_named_arg(statement) do |declarator|
          next unless TS.node_type(declarator) == "variable_declarator"
          next unless TS.field(declarator, "name").try { |id| TS.node_text(id, source) == name }
          values << (TS.field(declarator, "value") || return)
        end
      end
      values.first if values.size == 1
    end

    # Top-level `left = right` statements: the left side's text and the right node.
    private def each_assignment(root : Node, source : String, &)
      TS.each_named_arg(root) do |statement|
        next unless TS.node_type(statement) == "expression_statement"
        assignment = TS.first_named_arg(statement) || next
        next unless TS.node_type(assignment) == "assignment_expression"
        left = TS.field(assignment, "left") || next
        right = TS.field(assignment, "right") || next
        yield TS.node_text(left, source).gsub(/\s+/, ""), right
      end
    end

    private def config_tables(config : Node, source : String) : Hash(String, Node)
      members = object_members(config, source) || return({} of String => Node)
      members.transform_values { |value| TS.unwrap_expression(value) }.select do |name, value|
        TABLES.includes?(name) && TS.node_type(value).in?("method_definition", "arrow_function", "function_expression", "function")
      end
    end

    # Key => value of an object literal's members. A spread or computed key
    # may set any key before it, so it drops those; under `strict` it makes
    # the whole object unresolved.
    private def object_members(object : Node, source : String, strict : Bool = false) : Hash(String, Node)?
      members = {} of String => Node
      TS.each_named_arg(object) do |member|
        type = TS.node_type(member)
        key = TS.field(member, "key") || TS.field(member, "name")
        if type == "spread_element" || key.try { |node| TS.node_type(node) == "computed_property_name" }
          return if strict
          members.clear
        elsif type == "shorthand_property_identifier"
          members[TS.node_text(member, source)] = member
        elsif key
          name = TS.node_type(key) == "string" ? TS.decode_string_literal(key, source) : TS.node_text(key, source)
          members[name] = (TS.field(member, "value") if type == "pair") || member
        end
      end
      members
    end

    # What a function returns when its body is that one `return` (or an
    # expression-bodied arrow); nil for any other body.
    private def returned_value(fn : Node) : Node?
      body = TS.field(fn, "body") || return
      return body unless TS.node_type(body) == "statement_block"
      return unless TS.named_arg_count(body) == 1
      statement = TS.first_named_arg(body) || return
      TS.first_named_arg(statement) if TS.node_type(statement) == "return_statement"
    end

    # Read in Next.js's order (it applies the first match), stopping at the
    # first element that is not a readable rule: it may match a later source.
    private def read_table(table : String, value : Node, source : String, rules : Array(Rule))
      value = TS.unwrap_expression(value)
      case TS.node_type(value)
      when "array"
        read_rules(table, table == "rewrites" ? "afterFiles" : "", value, source, rules)
      when "object"
        return unless table == "rewrites"
        members = object_members(value, source, strict: true) || return
        PHASES.each do |phase|
          array = TS.unwrap_expression(members[phase]? || next)
          return unless TS.node_type(array) == "array" && read_rules(table, phase, array, source, rules)
        end
      end
    end

    private def read_rules(table : String, phase : String, array : Node, source : String, rules : Array(Rule)) : Bool
      TS.each_named_arg(array) do |element|
        element = TS.unwrap_expression(element)
        return false unless TS.node_type(element) == "object" && (found = rule(table, phase, element, source))
        rules << found
      end
      true
    end

    private def rule(table : String, phase : String, object : Node, source : String) : Rule?
      fields = object_members(object, source, strict: true) || return
      from = literal(fields["source"]?, source) || return
      to = literal(fields["destination"]?, source) || return
      base_path = fields["basePath"]?.try { |flag| TS.node_type(TS.unwrap_expression(flag)) } || "true"
      return unless base_path.in?("true", "false")
      conditional = fields.has_key?("has") || fields.has_key?("missing")
      Rule.new(table, phase, from, to, base_path == "true", conditional, TS.node_start_row(object) + 1)
    end

    # A string literal, or a template literal with no `${}`.
    private def literal(node : Node?, source : String) : String?
      node = TS.unwrap_expression(node || return)
      case TS.node_type(node)
      when "string"
        text = TS.node_text(node, source)
        text.size > 2 ? TS.decode_string_literal(node, source) : nil
      when "template_string"
        TS.each_named_arg(node) { |child| return unless TS.node_type(child) == "string_fragment" }
        TS.decode_string_literal(node, source)
      end
    end
  end
end
