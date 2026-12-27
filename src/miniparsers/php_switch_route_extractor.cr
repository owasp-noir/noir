require "./php_calls"
require "../utils/char_offsets"
require "../utils/http_symbols"

module Noir
  # Finds the path switches of a plain PHP front controller. Offsets refer
  # to the original source so callers can attribute routes and handler calls.
  class PhpSwitchRouteExtractor
    alias Bindings = Hash(String, Symbol)

    record Route, labels : Array(Tuple(String, Int32)), body : Range(Int32, Int32)
    record RouteSwitch, span : Range(Int32, Int32), routes : Array(Route), bindings : Bindings

    SERVER = /\A\$_SERVER\s*\[\s*(['"])(REQUEST_URI|PATH_INFO|REQUEST_METHOD)\1\s*\]\z/
    ASSIGN = /\$(?<assign>\w+)\s*=(?![=>])|(?i:\bunset)\s*\(\s*\$(?<unset>\w+)\s*\)/

    # No variable names are interpolated into the patterns. Resolve them
    # against the bindings in effect at the comparison instead.
    VARIABLE  = /\$_SERVER\s*\[\s*['"]REQUEST_METHOD['"]\s*\]|\$\w+/.source
    NORMALIZE = /(?i:\\?(?:strtoupper|strtolower|trim))/.source
    OPERAND   = "(?:(?:#{NORMALIZE}\\s*)?\\(\\s*(?:#{VARIABLE})\\s*\\)|(?:#{VARIABLE}))"
    TEST      = Regex.new(<<-PATTERN, Regex::Options::EXTENDED)
      #{ASSIGN.source}
      | (?i:\\bin_array)\\s*\\(
      | (?<left>#{OPERAND})\\s*===?\\s*['"](?<right_verb>[a-zA-Z]+)['"]
      | ['"](?<left_verb>[a-zA-Z]+)['"]\\s*===?\\s*(?<right>#{OPERAND})
      PATTERN
    LEFT  = TEST.name_table.key_for("left")
    RIGHT = TEST.name_table.key_for("right")

    getter lexer : PhpLexer
    getter code : String
    getter offsets : CharOffsets
    getter parser : PhpBlockParser

    @chars : Array(Char)
    @has_method : Bool

    def initialize(content : String)
      @parser = PhpBlockParser.new(content)
      @lexer = @parser.lexer
      @code = @lexer.without_comments(keep_docblocks: false)
      @offsets = CharOffsets.new(@code)
      @chars = @offsets.chars
      @has_method = @code.includes?("REQUEST_METHOD")
    end

    def route_switches : Array(RouteSwitch)
      found = [] of RouteSwitch
      bindings = Hash(Int32, Bindings).new { |scopes, key| scopes[key] = {} of String => Symbol }
      assignment = @offsets.match(ASSIGN, 0)
      handler_end = 0

      @parser.each_node do |node|
        next unless node.kind.switch? && (head = node.head)
        while (match = assignment) && (pos = @offsets.begin(match)) < node.start
          stop = @offsets.end(match)
          assignment = @offsets.match(ASSIGN, stop)
          # Assignments in an earlier handler are not shared setup.
          next unless @lexer.in_code?(pos)
          next if pos < handler_end || member?(pos)
          bind(bindings[scope_at(pos)], match, stop)
        end

        locals = bindings[scope_at(node.start)]
        next unless source_kind(head, locals).in?(:path, :alias, :subject)
        routes = paths_in(node)
        next if routes.empty?
        handler_end = Math.max(handler_end, node.stop)
        found << RouteSwitch.new(node.start...node.stop, routes, locals.dup)
      end
      found
    end

    private def bind(locals : Bindings, match : Regex::MatchData, stop : Int32) : Nil
      if name = match["assign"]?
        kind = source_kind(@parser.assignment_value(stop), locals)
        if kind && kind != :subject
          locals[name] = kind
        else
          locals.delete(name)
        end
      else
        locals.delete(match["unset"])
      end
    end

    private def scope_at(pos : Int32) : Int32
      @parser.code_unit_at(pos).try(&.start) || -1
    end

    private def previous(pos : Int32) : Int32
      pos -= 1
      while pos >= 0 && @chars[pos].whitespace?
        pos -= 1
      end
      pos
    end

    private def member?(pos : Int32) : Bool
      prev = previous(pos)
      return false if prev < 0
      return true if @chars[prev] == '$'
      prev > 0 && ((@chars[prev] == '>' && @chars[prev - 1] == '-') ||
        (@chars[prev] == ':' && @chars[prev - 1] == ':'))
    end

    private def trimmed(span : PhpBlockParser::Span) : PhpBlockParser::Span
      start, stop = span.begin, span.end
      while start < stop && @chars[start].whitespace?
        start += 1
      end
      while stop > start && @chars[stop - 1].whitespace?
        stop -= 1
      end
      start...stop
    end

    # Resolve a complete expression using the original delimiter table.
    # A URI may pass through one alias before it reaches the switch head.
    private def source_kind(span : PhpBlockParser::Span, locals : Bindings, depth = 0) : Symbol?
      return if depth > 16
      expr = trimmed(span)
      return if expr.empty?
      first = expr.begin
      case @chars[first]
      when '('
        if @parser.close_of(first) == expr.end - 1
          return source_kind((first + 1)...(expr.end - 1), locals, depth + 1)
        end
      when '$'
        if name = @parser.simple_variable(expr)
          case locals[name]?
          when :method then return :method
          when :path   then return :alias
          when :alias  then return :subject
          end
          return
        elsif match = SERVER.match(source(expr))
          return match[2] == "REQUEST_METHOD" ? :method : :path
        end
      else
        first += 1 if @chars[first] == '\\'
        if @chars[expr.end - 1] == ')' && (call = @parser.call_at(first...expr.end)) && @parser.function_start(call) == expr.begin
          return wrapped_source(call, locals, depth)
        end
      end
      # A null coalescing fallback is not part of the primary source.
      if source(expr).includes?("??")
        primary = @parser.assignment_value(expr.begin)
        if primary.end < expr.end && source(primary.end...expr.end).lstrip.starts_with?("??")
          return source_kind(primary, locals, depth + 1)
        end
      end
      nil
    end

    private def wrapped_source(call : PhpBlockParser::Call, locals : Bindings, depth : Int32) : Symbol?
      name = call.name.downcase
      case name
      when "parse_url"
        component = call.argument(1, "component") || return
        return unless call.args.size == 2 && source(component).in?("PHP_URL_PATH", "\\PHP_URL_PATH")
        arg = call.argument(0, "url")
      when "strtok"
        return unless call.args.size == 2
        arg = call.argument(0, "string")
      when "trim", "rtrim"
        return unless call.args.size.in?(1, 2)
        arg = call.argument(0, "string")
      when "strtoupper", "strtolower", "urldecode", "rawurldecode"
        return unless call.args.size == 1
        arg = call.argument(0, "string")
      end
      if arg
        kind = source_kind(arg, locals, depth + 1)
        return kind unless kind == :method && name.in?("parse_url", "strtok")
      end
      nil
    end

    # Per-case changes must not escape into the next independent handler.
    # Fall-through bodies already contain the preceding assignments.
    def case_methods(body : String, offset : Int32, shared : Bindings) : Array(String)
      methods = [] of String
      return methods unless @has_method && (body.includes?("==") || body.matches?(/in_array/i))
      # The colon belongs to the handler scope even if a function starts immediately after it.
      scope = scope_at(offset - 1)
      locals = shared
      body.scan(TEST) do |match|
        pos = offset + match.begin(0)
        next if member?(pos) || scope_at(pos) != scope
        if match["left_verb"]? || match["right_verb"]?
          operand = match[LEFT]? ? LEFT : RIGHT
          span = (offset + match.begin(operand))...(offset + match.end(operand))
          next unless @lexer.in_code?(span.begin) && positive?(pos, offset + match.end(0))
          next unless source_kind(span, locals) == :method
          add_method(methods, match["left_verb"]? || match["right_verb"])
        elsif @lexer.in_code?(pos)
          if match["assign"]? || match["unset"]?
            locals = shared.dup if locals.same?(shared)
            bind(locals, match, offset + match.end(0))
          else
            array_methods(methods, pos, locals)
          end
        end
      end
      methods
    end

    private def array_methods(methods : Array(String), pos : Int32, locals : Bindings) : Nil
      call = @parser.calls.bsearch { |candidate| candidate.start >= pos }
      return unless call && call.start == pos && (start = @parser.function_start(call)) && positive?(start, call.stop)
      needle = call.argument(0, "needle")
      return unless needle && source_kind(needle, locals) == :method
      @parser.entries(call.argument(1, "haystack")).each do |entry|
        if literal = @parser.literal(entry.value)
          add_method(methods, literal)
        end
      end
    end

    private def positive?(start : Int32, stop : Int32) : Bool
      pos = previous(start)
      if pos >= 0
        return false if @chars[pos].in?('!', '.', '\\')
        # Don't accept ($method) as a grouping in custom($method).
        if pos == start - 1 || @chars[start] == '('
          return false if @chars[pos].alphanumeric? || @chars[pos] == '_'
        end
      end
      while pos >= 0 && @chars[pos] == '('
        pos = previous(pos)
      end
      return false if pos >= 0 && @chars[pos] == '!'
      while stop < @chars.size && @chars[stop].whitespace?
        stop += 1
      end
      !@chars[stop]?.in?('.', '[')
    end

    private def add_method(methods : Array(String), name : String) : Nil
      verb = name.upcase
      methods << verb if ALLOWED_HTTP_METHODS.includes?(verb) && !methods.includes?(verb)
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
        expr = trimmed(head)
        label = @parser.route_literal(expr)
        next unless label && label.starts_with?('/')
        next if @chars[expr.begin] == '"' && label.matches?(/\$(?:\w|\{)/)

        (groups[continuation] ||= [] of Tuple(String, Int32)) << {label, branch.start}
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
      @offsets.slice(span.begin, span.end)
    end
  end
end
