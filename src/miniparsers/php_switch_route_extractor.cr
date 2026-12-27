require "./php_block_parser"
require "../utils/top_level_split"

module Noir
  # Finds the path switches of a plain PHP front controller. Offsets refer
  # to the original source so callers can attribute routes and handler calls.
  class PhpSwitchRouteExtractor
    record Route, labels : Array(Tuple(String, Int32)), body : Range(Int32, Int32)
    record RouteSwitch, span : Range(Int32, Int32), routes : Array(Route)

    URI_SOURCE_RE = /\A\$_SERVER\s*\[\s*(['"])(?:REQUEST_URI|PATH_INFO)\1\s*\]\z/
    LOCAL_RE      = /\A\$(\w+)\z/
    ASSIGN_RE     = /(?<![\w$>])\$(\w+)\s*=(?![=>])/
    WRAPPER_RE    = /\A\\?(parse_url|strtok|rtrim|trim|urldecode|strtolower)\s*\(/
    CASE_LABEL_RE = /\A(['"])(\/[^'"$]*)\1\z/
    EXPRESSIONS   = TopLevelSplit::Rules.new

    getter lexer : PhpLexer
    getter code : String

    getter parser : PhpBlockParser
    @chars : Array(Char)

    def initialize(content : String)
      @parser = PhpBlockParser.new(content)
      @lexer = @parser.lexer
      @code = @lexer.without_comments(keep_docblocks: false)
      @chars = @code.chars
    end

    def route_switches : Array(RouteSwitch)
      found = [] of RouteSwitch
      assignments = @lexer.masked.join.scan(ASSIGN_RE)
      bindings = Hash(Int32, Hash(String, Int32)).new { |scopes, key| scopes[key] = {} of String => Int32 }
      index = 0

      @parser.each_node do |node|
        next unless node.kind.switch? && (head = node.head)
        while (assignment = assignments[index]?) && assignment.begin(0) < node.start
          pos = assignment.begin(0)
          scope = @parser.path(pos).reverse_each.find(&.code_unit?).try(&.start) || -1
          locals = bindings[scope]
          rhs = assignment.end(0)
          depth = uri_depth(source(rhs...@lexer.expression_end(rhs)), locals)
          # Keep direct sources and a single local-to-local hop.
          if depth && depth <= 1
            locals[assignment[1]] = depth
          else
            locals.delete(assignment[1])
          end
          index += 1
        end

        scope = node.parent
        while scope && !scope.code_unit?
          scope = scope.parent
        end
        next unless uri_depth(source(head), bindings[scope.try(&.start) || -1])

        routes = paths_in(node)
        found << RouteSwitch.new(node.start...node.stop, routes) unless routes.empty?
      end
      found
    end

    private def uri_depth(expression : String, locals : Hash(String, Int32)) : Int32?
      # A fallback after ?? leaves the request path as the primary source.
      expr = expression.strip
      expr = TopLevelSplit.split(expr, "??", EXPRESSIONS).first?.to_s if expr.includes?("??")
      return 0 if URI_SOURCE_RE.matches?(expr)
      if local = LOCAL_RE.match(expr)
        return locals[local[1]]?.try(&.+(1))
      end

      return unless call = WRAPPER_RE.match(expr)
      open = call.end(0) - 1
      lexer = PhpLexer.new(expr, php_mode: true)
      return unless lexer.matching_delimiter(open) == expr.size - 1

      args = TopLevelSplit.split(expr[(open + 1)...-1], ',', EXPRESSIONS)
      case call[1]
      when "parse_url"
        return unless args.size == 2 && args[1].in?("PHP_URL_PATH", "\\PHP_URL_PATH")
      when "strtok"
        return unless args.size == 2
      when "trim", "rtrim"
        return unless args.size.in?(1, 2)
      else
        return unless args.size == 1
      end
      uri_depth(args[0], locals)
    end

    private def paths_in(node : PhpBlockParser::Node) : Array(Route)
      groups = {} of Range(Int32, Int32) => Array(Tuple(String, Int32))
      continuation = node.body.end...node.body.end
      node.children.reverse_each do |branch|
        next unless branch.kind.case? && (head = branch.head)

        # A case without its own statements starts at the next case's body.
        # A nonempty case keeps executing through later cases until a
        # top-level break, return, or other unconditional transfer.
        if exit_at = branch.case_exit
          continuation = branch.body.begin...exit_at
        elsif !branch.body.empty?
          continuation = branch.body.begin...Math.max(branch.body.end, continuation.end)
        end
        next unless label = CASE_LABEL_RE.match(source(head).strip)

        (groups[continuation] ||= [] of Tuple(String, Int32)) << {label[2], branch.start}
      end
      groups.to_a.reverse.map { |body, labels| Route.new(labels.reverse!, body) }
    end

    # Blank the headers between a case and its fall-through destination.
    # Their expressions are evaluated while choosing a case, so they must
    # not appear as handler statements. Preserve every source offset.
    def handler_code : Array(Char)
      chars = @chars.dup
      @parser.each_node do |node|
        next unless node.kind.case?
        (node.start...node.body.begin).each do |i|
          chars[i] = ' ' unless chars[i].in?('\n', '\r')
        end
      end
      chars
    end

    private def source(span : Range(Int32, Int32)) : String
      String.build { |io| span.each { |i| io << @chars[i] } }
    end
  end
end
