module Noir
  module URLPath
    # Query keys follow the question mark, whereas route syntax also uses
    # question marks in optional parameters and regex groups.
    TAG_QUERY_START = /\?(?=[a-z0-9_.%~-]+(?:\[\])?(?:=|&|\z))/i

    def self.route_pattern(url : String) : String
      path = url.partition('#')[0]
      if query = path.index(TAG_QUERY_START)
        path = path[0...query]
      end
      path
    end

    def self.tag_path(url : String) : String
      route_pattern(url).downcase
        .sub(/\A(?:https?|wss?):\/\/[^\/]*/, "")
        .sub(/\A[a-z][a-z0-9+.-]*:\/\//, "")
    end

    # Join two URL path segments without introducing double slashes.
    #
    # This method is designed for joining route prefixes and paths in web frameworks.
    # It handles the common cases of trailing/leading slashes to produce clean URLs.
    #
    # Behavior:
    # - If parent is empty, returns child as-is
    # - If child is empty, returns parent as-is
    # - If both have slashes at the join point, one is removed
    # - If neither has a slash at the join point, one is added
    #
    # Examples:
    #   URLPath.join("/api", "/users")  # => "/api/users"
    #   URLPath.join("/api/", "/users") # => "/api/users"
    #   URLPath.join("/api", "users")   # => "/api/users"
    #   URLPath.join("", "/users")      # => "/users"
    #   URLPath.join("/api", "")        # => "/api"
    #   URLPath.join("/api", "/")       # => "/api/"
    #
    # Note: This does not normalize multiple consecutive slashes within paths.
    # For example, URLPath.join("/api//v1", "users") produces "/api//v1/users".
    def self.join(parent : String, child : String) : String
      return child if parent.empty?
      return parent if child.empty?

      if parent.ends_with?("/") && child.starts_with?("/")
        "#{parent[0..-2]}#{child}"
      elsif !parent.ends_with?("/") && !child.starts_with?("/")
        "#{parent}/#{child}"
      else
        "#{parent}#{child}"
      end
    end

    # Join two URL path segments, collapsing *every* slash at the seam to
    # exactly one.
    #
    # Seven route extractors had this open-coded, byte for byte: the JVM DSL
    # ones (http4k, JAX-RS, Micronaut, the shared lambda-DSL extractor),
    # AdonisJS, Elysia, and the Scala Play analyzer.
    #
    # It is deliberately NOT `join`, and the two are not interchangeable —
    # `join` removes at most one slash and keeps a trailing one:
    #
    #   join("/api//", "/users")  # => "/api//users"
    #   join_trimmed(...)         # => "/api/users"
    #
    #   join("/api/", "")         # => "/api/"
    #   join_trimmed("/api/", "") # => "/api"
    #
    # Use this where a framework's prefix stack can contribute repeated or
    # trailing slashes that must not survive into the emitted URL; use `join`
    # where the segments are already normalised and a trailing slash is
    # meaningful.
    #
    # It used to return the raw `prefix.rstrip('/')` for an empty suffix,
    # which turns a root-mounted prefix into the empty string:
    # `join_trimmed("/", "")` was `""`, so a JAX-RS resource with
    # `@Path("/")` on the class and a bare `@GET` on the method emitted an
    # endpoint with no URL — and `EndpointOptimizer#optimize_endpoints`
    # silently skips those, so the route vanished from every output format.
    # Closing that hole makes this rule identical to `join_absorbing`'s, so
    # it delegates rather than carrying a second copy that can drift; the
    # two names are kept because the call sites read differently (a prefix
    # stack that must not leak slashes vs. Spring's mapping composition).
    def self.join_trimmed(prefix : String, suffix : String) : String
      join_absorbing(prefix, suffix)
    end

    # Spring's mapping-composition rule, shared by the Java and Kotlin
    # tree-sitter route extractors (which carried byte-identical copies):
    # a bare method mapping (`@GetMapping` with no path arg) on a class
    # mapped to `/api/article` resolves to `/api/article` — the empty
    # segment is absorbed, not turned into `/api/article/`. An explicit
    # `@GetMapping("/")` still carries its own `/` segment and falls
    # through to the seam join. Only an all-slash class prefix
    # (`@RequestMapping("/")`) keeps the root `/`.
    #
    # This is also what `join_trimmed` resolves to — the JVM/JS prefix-stack
    # rule and Spring's composition rule agree on every input once the
    # root-`/` restore below is in place. `join_absorbing` is the
    # implementation of record; see `join_trimmed` for why both names exist.
    def self.join_absorbing(prefix : String, path : String) : String
      return path if prefix.empty?
      if path.empty?
        trimmed = prefix.rstrip('/')
        return trimmed.empty? ? "/" : trimmed
      end
      "#{prefix.rstrip('/')}/#{path.lstrip('/')}"
    end

    # `join_absorbing` plus the guarantee that the result is a rooted URL
    # path: never empty, always leading-`/`.
    #
    # This is the rule Spring's servlet container applies when it composes
    # `server.servlet.context-path` with a controller's resolved mapping.
    # Both sides can legitimately be empty — the Java and Kotlin route
    # extractors default an unmapped class or a bare `@GetMapping` to `""`
    # (see `paths = [""] if paths.empty?`) — and the container serves that
    # as `/`, not as the empty string.
    #
    # Spring used to reach `File.join` for this, via a top-level
    # `join_paths` that unqualified calls fell through to. `File.join`
    # gets the empty cases right but three others wrong, which is what
    # this method exists to fix:
    #
    #   ("", "")          File.join "/"        join_rooted "/"
    #   ("/", "")         File.join "/"        join_rooted "/"
    #   ("", "users")     File.join "users"    join_rooted "/users"
    #   ("/api", "")      File.join "/api/"    join_rooted "/api"
    #   ("/api//", "/u")  File.join "/api//u"  join_rooted "/api/u"
    #
    # `join_trimmed` and `join_absorbing` are NOT substitutes: both return
    # `""` for `("", "")`, which would emit an endpoint with an empty URL.
    # `File.join` is also platform-dependent (`Path` uses the native
    # separator), so on Windows it composed `"/api\users"`.
    def self.join_rooted(prefix : String, path : String) : String
      joined = join_absorbing(prefix, path)
      return "/" if joined.empty?
      joined.starts_with?('/') ? joined : "/#{joined}"
    end

    # Variadic absolute join: drop empty segments, trim one trailing and
    # every leading slash from each, and guarantee a rooted result.
    #
    # Lived in `src/utils/utils.cr` as a top-level `join_path` — a URL
    # routine in the generic utils file, one `grep join_path` away from
    # being mistaken for any of the methods above. It is not expressible
    # as a fold of them: `absolute_join("api/", "/v1/")` is `"/api/v1"`
    # where folding `join_rooted` gives `"/api/v1/"`, because the trailing
    # slash is trimmed per segment rather than at the seam.
    #
    # Used by the Clojure analyzers, whose route DSLs compose bare
    # segments, and by Kotlin Spring's WebFlux path assembly.
    #
    # The trim runs *before* the reject: a segment that is only slashes
    # (`(context "/" ...)` in Compojure, an all-slash WebFlux prefix) is not
    # empty on entry but becomes empty once trimmed, and rejecting first left
    # it in the join as an empty component — `absolute_join("/api", "/",
    # "users")` produced `"/api//users"`. `collapse_path_slashes` hides that
    # for ordinary HTTP endpoints, but not for URLs that skip normalization
    # (`normalize_url_shape` returns early on `\/`, and `non_http?` endpoints
    # are never normalized at all).
    def self.absolute_join(*segments : String) : String
      path = segments
        .map(&.chomp("/").lstrip("/"))
        .reject(&.empty?)
        .join("/")

      path.starts_with?("/") ? path : "/#{path}"
    end

    # A whole-segment path placeholder in any framework's spelling: `{id}`,
    # `:id` (Express/Rails/Postman) or `<id>` / `<int:id>` (Flask/Django).
    # Constraints were stripped by `normalize_url_shape`, except a regex
    # router's (`{id:[0-9]+}`, `{sha:[a-f0-9]{7,64}}`), which still unifies
    # with a spec's `{id}`. An optional slot (`{id?}`: Laravel, ASP.NET) is the
    # slot a spec lists as `{id}`.
    WHOLE_SEGMENT_PLACEHOLDER_RE = %r{(?<=/)(?:\{([A-Za-z_]\w*)\??(?::(?:[^{}/]|\{[^{}/]*\})+)?\}|:([A-Za-z_]\w*)|<(?:([A-Za-z_]\w*):)?([A-Za-z_]\w*)>)(?=[/?#]|\z)}

    def self.unify_path_placeholders(url : String) : String
      return url unless url.includes?("/{") || url.includes?("/:") || url.includes?("/<")

      url.gsub(WHOLE_SEGMENT_PLACEHOLDER_RE, "{}")
    end

    # Parameter names in route order, using the same slots as the dedup key.
    def self.placeholder_names(url : String, path_names : Array(String)) : Array(String)
      url.scan(WHOLE_SEGMENT_PLACEHOLDER_RE).map do |match|
        # Frameworks use both <converter:name> and <name:converter>.
        # The independent report already identifies which name is a param.
        match[1]? || match[2]? || (path_names.includes?(match[4]) ? match[4] : match[3]? || match[4])
      end
    end

    # Routers whose `{name:regex}` constraint picks the route: chi,
    # gorilla/mux, Flight and Slim (FastRoute) route `/{type:issues}` /
    # `/{id:[0-9]+}` and `/{type:pulls}` / `/{name}` to different
    # handlers, and Laravel's `->where()` (written into the URL by its
    # analyzer) does the same; so the optimizer keeps the constraint for them
    # instead of collapsing both to `/{type}`. Elsewhere `{name:x}` is
    # usually a type converter (Iris `uint64`, ASP.NET `int`) and is
    # stripped as before; Starlette's `path` becomes the rest-of-path `{*p}`.
    REGEX_PLACEHOLDER_TECHS = Set{"go_chi", "go_mux", "php_flight", "php_laravel", "php_slim"}

    # Such a `{name:regex}` placeholder, the regex allowed one level of its
    # own braces (`{sha:[a-f0-9]{7,64}}`); `$1` is the name. An optional
    # Laravel parameter keeps its marker (`{page?:.*}`), which is not part of
    # the name. Path templates (OAS, Postman) carry only `{name}`.
    REGEX_PLACEHOLDER_RE = /\{([A-Za-z_][\w-]*)\??:(?:[^{}]|\{[^{}]*\})+\}/

    # Frameworks whose route syntax spells params `<name>` / `<type:name>` /
    # `<name:type>`. Anywhere else `<...>` is literal path text: Express
    # `/files/<id>` is not a param, and `/users/<script>alert(1)</script>`
    # must not become `{script}`. Shared by the optimizer's param pass and
    # the OAS path template. Crow's `<int>` is a type token the analyzer
    # already rewrote to `{paramN}`, so it is not in the set.
    ANGLE_PLACEHOLDER_TECHS = Set{
      "crystal_marten",
      "dart_shelf",
      "perl_mojolicious",
      "php_yii",
      "python_bottle",
      "python_django",
      "python_flask",
      "python_quart",
      "python_sanic",
      "r_plumber",
      "rust_rocket",
      "rust_salvo",
    }

    # Turn a regex route into the path it matches: drop a leading `^`, a
    # trailing `$` or `\Z`, and unescape `\.`. Analyzers call this only on
    # routes they know are regexes (Django `re_path`, nginx `location ~`,
    # Traefik `PathRegexp`, ...). A string route keeps a literal `^` or `$`.
    # A group around the whole anchored pattern (nginx `~ (^/a/(.+)$)`) is
    # read without it; one around an alternation is not.
    def self.strip_regex_anchors(pattern : String) : String
      pattern = pattern[1..-2] if pattern.starts_with?("(^") && whole_group?(pattern)
      pattern.lchop('^').sub(/(?:\$|\\Z)\z/, "").gsub("\\.", ".")
    end

    # True when a `|` outside any group splits the whole pattern.
    def self.top_level_alternation?(pattern : String) : Bool
      depth = 0
      escaped = false
      pattern.each_char do |ch|
        if escaped
          escaped = false
          next
        end
        case ch
        when '\\' then escaped = true
        when '('  then depth += 1
        when ')'  then depth -= 1
        when '|'  then return true if depth == 0
        end
      end
      false
    end

    private def self.whole_group?(pattern : String) : Bool
      depth = 0
      escaped = false
      pattern.each_char_with_index do |ch, i|
        if escaped
          escaped = false
          next
        end
        case ch
        when '\\' then escaped = true
        when '('  then depth += 1
        when '|'  then return false if depth == 1
        when ')'
          depth -= 1
          return i == pattern.size - 1 if depth == 0
        end
      end
      false
    end

    # True when a regex route is not a path anyone can request: pattern
    # syntax survives `strip_regex_anchors` (`/(a|b)/.*`, `/_?x`), or it is
    # neither anchored nor rooted (nginx `~ \.php$` matches any URI ending in
    # `.php`). `^/api/users$` and `.htaccess`'s `^old/page$` are paths. Pass
    # the pattern as written; a stripped path that starts with `/` gives the
    # same answer. Analyzers set `Endpoint#kind = "regex"` on these.
    def self.regex_route?(pattern : String) : Bool
      path = strip_regex_anchors(pattern)
      path.matches?(/[()\[\]|*+?\\^$]/) || !(pattern.starts_with?('^') || path.starts_with?('/'))
    end
  end
end

require "./url_path/route_patterns"
