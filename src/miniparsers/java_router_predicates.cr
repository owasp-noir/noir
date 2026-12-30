require "./java_loop_binding_ts"
require "../ext/tree_sitter/tree_sitter"
require "../utils/url_path"

# A WebFlux route predicate is a tree, not a list of calls: the two
# branches of GET("/a").or(POST("/b")) must never exchange paths.
class Noir::JavaRouterPredicates
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode

  # Keep constraints until an enclosing and() supplies a path and verb.
  # A negated predicate can filter a positive branch, never create a route.
  private record Exclusion, verb : String?, path : String?
  record Branch, verb : String? = nil, path : String? = nil,
    excluded : Array(Exclusion)? = nil, offset : Int32? = nil, opaque : Bool = false, conditional : Bool = false do
    # A nested predicate consumes a prefix. Negation tests the remaining
    # path without consuming it, so defer exclusions until the leaf route.
    def mount(method : String, endpoint : String) : Tuple(String, String)?
      return if verb && method != "ANY" && method != verb
      effective = verb || method
      composed = (prefix = path) ? Noir::URLPath.join_rooted(prefix, endpoint) : endpoint
      if excluded.try &.any? { |e| (!e.verb || e.verb == effective) && (!e.path || e.path == composed) }
        return
      end
      {effective, composed}
    end
  end

  record Target, verb : String, path : String?, offset : Int32

  MAX_DEPTH    = 32
  MAX_BRANCHES = 64
  VERBS        = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE"}

  def initialize(@root : Node, @source : String, @resolve : Proc(String, String?))
    @spring_router = @source.includes?("RouterFunction") || @source.includes?("RequestPredicates") ||
                     @source.includes?("org.springframework.web.reactive.function.server")
  end

  property router_arguments : Hash(String, String)?
  property router_tables : Hash(String, Array(String))?

  def table_values(position : Int32, expression : String) : (Noir::JavaLoopBinding::Iteration | Symbol)?
    if tables = @router_tables
      Noir::JavaLoopBinding.parameter_values(@root, @source, position, expression, tables)
    end
  end

  setter lookup : Proc(Node, Bool, Array(Branch)?)? = nil

  # The same named predicate can be used as a route test and a nest
  # prefix. Store both interpretations, without retaining its syntax tree.
  def summary(node : Node, nested : Bool) : Array(Branch)
    return parse(node, 0, nested) unless TS.node_type?(node, "lambda_expression")
    if (params = TS.field(node, "parameters")) && (body = TS.field(node, "body"))
      receiver = TS.node_text(params, @source).strip.lchop('(').rchop(')').strip
      if receiver.matches?(/\A[\w$]+\z/) && (tests = comparisons(body, receiver, 0))
        # A lambda's default nest tests the full path without consuming it.
        return tests unless nested && tests.any?(&.path)
      end
    end
    [Branch.new(opaque: true)]
  end

  private def comparisons(node : Node, receiver : String, depth : Int32) : Array(Branch)?
    return if depth > MAX_DEPTH
    if TS.node_type?(node, "binary_expression") && (op = TS.field(node, "operator")) && TS.node_text(op, @source) == "&&"
      left = TS.field(node, "left") || return
      right = TS.field(node, "right") || return
      a = comparisons(left, receiver, depth + 1) || return
      b = comparisons(right, receiver, depth + 1) || return
      return intersect(a, b)
    end
    text = TS.node_text(node, @source)
    match = text.match(/\A([\w$]+)\s*\.\s*(method|path)\s*\(\s*\)\s*(?:==\s*(.+)|\.\s*equals\s*\(\s*(.+)\s*\))\z/) || return
    return unless match[1] == receiver
    if match[2] == "method"
      verb = (match[3]? || match[4]).strip.lchop("HttpMethod.")
      return [Branch.new(verb: verb)] if VERBS.includes?(verb)
    elsif (expr = match[4]?) && (path = @resolve.call(expr)) && path.starts_with?('/')
      return [Branch.new(path: path)]
    end
    nil
  end

  def resolve_path(text : String) : String?
    @resolve.call(text)
  end

  def named?(open : Int32, index : UInt32) : Bool
    lookup = @lookup || return false
    args = LibTreeSitter.ts_node_named_descendant_for_byte_range(@root, open.to_u32, (open + 1).to_u32)
    return false unless TS.node_type?(args, "argument_list") && LibTreeSitter.ts_node_named_child_count(args) > index
    !!lookup.call(LibTreeSitter.ts_node_named_child(args, index), false)
  end

  # The scanner has the byte offset of the opening parenthesis. Look up
  # just this argument list in the existing parse, ignoring declarations
  # and route-looking strings. No syntax node escapes the file's parse.
  def targets(open : Int32, builder_verb : String?, builder_path : String?) : Array(Target)
    args = LibTreeSitter.ts_node_named_descendant_for_byte_range(@root, open.to_u32, (open + 1).to_u32)
    return [] of Target unless TS.node_type?(args, "argument_list") && TS.named_arg_count(args) >= 2
    predicate = TS.first_named_arg(args) || return [] of Target
    if builder_path
      # GET("/x", predicate, handler)
      predicate = LibTreeSitter.ts_node_named_child(args, 1_u32)
    end
    branches = parse(predicate, 0)
    if builder_verb
      branches = intersect(branches, [Branch.new(builder_verb, builder_path, offset: open)])
    end
    branches.compact_map do |branch|
      next unless offset = branch.offset
      # A plain path() is not evidence of Spring outside a router file.
      next if branch.verb.nil? && (!@spring_router || branch.excluded || branch.opaque)
      next if !branch.path && (branch.opaque || !branch.verb)
      Target.new(branch.verb || "ANY", branch.path, offset)
    end.uniq! { |target| {target.verb, target.path} }
  end

  # Unlike route(), nest() applies the right side of and() to the
  # request remaining after the left side has consumed its prefix.
  def prefixes(open : Int32) : Array(Branch)?
    args = LibTreeSitter.ts_node_named_descendant_for_byte_range(@root, open.to_u32, (open + 1).to_u32)
    return unless TS.node_type?(args, "argument_list") && TS.named_arg_count(args) == 2
    predicate = TS.first_named_arg(args) || return
    choices = parse(predicate, 0, nested: true)
    # An impossible conjunction has no routes. An entirely dynamic
    # prefix stays unresolved, but cannot erase a known OR alternative.
    return choices if choices.empty?
    choices.reject! { |b| b.opaque && !b.path }
    return if choices.empty?
    choices.uniq! { |b| {b.verb, b.path, b.excluded} }
  end

  def self.nest(left : Array(Branch), right : Array(Branch)) : Array(Branch)
    result = [] of Branch
    left.each do |a|
      right.each do |b|
        next if a.verb && b.verb && a.verb != b.verb
        return [] of Branch if result.size >= MAX_BRANCHES
        path = a.path || b.path
        if (prefix = a.path) && (suffix = b.path)
          path = Noir::URLPath.join_rooted(prefix, suffix)
        end
        excluded = b.excluded
        if (base = a.path) && excluded
          excluded = excluded.map { |e| Exclusion.new(e.verb, e.path.try { |p| Noir::URLPath.join_rooted(base, p) }) }
        end
        if prior = a.excluded
          excluded = excluded ? prior | excluded : prior
        end
        result << Branch.new(a.verb || b.verb, path, excluded, opaque: a.opaque || b.opaque, conditional: a.conditional || b.conditional)
      end
    end
    result
  end

  # OR tries its right side only when the left prefix did not match.
  # Only a definite literal prefix can prove another branch unreachable.
  private def shadows?(left : Branch, right : Branch) : Bool
    return false if left.conditional || left.opaque || left.excluded || (left.verb && left.verb != right.verb)
    prefix = left.path || return false
    suffix = right.path || return false
    return false if prefix.matches?(/[{}*?]/)
    prefix = prefix.lchop('/')
    suffix = suffix.lchop('/')
    suffix == prefix || suffix.starts_with?("#{prefix.rchop('/')}/")
  end

  private def parse(node : Node, depth : Int32, nested = false) : Array(Branch)
    return [] of Branch if depth > MAX_DEPTH
    if TS.node_type?(node, "parenthesized_expression")
      inner = TS.first_named_arg(node) || return [] of Branch
      return parse(inner, depth + 1, nested)
    end
    if (lookup = @lookup) && (branches = lookup.call(node, nested))
      offset = LibTreeSitter.ts_node_start_byte(node).to_i
      return branches.map(&.copy_with(offset: offset))
    end
    return [Branch.new(opaque: true)] unless TS.node_type?(node, "method_invocation")
    name = TS.field(node, "name") || return [] of Branch
    args = TS.field(node, "arguments") || return [] of Branch
    first = TS.first_named_arg(args)
    receiver = TS.field(node, "object")
    method = TS.node_text(name, @source)
    if receiver
      case method
      when "and", "or"
        return [] of Branch unless first
        left = parse(receiver, depth + 1, nested)
        right = parse(first, depth + 1, nested)
        return combine(method, left, right, nested)
      when "negate"
        return negate(parse(receiver, depth + 1))
      end
      return [Branch.new(opaque: true)] unless TS.node_text(receiver, @source).rpartition('.')[2] == "RequestPredicates"
    end

    case method
    when "method", "methods"
      methods = [] of Branch
      TS.each_named_arg(args) do |arg|
        qualifier, _, value = TS.node_text(arg, @source).rpartition('.')
        verb = value.strip
        next unless VERBS.includes?(verb)
        next unless qualifier.empty? || qualifier.strip.rpartition('.')[2] == "HttpMethod"
        return [] of Branch if methods.size >= MAX_BRANCHES
        methods << Branch.new(verb: verb, offset: LibTreeSitter.ts_node_start_byte(name).to_i)
      end
      return [Branch.new(opaque: true)] if nested && methods.empty?
      methods
    when "path", .in?(VERBS)
      return [] of Branch unless first
      path = @resolve.call(TS.node_text(first, @source))
      return nested ? [Branch.new(opaque: true)] : [] of Branch unless path
      verb = method == "path" ? nil : method
      [Branch.new(verb: verb, path: path, offset: LibTreeSitter.ts_node_start_byte(name).to_i)]
    when "accept", "contentType", "headers", "queryParam", "param", "pathExtension", "all"
      [Branch.new(conditional: nested && method != "all")]
    else
      [Branch.new(opaque: true)]
    end
  end

  # Share the same path and verb constraints with user-defined factories.
  def combine(method : String, left : Array(Branch), right : Array(Branch), nested : Bool) : Array(Branch)
    if method == "and"
      return nested ? Noir::JavaRouterPredicates.nest(left, right) : intersect(left, right)
    end
    right = right.reject { |b| left.any? { |a| shadows?(a, b) } } if nested
    return [] of Branch if left.size + right.size > MAX_BRANCHES
    left + right
  end

  def negate(inner : Array(Branch)) : Array(Branch)
    if !inner.empty? && inner.all? { |b| (b.verb || b.path) && !b.opaque && !b.excluded }
      return [Branch.new(excluded: inner.map { |b| Exclusion.new(b.verb, b.path) })]
    end
    [Branch.new(opaque: true)]
  end

  # Both predicates test the same request path. Keep the more specific
  # operand for a literal prefix with a trailing catch-all.
  private def common_path(left : String, right : String) : String?
    return left if left.lchop('/') == right.lchop('/')
    return right if covers?(left, right)
    left if covers?(right, left)
  end

  private def covers?(pattern : String, path : String) : Bool
    return false unless pattern.ends_with?("/**")
    prefix = pattern.rchop("/**").lchop('/')
    return true if prefix.empty?
    candidate = path.lchop('/')
    candidate == prefix || candidate.starts_with?("#{prefix}/")
  end

  private def intersect(left : Array(Branch), right : Array(Branch)) : Array(Branch)
    result = [] of Branch
    left.each do |a|
      right.each do |b|
        next if a.verb && b.verb && a.verb != b.verb
        path = a.path || b.path
        if (left_path = a.path) && (right_path = b.path)
          path = common_path(left_path, right_path) || next
        end
        verb = a.verb || b.verb
        excluded = a.excluded || b.excluded
        if (x = a.excluded) && (y = b.excluded)
          excluded = x | y
        end
        next if excluded.try &.any? { |e| (!e.verb || e.verb == verb) && (!e.path || e.path == path) }
        return [] of Branch if result.size >= MAX_BRANCHES
        result << Branch.new(verb, path, excluded, a.offset || b.offset, a.opaque || b.opaque)
      end
    end
    result
  end
end
