require "string_scanner"

module Noir
  # Reads a CodeIgniter route path as what the router matches with it: a PCRE
  # fragment, in which `(:num)` is a macro for a regex. The URL templates and
  # their path params come out of the same parse, so they always agree.
  #
  #   products/([a-z]+)/(\d+)  ->  /products/{p1}/{p2}
  #   (:num)/([a-z]+)/(:num)   ->  /{num}/{p1}/{num2}
  #   list(/\d+)?              ->  /list, /list/{p1}
  #   file\.json               ->  /file.json
  #
  # An outermost group is one param, unless it holds only plain text.
  class CodeIgniterRoutePattern
    record Route, url : String, params : Array(String)

    # `name` is nil for a param the route does not name.
    private record Slot, name : String?
    private alias Token = String | Slot
    # `run` marks regex outside a group; neighbours of that kind are one param.
    private record Piece, tokens : Array(Token), optional : Bool, run : Bool

    MAX_VARIANTS =    8
    MAX_BYTES    = 8192 # web servers refuse longer request lines

    # Without any of this a path is literal text and placeholders.
    SYNTAX_RE     = /[\\()\[\]*+?|^]|\$(?![A-Za-z_])|\{\d+(?:,\d*)?\}/
    SLOT_RE       = /\(:(\w+)\)|\{(\w+)\}/
    QUANTIFIER_RE = /(?:[?*+]|\{\d+(?:,\d*)?\})[?+]?/
    OPTIONAL_RE   = /\A(?:[?*]|\{0+[,}])/
    REPEATED_RE   = /[*+]|\{\d+(?:,\d*)?\}/

    CHAR_TYPE_RE = /\\(?:[dDwWsShHN]|[pP](?:\{\^?\w+\}|[A-Za-z]))/
    CLASS_RE     = /\[\^?\]?(?:\\.|\[:\^?\w+:\]|[^\]\\])*+\]/
    # A whole segment of `.` is any character; elsewhere an unquantified one
    # is nearly always meant as a dot, which the router accepts there.
    ANY_CHAR_RE = /\.(?=[?*+]|\{\d)|(?<![^\/])\.(?![^\/])/
    VARIABLE_RE = /#{CHAR_TYPE_RE}|#{CLASS_RE}|#{ANY_CHAR_RE}/
    # `\$` is an anchor in a double-quoted PHP string and a dollar sign in a
    # single-quoted one, so it is not read. `[.]` is another way to write `\.`.
    LITERAL_RE = /\\([^\w$])|\[\\([^\w$])\]|\[([^\\^])\]|([^\\()\[\]{}?*+|^$.]|\$(?=[A-Za-z_]))/

    # A group of plain text, such as `(admin)` or `(\.html)`.
    PLAIN_GROUP_RE = /\A(?=.*[A-Za-z0-9])[\w\/-]*(?:\\?\.[\w\/-]+)*\z/

    GROUP_RE      = /\((?:\?(?::|([=!])|P?<(\w+)>)|(?![?*]))/
    GROUP_ATOM_RE = /#{CHAR_TYPE_RE}|#{CLASS_RE}|\\[^\w$]|[^()|\\\[^$]/

    # Returns one route per path the pattern serves, or nil when it cannot be
    # read with certainty: alternation outside a group, backreferences,
    # lookbehind, inline flags, unbalanced syntax, or too many optional parts.
    # `named_groups` is false for CodeIgniter 4, which runs `strip_tags` on
    # the path and so breaks any pattern with an angle bracket.
    def self.decode(pattern : String, named_groups : Bool = false) : Array(Route)?
      return if pattern.bytesize > MAX_BYTES
      new(pattern).decode(named_groups)
    end

    # Whether the path uses regex syntax beside its placeholders.
    def self.regex?(pattern : String) : Bool
      pattern.gsub(SLOT_RE, "").matches?(SYNTAX_RE) || pattern.matches?(/\{\d+\}/)
    end

    private def initialize(pattern : String)
      @regex = CodeIgniterRoutePattern.regex?(pattern)
      # The router trims the slashes around a path.
      text = @regex ? pattern.strip('/') : pattern.lchop('/')
      @scanner = StringScanner.new(text)
      @pieces = [] of Piece
    end

    def decode(named_groups : Bool) : Array(Route)?
      return if @regex && @scanner.string.matches?(named_groups ? /#/ : /[#<>]/)
      until @scanner.eos?
        return unless read_atom
      end

      variants = [[] of Token]
      @pieces.each do |piece|
        if piece.optional
          return if variants.size * 2 > MAX_VARIANTS
          variants = variants.flat_map { |variant| [variant, variant + piece.tokens] }
        else
          variants.each(&.concat(piece.tokens))
        end
      end

      routes = variants.map { |tokens| render(tokens) }
      if @regex
        # Request paths reach the router trimmed, so what is left of
        # `list/(\d+)?` without its group never matches.
        routes.reject! do |route|
          route.url == "/" || (variants.size > 1 && (route.url.ends_with?('/') || route.url.includes?("//")))
        end
      end
      routes.uniq!(&.url)
      routes unless routes.empty?
    end

    private def render(tokens : Array(Token)) : Route
      used = Set(String).new
      counts = Hash(String, Int32).new(0)
      unnamed = 0
      url = String.build do |io|
        io << '/'
        tokens.each do |token|
          next io << token if token.is_a?(String)
          base = token.name || "p#{unnamed += 1}"
          name = base
          until used.add?(name)
            counts[base] += 1
            name = "#{base}#{counts[base] + 1}"
          end
          io << '{' << name << '}'
        end
      end
      Route.new(url, used.to_a)
    end

    # Consumes one atom and its quantifier; false when it cannot be decoded.
    private def read_atom : Bool
      if @scanner.scan(SLOT_RE)
        name = @scanner[1]? || @scanner[2]
        return false if @regex && @scanner[2]? && name[0].ascii_number?
        push(Slot.new(name))
      elsif !@regex
        push(@scanner.scan(/[^({]++|./m).to_s)
      elsif @scanner.scan(LITERAL_RE)
        read_literal((1..4).each.compact_map { |i| @scanner[i]? }.first)
      elsif @scanner.scan(VARIABLE_RE)
        push(Slot.new(nil), run: true)
      elsif @scanner.scan(/\./)
        push(".")
      elsif @scanner.scan(/\A\^|\$\z/)
        true
      else
        read_group
      end
    end

    private def read_literal(char : String) : Bool
      # These cannot stand for themselves in a URL template.
      return false if "{}?#\\<>".includes?(char)
      return push(char) unless @scanner.check(REPEATED_RE)
      char != "/" && push(Slot.new(nil), run: true)
    end

    private def push(*tokens : Token, run : Bool = false, optional : Bool = false) : Bool
      if quantifier = @scanner.scan(QUANTIFIER_RE)
        return false if quantifier.matches?(/\A\{0+(?:,0+)?\}/)
        optional ||= !run && quantifier.matches?(OPTIONAL_RE)
      end
      unless run && @pieces.last?.try(&.run)
        @pieces << Piece.new(tokens.to_a.map(&.as(Token)), optional, run)
      end
      true
    end

    private def read_group : Bool
      return false unless @scanner.scan(GROUP_RE)
      lookahead = @scanner[1]?
      name = @scanner[2]?
      alternatives = [] of String
      text = String::Builder.new
      depth = 1
      while depth > 0
        if atom = @scanner.scan(GROUP_RE)
          depth += 1
        elsif atom = @scanner.scan(/[)|]/)
          depth -= 1 if atom == ")"
          if depth == 0 || (depth == 1 && atom == "|")
            alternatives << text.to_s
            text = String::Builder.new
            next
          end
        else
          atom = @scanner.scan(GROUP_ATOM_RE) || (lookahead && @scanner.scan(/[$^]/))
          return false unless atom
        end
        text << atom
      end
      if lookahead
        @scanner.scan(QUANTIFIER_RE)
        return true
      end
      push_group(Slot.new(name), alternatives)
    end

    # A slash that every alternative starts or ends with belongs to the path,
    # not to the param. An empty alternative makes the group optional.
    private def push_group(slot : Slot, alternatives : Array(String)) : Bool
      filled = alternatives.reject(&.empty?)
      return true if filled.empty?
      optional = filled.size < alternatives.size
      return push("/", optional: optional) if filled.all?(&.matches?(/\A\\?\/\z/))

      if filled.size == 1 && filled[0].matches?(PLAIN_GROUP_RE) && !@scanner.check(REPEATED_RE)
        return push(filled[0].delete('\\'), optional: optional)
      end

      leading = filled.all?(&.matches?(/\A\\?\/(?![?*+{])/)) ? "/" : ""
      trailing = filled.all?(&.ends_with?('/')) ? "/" : ""
      push(leading, slot, trailing, optional: optional)
    end
  end
end
