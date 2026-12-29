module Noir::TSContractExtractor
  # Generated contracts can contain tens of thousands of straight-line
  # additions. Avoid building a syntax tree only if the *entire* file is a
  # sequence of independent groups and string constants. A single unknown
  # token invalidates the result, including any groups already read.
  private class EffectLiterals
    # Unsupported middleware and schema links can occur at the very
    # end of a long group. Prefer the AST up front in those files. This
    # hint can only disable the shortcut, never authorize a match.
    COMPLEX_LINK = /\.(?:middleware|pipe|addError|annotateContext|setPath)/

    @offset = 0
    @line = 1
    @newline = false
    @routes = [] of Route
    @constants = {} of String => String
    @schemas = {} of String => Array(String)
    @declared = Set(String).new

    def initialize(@source : String, @file : EffectFile? = nil)
    end

    def read : Array(Route)?
      return if @source.matches?(COMPLEX_LINK)
      space
      while take("import")
        return unless simple_import?
      end
      until @offset == @source.bytesize
        keyword = name
        exported = keyword == "export"
        keyword = name if exported
        return unless keyword == "const"
        key = name || return
        return if key.in?("HttpApiGroup", "HttpApiEndpoint", "Schema") || !@declared.add?(key)
        @file.try { |file| file.direct << key } if exported
        return unless take("=")
        if value = quoted
          @constants[key] = value
        elsif take("Schema")
          return unless take(".") && take("Struct")
          @schemas[key] = struct_fields(0) || return
        else
          start = @routes.size
          return unless group?
          @file.try { |file| file.roots << {exported ? key : nil, @routes[start..]} }
        end
        return unless boundary?
      end
      @routes
    end

    private def simple_import?
      return false unless take("{")
      if take("Schema")
        return take("}") && take("from") && quoted == "effect" && boundary?
      end
      loop do
        return false unless name.in?("HttpApiGroup", "HttpApiEndpoint", "HttpApi", "HttpApiSchema")
        break unless take(",")
      end
      take("}") && take("from") && EffectBindings::ROOTS.includes?(quoted) && boundary?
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
            route.path = TSContractExtractor.effect_prefix(prefix, route.path)
          end
        elsif take("annotate")
          return false unless annotation?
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
      unless take(".")
        @routes << Route.new(method, path, line)
        return true
      end
      route = EffectRoute.new(method, path, line)
      loop do
        link = name || return false
        if kind = EFFECT_FIELDS[link]?
          return false unless take("(")
          key = name || return false
          if key == "Schema"
            return false unless take(".") && take("Struct")
            fields = struct_fields(0) || return false
          else
            fields = @schemas[key]? || return false
          end
          return false unless take(")")
          route.set_input(kind, fields)
        elsif link == "addSuccess"
          return false unless take("(") && field_value?(0) && take(")")
        elsif link == "annotate"
          return false unless annotation?
        else
          return false
        end
        break unless take(".")
      end
      @routes << route
      true
    end

    private def annotation?
      return false unless take("(") && name
      return false if take(".") && !name
      take(",") && quoted && take(")")
    end

    # Read a complete Schema.Struct argument. Nested types must also
    # match the grammar, but only the outer field names become inputs.
    private def struct_fields(depth : Int32) : Array(String)?
      return unless depth <= MAX_ALIAS_DEPTH && take("(") && take("{")
      fields = [] of String
      unless take("}")
        loop do
          key = quoted || name || return
          return unless take(":") && field_value?(depth + 1)
          fields << key
          break if take("}")
          return unless take(",")
          break if take("}")
        end
      end
      fields if take(")")
    end

    private def field_value?(depth : Int32) : Bool
      return false if depth > MAX_ALIAS_DEPTH
      mod = name || return false
      return true unless take(".")
      prop = name || return false
      return true unless mod == "Schema"
      case prop
      when "Struct"
        !struct_fields(depth).nil?
      when "Array", "optional", "NullOr"
        take("(") && field_value?(depth + 1) && take(")")
      else
        true
      end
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
