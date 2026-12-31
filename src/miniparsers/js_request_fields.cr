require "../utils/js_literal_scanner"
require "../utils/top_level_split"
require "./js_request_key"

module Noir
  # Collect the reads once in source order. The route extractor emits them in
  # the order expected by each framework. Offsets always refer to UTF-8 bytes.
  struct JSRequestFields
    record Field, name : String, type : String, unresolved : Bool = false
    include Enumerable(Field)

    @fields : Array(Field)?
    @field_set : Set(Field)?

    def each(& : Field ->)
      @fields.try &.each { |field| yield field }
    end

    private def add(field : Field)
      fields = @fields ||= [] of Field
      if fields.size < 8
        return if fields.includes?(field)
      else
        seen = @field_set ||= fields.to_set
        return unless seen.add?(field)
      end
      fields << field
    end

    TYPES           = {"body" => "json", "query" => "query", "headers" => "header", "cookies" => "cookie", "signedCookies" => "cookie", "params" => "path"}
    HONO_READERS    = {"json" => "json", "parseBody" => "form", "formData" => "FormData", "query" => "query", "queries" => "query", "header" => "header", "param" => "path"}
    VALIDATED_TYPES = {"json" => "json", "form" => "form", "query" => "query", "header" => "header", "cookie" => "cookie", "param" => "path"}
    COMMENT_MARKER  = /\/[\/*]/
    LITERAL_MARKER  = /['"`\/]/
    TYPE_ARGS       = /\G\s*<[^()]*?>\s*(?=\()/

    # Only the first parameter of a handler can stand for the request.
    # A call like res.json({query: ...}) is not a parameter list.
    SIGNATURE        = /\A\s*(?:export\s+)?(?:default\s+)?(?:(?:const|let|var)\s+[\w$]+\s*=\s*)?(?:async\b\s*)?(function\b\s*[\w$]*\s*)?\(\s*\{/
    ARROW            = /\G(?:\s*:\s*[^{=;]+)?\s*=>/
    COOKIE           = /\G\s*(?:\?\.\s*)?\(\s*[\w$]+\s*([,)])/
    SIGNED_COOKIE    = /\G\s*(?:\?\.\s*)?\(\s*[\w$]+\s*,\s*(?:[\w$]+(?:\s*\.\s*[\w$]+)*|'[^'\\]*'|"[^"\\]*")\s*([,)])/
    TYPED_ASSIGN     = /\G:[^=;]+=/
    CONTINUATION     = /\G\s*(?:[.\[(]|\?\.)/
    IDENTIFIER       = /(?!\x{2e2f})[\p{L}\p{Nl}_$\x{1885}\x{1886}\x{2118}\x{212e}\x{309b}\x{309c}](?:(?!\x{2e2f})[\p{L}\p{Nl}\p{Mn}\p{Mc}\p{Nd}\p{Pc}$\x{b7}\x{387}\x{1369}-\x{1371}\x{19da}\x{200c}\x{200d}\x{30fb}\x{ff65}])*/
    WHOLE_IDENTIFIER = /\A#{IDENTIFIER}\z/
    BINDING          = /\A\s*(#{IDENTIFIER}|\d+)\s*(?=[:=]|\z)/
    RENAMED          = /\G:\s*(\{|#{IDENTIFIER})/
    REST             = /\A\s*\.\.\.\s*(#{IDENTIFIER})\s*\z/
    OVERWRITE        = /\G(?:\+\+|--|(?:\*\*|>>>?|<<|&&|[-+*\/%&|^])=)/
    @pattern_end = 0
    @aliases : Hash(String, String)?
    @options : Regex::MatchOptions

    def initialize(@source : String)
      @options = @source.valid_encoding? ? Regex::MatchOptions::NO_UTF_CHECK : Regex::MatchOptions::None
      # Both views must use the same offsets, including around non-ASCII
      # comments between a bracket and its literal key.
      @source = JSLiteralScanner.blank_comments(@source) if @source.matches?(COMMENT_MARKER, options: @options)
      literals = @source.matches?(LITERAL_MARKER, options: @options)
      @code = literals ? JSLiteralScanner.blank_literals(@source, preserve_template_expressions: true) : @source
      signature if @code.includes?('{')
      scan_reads
    end

    private def identifier_start?(byte)
      byte.unsafe_chr.ascii_letter? || byte.unsafe_chr.in?('_', '$') || byte >= 128
    end

    private def identifier_byte?(byte)
      byte.unsafe_chr.ascii_alphanumeric? || byte.unsafe_chr.in?('_', '$') || byte >= 128
    end

    private def unicode_space_width(bytes, pos)
      case bytes[pos]?
      when 0xc2
        2 if bytes[pos + 1]? == 0xa0
      when 0xe1
        3 if bytes[pos + 1]? == 0x9a && bytes[pos + 2]? == 0x80
      when 0xe2
        second = bytes[pos + 1]?
        third = bytes[pos + 2]?
        3 if (second == 0x80 && third && ((0x80..0x8a).includes?(third) || third.in?(0xa8, 0xa9, 0xaf))) || (second == 0x81 && third == 0x9f)
      when 0xe3
        3 if bytes[pos + 1]? == 0x80 && bytes[pos + 2]? == 0x80
      when 0xef
        3 if bytes[pos + 1]? == 0xbb && bytes[pos + 2]? == 0xbf
      end || 0
    end

    private def identifier_end(pos)
      bytes = @code.to_slice
      while pos < bytes.size && identifier_byte?(bytes[pos])
        break if bytes[pos] >= 128 && unicode_space_width(bytes, pos) > 0
        pos += 1
      end
      pos
    end

    private def skip_space(pos, source = @code)
      bytes = source.to_slice
      while pos < bytes.size
        if bytes[pos].unsafe_chr.ascii_whitespace?
          pos += 1
        elsif bytes[pos] >= 128 && (width = unicode_space_width(bytes, pos)) > 0
          pos += width
        else
          break
        end
      end
      pos
    end

    # Walk the masked bytes once. Keep names as slices until a declaration
    # or a potential member read needs them, including for non-ASCII input.
    private def scan_reads
      bytes = @code.to_slice
      pos = 0
      # Zero means a read. Positive values encode delete plus its wrapper
      # count, keeping one argument on the ordinary member-read call path.
      deletion = 0
      while pos < bytes.size
        while pos < bytes.size && (!identifier_byte?(bytes[pos]) || (bytes[pos] >= 128 && unicode_space_width(bytes, pos) > 0))
          if deletion > 0
            if bytes[pos] == '('.ord
              deletion += 1
            elsif !bytes[pos].unsafe_chr.ascii_whitespace? && unicode_space_width(bytes, pos) == 0
              deletion = 0
            end
          end
          width = bytes[pos] >= 128 ? unicode_space_width(bytes, pos) : 0
          pos += width > 0 ? width : 1
        end
        break if pos == bytes.size
        start = pos
        pos = identifier_end(start + 1)
        delete_target = deletion
        deletion = 0
        next if dotted?(start)
        word = bytes[start...pos]
        case word
        when "delete".to_slice
          deletion = 1
        when "const".to_slice, "let".to_slice, "var".to_slice
          target = skip_space(pos)
          if bytes[target]? == '{'.ord
            pos = target + 1
            declaration("{", pos)
          elsif (first = bytes[target]?) && identifier_start?(first)
            pos = identifier_end(target)
            name = @code.byte_slice(target, pos - target)
            declaration(name, pos) if name.ascii_only? || name.matches?(WHOLE_IDENTIFIER)
          end
        when "getCookie".to_slice, "getSignedCookie".to_slice
          reader = word == "getCookie".to_slice ? COOKIE : SIGNED_COOKIE
          if cookie = reader.match_at_byte_index(@source, pos, @options)
            if cookie[1] == ","
              key(cookie.byte_end(0), "cookie", call: true)
            else
              member("cookie", cookie.byte_end(0), delete_target)
            end
          end
        else
          following = bytes[skip_space(pos)]?
          next unless following
          case following.unsafe_chr
          when '.', '?', '[', '!'
          when ')'
            next unless start > 0 && (@code.byte_at(start - 1) == '('.ord || @code.byte_at(start - 1).unsafe_chr.ascii_whitespace?)
          when '=', '+', '-', '*', '/', '%', '&', '|', '^', '<', '>'
            next unless @aliases
          else
            next
          end
          receiver(word, pos, delete_target)
        end
      end
    end

    private def skip_assertion(pos)
      pos = skip_space(pos)
      if @code.byte_at?(pos) == '!'.ord && @code.byte_at?(pos + 1) != '='.ord
        pos = skip_space(pos + 1)
      end
      pos
    end

    private def write_at?(pos)
      pos = skip_space(pos)
      @code.byte_at?(pos) == '='.ord && !@code.byte_at?(pos + 1).in?('='.ord, '>'.ord)
    end

    private def trim_space_before(pos)
      bytes = @code.to_slice
      while pos > 0
        byte = bytes[pos - 1]
        if byte.unsafe_chr.ascii_whitespace?
          pos -= 1
        elsif byte >= 128
          first = pos - 1
          while first > 0 && (bytes[first] & 0xc0) == 0x80
            first -= 1
          end
          width = unicode_space_width(bytes, first)
          break unless width > 0 && first + width == pos
          pos = first
        else
          break
        end
      end
      pos
    end

    private def dotted?(start)
      start = trim_space_before(start)
      return false if start == 0
      index = start - 1
      @code.byte_at(index) == '.'.ord && !(index >= 2 && @code.byte_at(index - 1) == '.'.ord && @code.byte_at(index - 2) == '.'.ord)
    end

    private def signature
      paren = @code.byte_index('(') || return
      return unless @code.byte_at?(skip_space(paren + 1)) == '{'.ord
      match = @code.match(SIGNATURE) || return
      open = match.byte_end(0) - 1
      unless match[1]?
        close = JSLiteralScanner.find_matching_paren_at_byte(@code, paren) || return
        return unless ARROW.match_at_byte_index(@code, close + 1, @options)
      end
      last = JSLiteralScanner.find_matching_brace_at_byte(@code, open) || return
      # Defaults inside a pattern do not reassign the new alias.
      @pattern_end = last
      destructure(@source.byte_slice(open + 1, last - open - 1), nil)
    end

    # An operator can turn a request map into a boolean, scalar or unrelated
    # object. Allow nullish and logical fallback idioms used for absent maps.
    DERIVED_VALUE = /\G(?:[.\[(=<>+*\/%&^~-]|!(?==)|\?(?!\?)|\|(?!\|)|(?:in|instanceof)\b)/

    private def container_end?(pos, wrappers)
      pos = skip_assertion(pos)
      wrappers.times do
        return false unless @code.byte_at?(pos) == ')'.ord
        pos = skip_assertion(pos + 1)
      end
      return true if pos == @code.bytesize || @code.byte_at(pos).unsafe_chr.in?(';', ',', ')', '}')
      !DERIVED_VALUE.match_at_byte_index(@code, pos, @options)
    end

    # An alias must point to a whole container, never to a field below it.
    private def request_source(rhs, pos, wrappers)
      case @code.to_slice[rhs...pos]
      when "request".to_slice, "req".to_slice
        context = false
      when "ctx".to_slice
        context = true
      when "this".to_slice
        _, pos = property_at(pos, "ctx") || return
        context = true
      else
        return
      end
      property = property_at(pos, group: true)
      koa = context
      if context && property && property[0] == "request"
        context = false
        pos = property[1]
        property = property_at(pos)
      end
      if property
        name, pos = property
        if name == "url" && koa && !context
          _, pos = property_at(pos, "searchParams") || return
          return {"searchParams", false, false} if container_end?(pos, wrappers)
          return
        end
        if name == "raw" && !koa
          name, pos = property_at(pos, "headers") || return
        end
        return if context && name == "body"
        name = "headers" if koa && name == "header"
        type = TYPES[name]? || return
      end
      return unless container_end?(pos, wrappers)
      {type, context && !type, koa}
    end

    private def declaration(target, pos)
      object = target == "{"
      last = object ? (JSLiteralScanner.find_matching_brace_at_byte(@code, pos - 1) || return) : pos - 1
      offset = skip_space(last + 1)
      case @code.byte_at?(offset)
      when '='.ord
        rhs = skip_space(offset + 1)
      when ':'.ord
        assignment = TYPED_ASSIGN.match_at_byte_index(@code, offset, @options) || return
        rhs = skip_space(assignment.byte_end(0))
      else
        return
      end
      wrappers = 0
      loop do
        if @code.byte_at?(rhs) == '('.ord
          wrappers += 1
          rhs = skip_space(rhs + 1)
        elsif @code.byte_at?(rhs) == 'a'.ord && @code.byte_at?(rhs + 5).try { |b| b == '('.ord || b.unsafe_chr.ascii_whitespace? } &&
              @code.to_slice[rhs, 5] == "await".to_slice
          rhs = skip_space(rhs + 5)
        else
          break
        end
      end
      stop = identifier_end(rhs)
      if source = request_source(rhs, stop, wrappers)
        type, response_body, koa = source
      elsif reader_type = reader_source(rhs, stop, wrappers)
        type = reader_type
      elsif aliases = @aliases
        local = alias_name(@code.to_slice[rhs...stop], aliases)
        type = aliases[local]? if local
        unless type && container_end?(stop, wrappers)
          aliases.delete(target)
          return
        end
      else
        return
      end

      if object
        return if type.in?("searchParams", "Headers", "FormData")
        @pattern_end = last
        destructure(@source.byte_slice(pos, last - pos), type, skip_body: !!response_body, koa: !!koa)
      elsif type
        bind(target, type)
      end
    end

    private def reader_source(rhs, stop, wrappers) : String?
      return if stop == rhs
      word = @code.to_slice[rhs...stop]
      if word == "getCookie".to_slice || word == "getSignedCookie".to_slice
        reader = word == "getCookie".to_slice ? COOKIE : SIGNED_COOKIE
        cookie = reader.match_at_byte_index(@source, stop, @options) || return
        return "cookie" if cookie[1] == ")" && container_end?(cookie.byte_end(0), wrappers)
        return
      end
      group, pos = property_at(stop) || return
      if group == "request" && word == "ctx".to_slice
        body, pos = property_at(pos) || return
        return unless body == "body"
        method, pos = property_at(pos) || return
        return unless method == "json"
      else
        return unless group == "req"
        method, pos = property_at(pos) || return
        if method == "raw"
          method, pos = property_at(pos) || return
          return "Headers" if method == "headers" && container_end?(pos, wrappers)
          return unless method.in?("json", "formData")
        end
      end
      if method == "valid"
        type, stop = validated_reader(pos) || return
        return type if container_end?(stop, wrappers)
        return
      end
      type = HONO_READERS[method]? || return
      pos = TYPE_ARGS.match_at_byte_index(@code, pos, @options).try(&.byte_end(0)) || pos
      args = opening(pos, '(') || return
      if method.in?("query", "queries", "header", "param")
        close = skip_space(args, @source)
        return unless @source.byte_at?(close) == ')'.ord
      else
        close = JSLiteralScanner.find_matching_paren_at_byte(@code, args - 1) || return
      end
      return unless container_end?(close + 1, wrappers)

      type
    end

    CONST_ASSERTION = /\Gas\s+const\b/

    private def key_suffix(pos, source)
      pos = skip_space(pos, source)
      if source.byte_at?(pos) == 'a'.ord && (match = CONST_ASSERTION.match_at_byte_index(source, pos, @options))
        pos = skip_space(match.byte_end(0), source)
      end
      pos
    end

    # Grouping is transparent only when every wrapper closes before
    # the key delimiter. Never reduce a call or a binary expression.
    private def literal_key(pos, source = @source, reuse : String? = nil)
      pos = skip_space(pos, source)
      depth = 0
      while source.byte_at?(pos) == '('.ord
        depth += 1
        pos = skip_space(pos + 1, source)
      end
      name, stop = JSRequestKey.read(source, pos, reuse) || return
      depth.times do
        stop = key_suffix(stop, source)
        return unless source.byte_at?(stop) == ')'.ord
        stop += 1
      end
      {name, key_suffix(stop, source)}
    end

    private def numeric_key(pos)
      pos = skip_space(pos, @source)
      depth = 0
      while @source.byte_at?(pos) == '('.ord
        depth += 1
        pos = skip_space(pos + 1, @source)
      end
      start = pos
      while @source.byte_at?(pos).try(&.unsafe_chr.ascii_number?)
        pos += 1
      end
      return if start == pos
      name = @source.byte_slice(start, pos - start)
      return if name.bytesize > 1 && name.starts_with?('0')
      value = name.to_u64? || return
      return if value > 9_007_199_254_740_991_u64
      depth.times do
        pos = key_suffix(pos, @source)
        return unless @source.byte_at?(pos) == ')'.ord
        pos = skip_space(pos + 1, @source)
      end
      {name, key_suffix(pos, @source)}
    end

    private def validated_reader(pos)
      args = opening(pos, '(') || return
      name, stop = literal_key(args) || return
      stop = skip_space(stop + 1, @source) if @source.byte_at?(stop) == ','.ord
      return unless @source.byte_at?(stop) == ')'.ord
      type = VALIDATED_TYPES[name]? || return
      {type, stop + 1}
    end

    private def bind(name, type)
      (@aliases ||= {} of String => String)[name] = type
    end

    private def binding_key(part)
      pos = skip_space(0, part)
      case part.byte_at?(pos)
      when '['.ord
        name, stop = literal_key(pos + 1, part) || return
        return unless part.byte_at?(stop) == ']'.ord
        stop += 1
      when '\''.ord, '"'.ord
        name, stop = JSRequestKey.read(part, pos) || return
      else
        match = part.match(BINDING) || return
        return {match[1], match.byte_end(0)}
      end
      stop = skip_space(stop, part)
      {name, stop} if part.byte_at?(stop) == ':'.ord
    end

    # Split only the top level. A nested pattern reads its outer key, while
    # a rest binding names a new local and supplies no input key of its own.
    private def destructure(pattern : String, type : String?, skip_body = false, koa = false) : Nil
      TopLevelSplit.split(pattern, ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS).each do |part|
        if type && part.byte_at?(skip_space(0, part)) == '.'.ord && (rest = part.match(REST))
          bind(rest[1], type)
          next
        end
        name, stop = binding_key(part) || next
        next if skip_body && name == "body"
        group = koa && name == "header" ? "headers" : name
        if type
          add Field.new(name, type)
        elsif container = TYPES[group]?
          if part.byte_at?(stop) == ':'.ord && (local = RENAMED.match_at_byte_index(part, stop))
            if local[1] == "{"
              start = local.byte_end(0)
              last = JSLiteralScanner.find_matching_brace_at_byte(part, start - 1) || next
              destructure(part.byte_slice(start, last - start), container)
            else
              bind(local[1], container)
            end
          elsif part.byte_at?(stop) != ':'.ord
            bind(name, container)
          end
        end
      end
    end

    # Property reads dominate typical handlers. Read an identifier in place
    # instead of allocating regex match data for each dot in the chain.
    private def property_at(pos, expected : String? = nil, reuse : String? = nil, group = false)
      bytes = @code.to_slice
      pos = skip_assertion(pos)
      if bytes[pos]? == '?'.ord && bytes[pos + 1]? == '.'.ord
        pos = skip_space(pos + 2)
      elsif bytes[pos]? == '.'.ord
        pos = skip_space(pos + 1)
      elsif bytes[pos]? != '['.ord
        return
      end
      if bytes[pos]? == '['.ord
        name, stop = literal_key(pos + 1, reuse: reuse || expected) || numeric_key(pos + 1) || return
        return unless @source.byte_at?(stop) == ']'.ord
        return if expected && name != expected
        return {name, stop + 1}
      end
      start = pos
      first = bytes[start]? || return
      return unless identifier_start?(first)
      return if expected && bytes[start]? != expected.byte_at(0)
      pos = identifier_end(start)
      return if start == pos
      if expected
        return unless bytes[start...pos] == expected.to_slice
        return {expected, pos}
      end
      # Reuse the common group strings across repeated request reads.
      if group
        case bytes[start...pos]
        when "get".to_slice           then return {"get", pos}
        when "header".to_slice        then return {"header", pos}
        when "query".to_slice         then return {"query", pos}
        when "body".to_slice          then return {"body", pos}
        when "headers".to_slice       then return {"headers", pos}
        when "cookies".to_slice       then return {"cookies", pos}
        when "signedCookies".to_slice then return {"signedCookies", pos}
        when "raw".to_slice           then return {"raw", pos}
        when "request".to_slice       then return {"request", pos}
        when "queries".to_slice       then return {"queries", pos}
        when "param".to_slice         then return {"param", pos}
        when "valid".to_slice         then return {"valid", pos}
        when "params".to_slice        then return {"params", pos}
        end
      end
      return {reuse, pos} if reuse && bytes[start...pos] == reuse.to_slice
      name = @code.byte_slice(start, pos - start)
      return if !name.ascii_only? && !name.matches?(WHOLE_IDENTIFIER)
      {name, pos}
    end

    private def alias_name(word, aliases)
      # Most handlers have only one or two aliases. Compare those bytes in
      # place, including misses, instead of allocating a String per receiver.
      if aliases.size <= 4
        aliases.each_key { |name| return name if word == name.to_slice }
        nil
      else
        name = String.new(word)
        name if aliases.has_key?(name)
      end
    end

    private def receiver(word, pos, deletion)
      start = pos - word.size
      if aliases = @aliases
        if (name = alias_name(word, aliases)) && (type = aliases[name]?)
          suffix = skip_assertion(pos)
          if @code.byte_at?(suffix).try(&.unsafe_chr.in?('.', '[', '?', ')'))
            container_member(type, suffix, deletion, start)
          elsif write_at?(suffix) || OVERWRITE.match_at_byte_index(@code, suffix, @options)
            aliases.delete(name) if pos > @pattern_end
          end
          return
        end
      end

      # Egg controllers expose the Koa context on this.ctx. Keep other
      # object chains out, including unrelated cache.ctx and cache.req.
      context = word == "ctx".to_slice
      if word == "this".to_slice
        member_name, pos = property_at(pos) || return
        return unless member_name == "ctx"
        context = true
      end
      known = context || word == "req".to_slice || word == "request".to_slice
      prop, pos = property_at(pos, known ? nil : "req", group: known) || return
      # Hono contexts can have any name. Use the same static-property reader
      # for dotted, bracket and optional access, rather than a second grammar.
      if prop == "req"
        method, pos = property_at(pos, group: true) || return
        case method
        when "query", "queries" then accessor("query", pos, whole: true, deletion: deletion)
        when "header"           then accessor("header", pos, whole: true, deletion: deletion)
        when "param"            then accessor("path", pos, whole: true, deletion: deletion)
        when "raw"
          _, pos = property_at(pos, "headers") || return
          collection("header", pos)
        when "valid"
          if validated = validated_reader(pos)
            member(validated[0], validated[1], deletion)
          end
        end
        return
      end
      return unless known
      if context && prop == "request"
        prop, pos = property_at(pos) || return
        prop = "headers" if prop == "header"
        if prop == "url"
          search, pos = property_at(pos) || return
          return unless search == "searchParams"
          collection("query", pos)
          return
        end
      elsif !context && prop == "raw"
        prop, pos = property_at(pos, "headers") || return
      elsif context
        return if prop == "body"
        prop = "headers" if prop == "header"
      end
      if type = TYPES[prop]?
        container_member(type, pos, deletion, start)
      elsif prop.in?("header", "get")
        accessor("header", pos)
      end
    end

    # Cross a closing parenthesis only when it groups the receiver. A
    # property's base in transform(req.query).key is the call result.
    private def container_member(type, pos, deletion, start)
      pos = skip_space(pos)
      while @code.byte_at?(pos) == ')'.ord
        start = trim_space_before(start)
        break unless start > 0 && @code.byte_at(start - 1) == '('.ord
        start -= 1
        before = trim_space_before(start)
        if before > 0
          prev = @code.byte_at(before - 1)
          break if prev.unsafe_chr.in?(']', ')', '.')
          if prev.unsafe_chr.ascii_alphanumeric? || prev >= 128 || prev.unsafe_chr.in?('_', '$')
            first = before - 1
            while first > 0
              byte = @code.byte_at(first - 1)
              break unless byte.unsafe_chr.ascii_alphanumeric? || byte >= 128 || byte.unsafe_chr.in?('_', '$')
              first -= 1
            end
            break if dotted?(first)
            break unless @code.to_slice[first...before].in?("return".to_slice, "delete".to_slice, "await".to_slice, "throw".to_slice)
          end
        end
        pos = skip_space(pos + 1)
        deletion -= 1 if deletion > 1
      end
      member(type, pos, deletion)
    end

    private def deleted_leaf?(pos, deletion)
      pos = skip_space(pos)
      # Count only wrappers before the receiver. Matching every outer span
      # would repeatedly scan nested delete expressions over the same bytes.
      (deletion - 1).times do
        return false unless @code.byte_at?(pos) == ')'.ord
        pos = skip_space(pos + 1)
      end
      !CONTINUATION.match_at_byte_index(@code, pos, @options)
    end

    private def collection(type, pos)
      method, pos = property_at(pos) || return
      accessor(type, pos) if method.in?("get", "has") || (type != "header" && method == "getAll")
    end

    private def member(type, pos, deletion = 0)
      return collection("query", pos) if type == "searchParams"
      return collection("header", pos) if type == "Headers"
      return collection("form", pos) if type == "FormData"
      if property = property_at(pos, reuse: @fields.try(&.last?.try(&.name)))
        name, stop = property
        stop = skip_assertion(stop)
        return if deletion > 0 && deleted_leaf?(stop, deletion)
        return if @code.byte_at?(stop) == '='.ord && write_at?(stop)
        if @code.byte_at?(stop).in?('('.ord, '?'.ord) && (call = opening(stop, '('))
          if type.in?("header", "cookie") && name.in?("get", "has")
            key(call, type, call: true)
          end
          return
        end
        return if name == "length" && type == "json"
        add Field.new(name, type)
      elsif deletion == 0 && type.in?("header", "cookie") && (bracket = opening(pos, '['))
        # Symbolic header/cookie keys are retained as unresolved.
        key(bracket, type, call: false)
      end
    end

    private def opening(pos, delimiter)
      bytes = @code.to_slice
      pos = skip_space(pos)
      if bytes[pos]? == '?'.ord && bytes[pos + 1]? == '.'.ord
        pos = skip_space(pos + 2)
      end
      pos + 1 if bytes[pos]? == delimiter.ord
    end

    private def accessor(type, pos, whole = false, deletion = 0)
      call = opening(pos, '(') || return
      if whole
        close = skip_space(call, @source)
        if @source.byte_at?(close) == ')'.ord
          member(type, close + 1, deletion)
          return
        end
      end
      key(call, type, call: true)
    end

    private def key(pos, type, call)
      pos = skip_space(pos, @source)
      if literal = literal_key(pos, reuse: @fields.try(&.last?.try(&.name)))
        name, stop = literal
        unresolved = false
      else
        return unless type.in?("cookie", "header")
        first = @source.byte_at?(pos) || return
        return unless identifier_start?(first)
        stop = identifier_end(pos)
        name = @source.byte_slice(pos, stop - pos)
        return if !name.ascii_only? && !name.matches?(WHOLE_IDENTIFIER)
        return if name.in?("true", "false", "null", "undefined", "this", "super")
        unresolved = true
        stop = skip_space(stop, @source)
      end
      delimiter = @source.byte_at?(stop)
      return unless call ? delimiter.in?(')'.ord, ','.ord) : delimiter == ']'.ord
      unless call
        suffix = skip_assertion(stop + 1)
        return if write_at?(suffix) || opening(suffix, '(')
      end
      add Field.new(name, type, unresolved)
    end
  end
end
