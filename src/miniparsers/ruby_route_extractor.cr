require "./ruby_source_index"
require "./ruby_constant_table"

module Noir::RubyRouteExtractor
  extend self

  HTTP_VERBS = %w[get post put delete patch head options trace link unlink]
  CANDIDATE  = /(?<![\w.])(?:self\s*\.\s*)?(?:get|post|put|delete|patch|head|options|trace|link|unlink|route)(?:\s|\\\r?\n)*(?:\(|["':%\[\/])/
  # The same, for a verb given a constant without parentheses.
  CONSTANT_CANDIDATE = /(?<![\w.])(?:self\s*\.\s*)?(?:#{HTTP_VERBS.join('|')})(?:\s|\\\r?\n)+[A-Z]/
  record Route, methods : Array(String), path : String, line : Int32, body : String,
    body_line : Int32, prefixes : Array(String), owner : String, parameters : Array(String) = [] of String

  # Starts a pattern that also matches without its first part.
  OPTIONAL = /\A[(*]/

  # What an argument adds to a path. Unless `known`, `text` has a placeholder
  # for each part that was not read. `constant`: it is known from constants.
  record Part, text : String, known : Bool, constant : Bool = false, regex : Bool = false

  # Arguments that may be a path only Ruby knows.
  EXPRESSIONS = %w[constant scope_resolution call element_reference identifier instance_variable class_variable global_variable binary chained_string conditional parenthesized_statements]

  def candidate?(source : String, *, constants : Bool = false) : Bool
    source.matches?(CANDIDATE) || (constants && source.matches?(CONSTANT_CANDIDATE))
  end

  # Read registrations and lexical prefix scopes from syntax, independently
  # of physical lines. Frameworks choose which DSL calls introduce a prefix.
  # With a `view`, constants are read, a prefix that has no value stays as a
  # placeholder, and a route whose joined path no request matches is left out.
  def extract(source : String, prefix_calls : Array(String) = ["namespace"], *, require_block : Bool = false, view : RubyConstantTable::View? = nil) : Array(Route)
    index = Noir::RubySourceIndex.parse(source)
    routes = [] of Route
    scopes = {} of Int32 => Part?
    given = view ? strings_given(source, index, prefix_calls, view) : Set(Int32).new
    index.calls.each do |call|
      next if call.in_method
      next unless call.receiver.empty? || call.receiver == "self"
      next unless HTTP_VERBS.includes?(call.name) || call.name == "route"
      next if require_block && !call.has_block && !call.arguments.any?(&.kind.==("block_argument"))
      path_at = call.name == "route" ? call.arguments.index { |arg| route_part(arg, call.scope, view) } : 0
      next unless path_at && (argument = call.arguments[path_at]?) && (path = route_part(argument, call.scope, view))
      methods = if call.name == "route"
                  call.arguments[0...path_at].flat_map { |arg| verb_values(arg) }.uniq!
                else
                  [call.name.upcase]
                end
      next if methods.empty?
      # A route-shaped call in another handler is not another registration.
      next if call.ancestors.any? do |parent|
                ancestor = index.calls[parent]
                ancestor.receiver.in?("", "self") && (HTTP_VERBS.includes?(ancestor.name) || ancestor.name == "route")
              end
      prefixes = call.ancestors.compact_map do |parent|
        scope = index.calls[parent]
        next unless prefix_calls.includes?(scope.name) && scope.receiver.in?("", "self")
        arg = scope.arguments.first? || next
        next path_value(arg).try { |text| Part.new(text, true) } unless view
        scopes.fetch(parent) { scopes[parent] = resolve(arg, scope.scope, view, conditions: !given.includes?(scope.start_byte)) }
      end
      next if view && unreachable?(prefixes + [path])
      routes << Route.new(methods, path.text, call.line, call.body.to_s, call.body_line, prefixes.map(&.text), call.owner, call.parameters)
    end
    routes
  end

  # Joins prefixes and a path as text, as Sinatra does. A placeholder, which
  # stands for text that may well start with a slash, gets its own segment.
  def join(parts : Enumerable(String)) : String
    parts.reduce("") { |path, part| part.starts_with?('{') && !path.ends_with?('/') ? "#{path}/#{part}" : path + part }
  end

  # What `argument` adds to a path, read in `scope`. nil when it adds nothing.
  # Without a certain value, what may be `conditions` adds nothing either.
  def resolve(argument : Noir::RubySourceIndex::Argument, scope : Int32?, view : RubyConstantTable::View, *, conditions : Bool = false) : Part?
    if argument.kind == "string"
      # As without a view, a prefix that may start with nothing adds nothing.
      return argument.value.try { |text| Part.new(text, true) unless conditions && text.matches?(OPTIONAL) } unless argument.interpolations
      known = true
      read = ->(code : String) do
        value = view.call(code, scope) if code.matches?(/[A-Z]/)
        value = nil if value && (!value.certain || value.text.matches?(OPTIONAL))
        known = false unless value
        value ? value.text : ("{#{code.split("::").last}}" if code.matches?(RubyConstantTable::NAME))
      end
      RubyStringLiteral.decode(argument.text, argument.interpolations, read).try { |text| Part.new(text, known, known) }
    elsif argument.kind.in?(EXPRESSIONS)
      value = view.call(argument.text, scope)
      return if value.null || (conditions && (!value.certain || value.text.matches?(OPTIONAL)))
      return Part.new(value.text, true, true) if value.certain && !value.text.matches?(OPTIONAL)
      return Part.new("{#{value.name || first_word(argument.text)}}", false) unless argument.kind.in?("binary", "chained_string")
      Part.new(value.text.gsub(/\#\{((?:[^{}]|\{[^{}]*\})*)\}/) { "{#{first_word($~[1])}}" }, false)
    else
      path_value(argument).try { |text| Part.new(text, true, regex: argument.kind == "regex") }
    end
  end

  # The calls that introduce a prefix whose argument is seen to hold a string.
  private def strings_given(source : String, index : RubySourceIndex, prefix_calls : Array(String), view : RubyConstantTable::View) : Set(Int32)
    calls = index.calls.select { |call| prefix_calls.includes?(call.name) && call.arguments.first?.try(&.kind.in?(EXPRESSIONS)) }
    calls.reject! { |call| view.call(call.arguments.first.text, call.scope).certain }
    RubyStringExpression.given(source, calls) { |call| ->(name : String) { view.call(name, call.scope).string } }
  end

  private def first_word(code : String) : String
    code.lchop("self.")[/\w+/]? || "path"
  end

  # A bare expression is a route's path only when its value is one.
  private def route_part(argument : Noir::RubySourceIndex::Argument, scope : Int32?, view : RubyConstantTable::View?) : Part?
    text = path_value(argument)
    return text.try { |path| Part.new(path, true, regex: argument.kind == "regex") } if view.nil? || argument.value
    part = resolve(argument, scope, view)
    part if part && (text || (part.constant && part.text.starts_with?('/')))
  end

  # Whether no request matches the path `parts` join to: it does not start with
  # a slash, or a constant or a joint makes it hold an empty segment (not `//?`).
  private def unreachable?(parts : Array(Part)) : Bool
    path = join(parts.map(&.text))
    return true if !path.starts_with?('/') || (parts.any?(&.constant) && path.matches?(%r{//(?!\?)}))
    parts.reject(&.text.empty?).each_cons_pair.any? do |left, right|
      !left.regex && !right.regex && left.text.ends_with?('/') && right.text.matches?(%r{\A/(?!\?)})
    end
  end

  # Names of the constants that registrations and the scopes around them read.
  def constant_names(source : String, prefix_calls : Array(String) = ["namespace"]) : Array(String)
    index = Noir::RubySourceIndex.parse(source)
    scopes = index.calls.select { |call| !call.in_method && call.receiver.in?("", "self") && call.name.in?(prefix_calls) && call.arguments.first?.try(&.kind.in?(EXPRESSIONS)) }
    leaned = {} of Int32 => Array(String)
    RubyStringExpression.given(source, scopes) do |call|
      names = leaned[call.start_byte.to_i] = [] of String
      ->(name : String) { names << name; false }
    end
    index.calls.flat_map do |call|
      next [] of String if call.in_method || !call.receiver.in?("", "self", "Rack::URLMap")
      scope = call.name.in?(prefix_calls)
      arguments = url_map_pairs(call).map(&.elements.first)
      arguments = call.arguments.first(call.name == "route" ? 9 : 1) if scope || call.name == "route" || call.name.in?(HTTP_VERBS)
      read = arguments.reject { |arg| arg.value || arg.kind.in?("pair", "hash") }.map(&.text)
      leaned[call.start_byte.to_i]?.try { |names| read.concat(names) } if scope
      read.flat_map { |code| RubyConstantTable.search_names(code) }.uniq!
    end
  end

  # The `"/path" => App` pairs of a `Rack::URLMap.new` call.
  def url_map_pairs(call : Noir::RubySourceIndex::Call) : Array(Noir::RubySourceIndex::Argument)
    return [] of Noir::RubySourceIndex::Argument unless call.name == "new" && call.receiver == "Rack::URLMap"
    call.arguments.flat_map { |arg| arg.kind == "hash" ? arg.elements : [arg] }.select { |pair| pair.kind == "pair" && pair.elements.size == 2 }
  end

  def path_value(argument : Noir::RubySourceIndex::Argument) : String?
    text = argument.path_template
    if argument.kind == "string"
      # Keep executable interpolation as a path placeholder, without
      # interpreting arbitrary Ruby. Ordinary literals are already decoded.
      return unless text
    elsif argument.kind == "regex"
      return unless text
      text = regex_path(text)
    else
      return
    end
    text if text.starts_with?('/') || text.starts_with?('{')
  end

  private def verb_values(argument : Noir::RubySourceIndex::Argument) : Array(String)
    if argument.kind.in?("array", "symbol_array", "string_array")
      argument.elements.flat_map { |element| verb_values(element) }
    elsif value = argument.value
      HTTP_VERBS.includes?(value.downcase) ? [value.upcase] : [] of String
    else
      [] of String
    end
  end

  private def regex_path(pattern : String) : String
    capture_index = 0
    copy_from = 0
    index = 0
    escaped = false
    in_character_class = false
    path = String.build do |io|
      while index < pattern.bytesize
        byte = pattern.byte_at(index)
        if escaped
          escaped = false
        elsif byte == '\\'.ord
          escaped = true
        elsif in_character_class
          in_character_class = false if byte == ']'.ord
        elsif byte == '['.ord
          in_character_class = true
        elsif byte == '('.ord
          if name = regex_capture_name(pattern, index)
            if close = regex_group_close(pattern, index)
              io << pattern.byte_slice(copy_from, index - copy_from)
              io << ':' << name
              index = close + 1
              copy_from = index
              next
            end
          elsif !regex_group_non_capturing?(pattern, index)
            if close = regex_group_close(pattern, index)
              capture_index += 1
              io << pattern.byte_slice(copy_from, index - copy_from)
              io << ":param#{capture_index}"
              index = close + 1
              copy_from = index
              next
            end
          end
        end
        index += 1
      end
      io << pattern.byte_slice(copy_from, pattern.bytesize - copy_from)
    end
    path = path.gsub("\\/", "/").lchop("\\A").lchop("^")
    if path.ends_with?("\\z") || path.ends_with?("\\Z")
      path = path.byte_slice(0, path.bytesize - 2) if regex_backslashes_before(path, path.bytesize - 1).odd?
    end
    if path.ends_with?('$')
      path = path.byte_slice(0, path.bytesize - 1) if regex_backslashes_before(path, path.bytesize - 1).even?
    end
    path
  end

  private def regex_backslashes_before(pattern : String, index : Int32) : Int32
    count = 0
    cursor = index - 1
    while cursor >= 0 && pattern.byte_at(cursor) == '\\'.ord
      count += 1
      cursor -= 1
    end
    count
  end

  private def regex_group_close(pattern : String, open_index : Int32) : Int32?
    depth = 0
    escaped = false
    in_character_class = false
    index = open_index
    while index < pattern.bytesize
      byte = pattern.byte_at(index)
      if escaped
        escaped = false
      elsif byte == '\\'.ord
        escaped = true
      elsif in_character_class
        in_character_class = false if byte == ']'.ord
      elsif byte == '['.ord
        in_character_class = true
      elsif byte == '('.ord
        depth += 1
      elsif byte == ')'.ord
        depth -= 1
        return index if depth == 0
      end
      index += 1
    end
    nil
  end

  private def regex_capture_name(pattern : String, open_index : Int32) : String?
    return if open_index + 3 >= pattern.bytesize || pattern.byte_at(open_index + 1) != '?'.ord

    name_start = case pattern.byte_at(open_index + 2)
                 when '<'.ord, '\''.ord then open_index + 3
                 else                        return
                 end
    name_end = name_start
    while name_end < pattern.bytesize
      byte = pattern.byte_at(name_end)
      break if byte == '>'.ord || byte == '\''.ord
      return unless byte.unsafe_chr.ascii_alphanumeric? || byte == '_'.ord
      name_end += 1
    end
    return if name_end == name_start || name_end >= pattern.bytesize
    expected_close = pattern.byte_at(open_index + 2) == '<'.ord ? '>'.ord : '\''.ord
    return unless pattern.byte_at(name_end) == expected_close
    pattern.byte_slice(name_start, name_end - name_start)
  end

  private def regex_group_non_capturing?(pattern : String, open_index : Int32) : Bool
    open_index + 1 < pattern.bytesize && pattern.byte_at(open_index + 1) == '?'.ord
  end
end
