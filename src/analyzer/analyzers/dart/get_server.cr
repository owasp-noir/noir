require "../../../models/analyzer"
require "../../../miniparsers/dart_callee_extractor"
require "./dart_helper"

module Analyzer::Dart
  # get_server (`package:get_server/get_server.dart`) is a GetX-style Dart
  # server framework. Routes are declared as a list of `GetPage` entries
  # passed to `GetServer(getPages: ...)`:
  #
  #   GetServer(getPages: AppPages.routes);
  #
  #   class AppPages {
  #     static final routes = [
  #       GetPage(name: Routes.HOME, page: () => HomePage(), method: Method.get),
  #       GetPage(name: Routes.USER, page: () => UserPage()),       // any verb
  #       GetPage(name: '/upload', page: () => UploadPage(), method: Method.post),
  #     ];
  #   }
  #
  #   class Routes {
  #     static const HOME = '/';
  #     static const USER = '/user/:name';
  #   }
  #
  # `name:` is either a string literal or a reference to a `static const`
  # path (often declared in a separate `part` file), so path constants are
  # collected project-wide and resolved by name. `method:` maps to a verb;
  # when omitted it defaults to `Method.dynamic`, which matches every HTTP
  # method. `Method.ws` is a WebSocket upgrade (surfaced as `GET`). Path
  # captures use the Express-style `:id` syntax → `{id}`.
  class GetServer < Analyzer
    analyzer_for "dart_get_server"

    METHOD_MAP = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "delete"  => "DELETE",
      "patch"   => "PATCH",
      "options" => "OPTIONS",
      "head"    => "HEAD",
    }

    alias RawPage = NamedTuple(
      name_arg: String,
      method_arg: String?,
      page_arg: String?,
      file: String,
      line: Int32)
    alias ConstClass = NamedTuple(name: String, start: Int32, finish: Int32)

    def analyze
      include_callee = callees_needed?
      const_map = {} of String => String
      raw_pages = [] of RawPage

      begin
        files = get_files_by_extension(".dart")

        # Merged in file order, not worker-completion order: a constant two
        # files define keeps the later file's value (see
        # `Analyzer#ordered_scan_files`).
        per_file = ordered_parallel_analyze(files) do |path|
          next unless path.ends_with?(".dart")
          next if Helper.test_path?(path, base_paths)

          content = begin
            read_file_content(path)
          rescue e
            logger.debug "Error reading #{path}: #{e.message}"
            next
          end

          cleaned = Noir::DartComments.strip(content)
          local_consts = collect_constants(cleaned)
          local_pages = collect_pages(cleaned, content, path)
          next if local_consts.empty? && local_pages.empty?
          {local_consts, local_pages}
        end
        per_file.each do |local_consts, local_pages|
          local_consts.each { |k, v| const_map[k] = v }
          raw_pages.concat(local_pages)
        end
      rescue e
        logger.debug e
      end

      # A path constant can interpolate another (`const TURN_OFF =
      # '$TUYA/turn_off'`); resolve those references now that every
      # constant has been collected project-wide.
      resolve_const_interpolations(const_map)

      assemble(raw_pages, const_map, include_callee)
    end

    INTERP_BRACE = /\$\{([^}]+)\}/
    INTERP_BARE  = /\$([A-Za-z_]\w*)/

    # Substitute `$IDENT` / `${expr}` interpolations with the referenced
    # path constant's value (by bare constant name). Unknown references are
    # left untouched.
    private def resolve_interpolation(value : String, const_map : Hash(String, String)) : String
      result = value.gsub(INTERP_BRACE) do
        key = constant_key($~[1], const_map)
        const_map[key]? || $~[0]
      end
      result.gsub(INTERP_BARE) do
        const_map[constant_key($~[1], const_map)]? || $~[0]
      end
    end

    private def constant_key(reference : String, const_map : Hash(String, String)) : String
      # Keep qualified references qualified: falling back from a missing
      # `MissingRoutes.HOME` to an unrelated bare `HOME` creates a bogus
      # route when another class happens to use that constant name.
      reference.strip
    end

    # Resolve constant-to-constant interpolation to a fixpoint (a few
    # links may separate a referenced constant from its definition. Resolve
    # the dependency graph once; cycles are left as their original literals.
    private def resolve_const_interpolations(const_map : Hash(String, String))
      constants = const_map.dup
      resolved = {} of String => String
      stack = [] of String
      active = Set(String).new
      cyclic = Set(String).new

      constants.each_key do |key|
        resolve_const_value(key, constants, resolved, stack, active, cyclic)
      end

      const_map.clear
      resolved.each { |key, value| const_map[key] = value }
    end

    private def resolve_const_value(key : String,
                                    constants : Hash(String, String),
                                    resolved : Hash(String, String),
                                    stack : Array(String),
                                    active : Set(String),
                                    cyclic : Set(String)) : String
      return resolved[key] if resolved.has_key?(key)

      if active.includes?(key)
        cycle_start = stack.index!(key)
        stack[cycle_start..].each { |member| cyclic << member }
        return constants[key]
      end

      value = constants[key]?
      return "" unless value

      stack << key
      active << key
      result = value.gsub(INTERP_BRACE) do |match|
        dependency = constant_key(match[1], constants)
        constants.has_key?(dependency) ? resolve_const_value(dependency, constants, resolved, stack, active, cyclic) : match[0]
      end
      result = result.gsub(INTERP_BARE) do |match|
        dependency = match[1]
        constants.has_key?(dependency) ? resolve_const_value(dependency, constants, resolved, stack, active, cyclic) : match[0]
      end
      stack.pop
      active.delete(key)

      result = value if cyclic.includes?(key)
      resolved[key] = result
      result
    end

    # `static const NAME = '/path'` (and plain `const NAME = '/path'`)
    # path constants, keyed by the bare constant name. Only string-literal
    # values are kept — those are the route paths referenced by `GetPage`.
    CLASS_CONST_REGEX = /\bclass\s+([A-Za-z_]\w*)\b/
    CONST_REGEX       = /\bconst\s+(?:String\s+)?([A-Za-z_]\w*)\s*=\s*(['"])/

    private def collect_constants(cleaned : String) : Hash(String, String)
      consts = {} of String => String
      source = cleaned.chars
      code = Noir::DartComments.strip(cleaned, mask_literals: true).chars
      classes = const_class_ranges(cleaned, source, code)
      cleaned.scan(CONST_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source, code, m.begin(0))

        name = m[1]
        quote_pos = m.end(0).try &.- 1
        next unless quote_pos
        literal = Helper.extract_string_literal(cleaned[quote_pos..])
        next unless literal
        if owner = enclosing_const_class(classes, m.begin(0))
          consts["#{owner}.#{name}"] = literal
        end
        consts[name] = literal
      end
      consts
    end

    private def const_class_ranges(cleaned : String, source : Array(Char), code : Array(Char)) : Array(ConstClass)
      offsets = Noir::CharOffsets.new(cleaned)
      classes = [] of ConstClass
      cleaned.scan(CLASS_CONST_REGEX) do |match|
        next unless Noir::DartComments.code_at?(source, code, match.begin(1))
        header_end = match.byte_end(0)
        open_brace = Noir::DartCalleeExtractor.find_next_code_char(cleaned, '{', header_end)
        next unless open_brace
        close_brace = Noir::DartCalleeExtractor.find_matching_delimiter(cleaned, open_brace, '{', '}')
        next unless close_brace

        classes << {name: match[1], start: offsets.begin(match), finish: offsets.char(close_brace)}
      end
      classes
    end

    private def enclosing_const_class(classes : Array(ConstClass), offset : Int32) : String?
      owner = nil.as(String?)
      size = Int32::MAX
      classes.each do |range|
        next unless offset >= range[:start] && offset <= range[:finish]
        range_size = range[:finish] - range[:start]
        if range_size < size
          owner = range[:name]
          size = range_size
        end
      end
      owner
    end

    GET_PAGE_REGEX = /\bGetPage\s*\(/

    private def collect_pages(cleaned : String, content : String, path : String) : Array(RawPage)
      pages = [] of RawPage
      lines = Helper::LineIndex.new(content)
      source = cleaned.chars
      code = Noir::DartComments.strip(cleaned, mask_literals: true).chars
      cleaned.scan(GET_PAGE_REGEX) do |m|
        next unless Noir::DartComments.code_at?(source, code, m.begin(0))

        match_begin = m.begin(0)
        open_paren = m.end(0).try &.- 1
        next unless match_begin && open_paren
        close_paren = Helper.find_matching_paren(cleaned, open_paren)
        next unless close_paren

        args = named_args(cleaned[(open_paren + 1)...close_paren])
        name_arg = args["name"]?
        next unless name_arg

        line = lines.line_for(match_begin)
        pages << {
          name_arg:   name_arg,
          method_arg: args["method"]?,
          page_arg:   args["page"]?,
          file:       path,
          line:       line,
        }
      end
      pages
    end

    private def assemble(raw_pages : Array(RawPage),
                         const_map : Hash(String, String),
                         include_callee : Bool) : Array(Endpoint)
      result = [] of Endpoint
      seen = Set({String, String, String}).new # (verb, url, file)

      raw_pages.each do |page|
        url = resolve_name(page[:name_arg], const_map)
        next unless url

        verbs = resolve_verbs(page[:method_arg])
        callees = include_callee ? page_callees(page[:page_arg], page[:file], page[:line]) : [] of Noir::DartCalleeExtractor::Entry

        verbs.each do |verb|
          next unless seen.add?({verb, url, page[:file]})
          result << Helper.build_endpoint(url, verb, page[:file], page[:line], callees)
        end
      end

      result
    end

    private def resolve_name(arg : String, const_map : Hash(String, String)) : String?
      stripped = arg.strip
      if literal = Helper.extract_string_literal(stripped)
        # `name: '$TUYA/turn_off'` — an interpolated literal resolves
        # against the collected path constants.
        return Noir::URLPath.normalize(resolve_interpolation(literal, const_map), Noir::URLPath::COLON_IDENT)
      end
      # Reference to a path constant (`Routes.HOME` / `HOME`): resolve by
      # the bare constant name.
      return unless stripped.matches?(/\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*\z/)
      key = constant_key(stripped, const_map)
      value = const_map[key]?
      value ? Noir::URLPath.normalize(value, Noir::URLPath::COLON_IDENT) : nil
    end

    private def resolve_verbs(method_arg : String?) : Array(String)
      return ANY_ROUTE_HTTP_METHODS unless method_arg
      m = method_arg.match(/Method\s*\.\s*([a-zA-Z]+)/)
      return ANY_ROUTE_HTTP_METHODS unless m
      verb = m[1].downcase
      case verb
      when "dynamic"
        ANY_ROUTE_HTTP_METHODS
      when "ws"
        ["GET"] # WebSocket upgrade handshake is a GET.
      else
        mapped = METHOD_MAP[verb]?
        mapped ? [mapped] : ANY_ROUTE_HTTP_METHODS
      end
    end

    private def page_callees(page_arg : String?, path : String, line : Int32) : Array(Noir::DartCalleeExtractor::Entry)
      return [] of Noir::DartCalleeExtractor::Entry unless page_arg
      Noir::DartCalleeExtractor.callees_for_body(page_arg, path, line)
    end

    # ---------- source-string utilities ----------

    # Split a call's argument list into a `name: value` map at top level.
    private def named_args(text : String) : Hash(String, String)
      result = {} of String => String
      Helper.split_top_level_args(text).each do |raw|
        arg = raw.strip
        next if arg.empty?
        colon = top_level_colon(arg)
        next unless colon
        key = arg[0...colon].strip
        next unless key.matches?(/\A[A-Za-z_]\w*\z/)
        result[key] = arg[(colon + 1)..].strip
      end
      result
    end

    # Index of the first `:` outside any bracket/paren/string — the
    # separator of a named argument.
    private def top_level_colon(text : String) : Int32?
      # `String#[]` re-walks from byte 0 on every call once the source
      # contains any multi-byte char, turning this scan O(n^2); index a
      # materialized Array(Char) instead (O(1) per access).
      chars = text.chars
      depth = 0
      i = 0
      in_string = false
      string_quote = '\0'
      while i < chars.size
        c = chars[i]
        if in_string
          if c == '\\' && i + 1 < chars.size
            i += 2
            next
          end
          in_string = false if c == string_quote
          i += 1
          next
        end
        case c
        when '"', '\''
          in_string = true
          string_quote = c
        when '(', '{', '[', '<'
          depth += 1
        when ')', '}', ']', '>'
          depth -= 1 if depth > 0
        when ':'
          return i if depth == 0
        else
          # ignore
        end
        i += 1
      end
      nil
    end
  end
end
