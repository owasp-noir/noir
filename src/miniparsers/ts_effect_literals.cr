module Noir::TSContractExtractor
  # Generated contracts can contain tens of thousands of straight-line
  # additions. Avoid building a syntax tree only if the *entire* file is a
  # sequence of independent groups and string constants. A single unknown
  # token invalidates the result, including any groups already read.
  private class EffectLiterals
    # Common metadata, schema and middleware links can occur at the very
    # end of a long group. Prefer the AST up front in those files. This
    # hint can only disable the shortcut, never authorize a match.
    COMPLEX_LINK = /\.(?:add[A-Z]|set[A-Z]|annotate|middleware|pipe)/

    @offset = 0
    @line = 1
    @newline = false
    @routes = [] of Route
    @constants = {} of String => String
    @declared = Set(String).new

    def initialize(@source : String)
    end

    def read : Array(Route)?
      return if @source.matches?(COMPLEX_LINK)
      space
      if take("import")
        return unless take("{")
        loop do
          return unless name.in?("HttpApiGroup", "HttpApiEndpoint", "HttpApi", "HttpApiSchema")
          break unless take(",")
        end
        return unless take("}") && take("from") && EffectBindings::ROOTS.includes?(quoted) && boundary?
      end
      until @offset == @source.bytesize
        keyword = name
        keyword = name if keyword == "export"
        return unless keyword == "const"
        key = name || return
        return if key.in?("HttpApiGroup", "HttpApiEndpoint") || !@declared.add?(key)
        return unless take("=")
        if value = quoted
          @constants[key] = value
        else
          return unless group?
        end
        return unless boundary?
      end
      @routes
    end

    private def group?
      return false unless take("HttpApiGroup") && take(".") && take("make") && take("(") && quoted && take(")")
      start = @routes.size
      while take(".")
        if take("add")
          return false unless take("(")
          loop do
            return false unless endpoint?
            break unless take(",")
          end
          return false unless take(")")
        elsif take("prefix")
          return false unless take("(")
          prefix = quoted || return false
          return false unless take(")")
          (start...@routes.size).each do |i|
            route = @routes[i]
            route.path = URLPath.join(prefix, route.path)
          end
        else
          return false
        end
      end
      true
    end

    private def endpoint?
      return false unless take("HttpApiEndpoint") && take(".")
      line = @line
      verb = name || return false
      method = EFFECT_VERBS[verb]? || return false
      return false unless take("(") && quoted && take(",")
      path = quoted || template || return false
      return false unless take(")")
      @routes << Route.new(method, path, line)
      true
    end

    # Accept one leading reference to a previously declared literal.
    # Spaces inside the template are data, so do not skip them as tokens.
    private def template
      return unless @source.byte_at?(@offset) == '`'.ord
      @offset += 1
      base = ""
      if matches?("${")
        @offset += 2
        key = name || return
        base = @constants[key]? || return
        return unless @source.byte_at?(@offset) == '}'.ord
        @offset += 1
      end
      suffix = literal_body('`'.ord) || return
      return if suffix.includes?("${") || base.bytesize + suffix.bytesize > MAX_EXPANDED_STRING_BYTES
      base + suffix
    end

    private def quoted
      quote = @source.byte_at?(@offset)
      return unless quote == '\''.ord || quote == '"'.ord
      @offset += 1
      literal_body(quote)
    end

    private def literal_body(quote)
      start = @offset
      while byte = @source.byte_at?(@offset)
        return if byte.in?('\\'.ord, '\r'.ord, '\n'.ord)
        @offset += 1
        if byte == quote
          value = @source.byte_slice(start, @offset - start - 1)
          space
          return value
        end
      end
    end

    private def name
      start = @offset
      while byte = @source.byte_at?(@offset)
        break unless byte.chr.ascii_letter? || byte == '_'.ord || (@offset > start && byte.chr.ascii_number?)
        @offset += 1
      end
      return if @offset == start
      value = @source.byte_slice(start, @offset - start)
      space
      value
    end

    private def boundary?
      take(";") || @newline || @offset == @source.bytesize
    end

    private def matches?(token)
      @source.bytesize - @offset >= token.bytesize && @source.to_slice[@offset, token.bytesize] == token.to_slice
    end

    private def take(token)
      return false unless matches?(token)
      @offset += token.bytesize
      space
      true
    end

    private def space
      @newline = false
      while byte = @source.byte_at?(@offset)
        case byte
        when '\n'.ord
          @newline = true
          @line += 1
        when ' '.ord, '\t'.ord, '\r'.ord
        else
          break
        end
        @offset += 1
      end
    end
  end
end
