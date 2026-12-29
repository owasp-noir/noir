require "../ext/tree_sitter/tree_sitter"

# A WebFlux route predicate is a tree, not a list of calls: the two
# branches of GET("/a").or(POST("/b")) must never exchange paths.
class Noir::JavaRouterPredicates
  private alias TS = Noir::TreeSitter
  private alias Node = LibTreeSitter::TSNode

  # Keep constraints until an enclosing and() supplies a path and verb.
  # A negated predicate can filter a positive branch, never create a route.
  private record Exclusion, verb : String?, path : String?
  private record Branch, verb : String? = nil, path : String? = nil,
    excluded : Array(Exclusion)? = nil, offset : Int32? = nil, opaque : Bool = false
  record Target, verb : String, path : String?, offset : Int32

  MAX_DEPTH    = 32
  MAX_BRANCHES = 64
  VERBS        = {"GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "TRACE"}

  def initialize(@root : Node, @source : String, @resolve : Proc(String, String?))
    @spring_router = @source.includes?("RouterFunction") || @source.includes?("RequestPredicates") ||
                     @source.includes?("org.springframework.web.reactive.function.server")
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

  private def parse(node : Node, depth : Int32) : Array(Branch)
    return [] of Branch if depth > MAX_DEPTH
    if TS.node_type?(node, "parenthesized_expression")
      inner = TS.first_named_arg(node) || return [] of Branch
      return parse(inner, depth + 1)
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
        left = parse(receiver, depth + 1)
        right = parse(first, depth + 1)
        return intersect(left, right) if method == "and"
        return [] of Branch if left.size + right.size > MAX_BRANCHES
        return left + right
      when "negate"
        inner = parse(receiver, depth + 1)
        if !inner.empty? && inner.all? { |b| (b.verb || b.path) && !b.opaque && !b.excluded }
          return [Branch.new(excluded: inner.map { |b| Exclusion.new(b.verb, b.path) })]
        end
        return [Branch.new(opaque: true)]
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
      methods
    when "path", .in?(VERBS)
      return [] of Branch unless first
      path = @resolve.call(TS.node_text(first, @source)) || return [] of Branch
      verb = method == "path" ? nil : method
      [Branch.new(verb: verb, path: path, offset: LibTreeSitter.ts_node_start_byte(name).to_i)]
    when "accept", "contentType", "headers", "queryParam", "param", "pathExtension", "all"
      [Branch.new]
    else
      [Branch.new(opaque: true)]
    end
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
