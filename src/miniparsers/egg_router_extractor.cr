require "./js_route_extractor"
require "../utils/top_level_split"
require "../utils/url_path"

module Noir
  # Egg.js router registrations, as written in `app/router.js` and the
  # `app/router/**` files it requires:
  #
  #   router.get('/users/:id', controller.user.show)
  #   router.post('login', '/login', auth, 'user.login')   // named route
  #   app.router.resources('posts', '/api/posts', controller.posts)
  #   const v1 = router.namespace('/v1'); v1.get('/ping', controller.ping.index)
  #
  # As in egg-core's router argument parsing, a second string argument
  # is the path only when three or more arguments are passed, and the last
  # argument is the controller.
  module EggRouterExtractor
    extend self

    # `verb` as written (`get`, `del`, `resources`, `redirect`, ...).
    # `handler` is the last argument's text: `controller.user.show`,
    # `'user.show'` or an inline function.
    record Route, verb : String, path : String, handler : String, line : Int32

    NAMESPACE = /(?<![\w$.])(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=\s*(?:app\.)?router\s*\.\s*namespace\s*\(\s*(['"`])([^'"`]+)\2/
    CALL      = /(?<![\w$.])((?:app\.)?[A-Za-z_$][\w$]*)\s*\.\s*(get|post|put|patch|delete|del|head|options|all|resources|redirect)\s*\(/

    # `path`, when given, lets a path constant come from a relative import.
    def extract(content : String, path : String? = nil) : Array(Route)
      code = JSRouteExtractor.strip_js_comments(content)
      visible = JSLiteralScanner.blank_literals(code)
      constants = path ? JSRouteExtractor.file_string_constants(path, code) : JSRouteExtractor.string_constants(code)
      prefixes = {"router" => "", "app.router" => "", "app" => ""}
      code.scan(NAMESPACE) do |m|
        prefixes[m[1]] = m[3] unless visible.to_slice[m.byte_begin(0)] == ' '.ord.to_u8
      end

      routes = [] of Route
      # Byte offsets throughout: char-indexed matching and slicing rescan
      # the file per route once it holds one non-ASCII char.
      offsets = JSRouteExtractor::ByteOffsets.new(code)
      visible.scan(CALL) do |m|
        prefix = prefixes[m[1]]? || next
        open = m.byte_end(0) - 1
        close = JSLiteralScanner.find_matching_paren_at_byte(code, open) || next
        args = TopLevelSplit.split(code.byte_slice(open + 1, close - open - 1), ',', TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
        args.pop if args.last? == "" # trailing comma
        next if args.size < 2

        # `redirect(source, destination, status)` is koa-router's own and
        # never takes a route name.
        named = m[2] != "redirect" && args.size >= 3 && path_arg(args[1], constants)
        route_path = path_arg(named ? args[1] : args[0], constants) || next
        next unless route_path.starts_with?('/')

        routes << Route.new(m[2], URLPath.join(prefix, route_path), args.last, offsets.line(m.byte_begin(0)))
      end
      routes
    end

    private def path_arg(arg : String, constants : Hash(String, String)) : String?
      string_literal(arg) || constant_path(arg, constants)
    end

    # A path built from string constants: `PATH`, `${prefix}/users` or
    # `prefix + '/users'`. Nil unless every part resolves.
    private def constant_path(arg : String, constants : Hash(String, String)) : String?
      arg = arg.strip
      if arg.size >= 2 && arg[0] == '`' && arg[-1] == '`'
        value = JSRouteExtractor.resolve_template(arg[1...-1], constants)
        return value unless value.includes?("${") || value.includes?('`')
        return
      end
      parts = TopLevelSplit.split(arg, '+', TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
      values = parts.map { |part| string_literal(part.strip) || constants[part.strip]? || return }
      values.join
    end

    # The value of a plain quoted string (no template interpolation).
    def string_literal(arg : String) : String?
      return if arg.size < 2
      quote = arg[0]
      return unless quote.in?('\'', '"', '`') && arg[-1] == quote
      value = arg[1...-1]
      value unless value.includes?(quote) || (quote == '`' && value.includes?("${"))
    end
  end
end
