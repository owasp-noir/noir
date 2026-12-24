require "./ruby_source_index"

module Noir::RubyRouteExtractor
  extend self

  HTTP_VERBS = %w[get post put delete patch head options trace]
  CANDIDATE  = /(?<![\w.])(?:self\s*\.\s*)?(?:get|post|put|delete|patch|head|options|trace|route)\s*(?:\(|["':%\[])/
  record Route, methods : Array(String), path : String, line : Int32, body : String,
    body_line : Int32, prefixes : Array(String), owner : String

  def candidate?(source : String) : Bool
    source.matches?(CANDIDATE)
  end

  # Read registrations and lexical prefix scopes from syntax, independently
  # of physical lines. Frameworks choose which DSL calls introduce a prefix.
  def extract(source : String, prefix_calls : Array(String) = ["namespace"]) : Array(Route)
    index = Noir::RubySourceIndex.parse(source)
    routes = [] of Route
    index.calls.each do |call|
      next unless call.receiver.empty? || call.receiver == "self"
      next unless HTTP_VERBS.includes?(call.name) || call.name == "route"
      path_at = call.name == "route" ? call.arguments.index { |arg| path_value(arg) } : 0
      next unless path_at && (argument = call.arguments[path_at]?) && (path = path_value(argument))
      methods = if call.name == "route"
                  call.arguments[0...path_at].flat_map { |arg| verb_values(arg) }.uniq!
                else
                  [call.name.upcase]
                end
      next if methods.empty?
      # A route-shaped call in another handler is not another registration.
      next if call.ancestors.any? { |parent| HTTP_VERBS.includes?(index.calls[parent].name) || index.calls[parent].name == "route" }
      prefixes = call.ancestors.compact_map do |parent|
        scope = index.calls[parent]
        next unless prefix_calls.includes?(scope.name) && scope.receiver.empty?
        scope.arguments.first?.try { |arg| path_value(arg) }
      end
      routes << Route.new(methods, path, call.line, call.body.to_s, call.body_line, prefixes, call.owner)
    end
    routes
  end

  def path_value(argument : Noir::RubySourceIndex::Argument) : String?
    text = argument.value
    if argument.kind == "string"
      # Keep executable interpolation as a path placeholder, without
      # interpreting arbitrary Ruby. Ordinary literals are already decoded.
      if text.nil? && argument.text.starts_with?('"') && argument.text.ends_with?('"')
        text = argument.text[1...-1]
      end
      return unless text
      text = normalize_interpolation(text)
    elsif argument.kind == "regex"
      return unless text
      text = regex_path(normalize_interpolation(text))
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

  private def normalize_interpolation(path : String) : String
    path = path.gsub(/\#\{([^}]+)\}/) { |_| "{#{$~[1].strip}}" }
    path.gsub(/\#[@$]([A-Za-z_]\w*)/) { |_| "{#{$~[1]}}" }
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
