require "../../../models/analyzer"
require "../../../miniparsers/csharp_type_extractor"
require "../../../miniparsers/csharp_attribute_routes"
require "./common"

module Analyzer::CSharp
  class AspNetCoreMvc < Analyzer
    analyzer_for "cs_aspnet_core_mvc"

    include Common

    DEFAULT_ROUTE = "{controller=Home}/{action=Index}/{id?}"
    # The area route every MVC template ships: what serves an `[Area]`
    # controller when the scan shows no route that reaches its area.
    DEFAULT_AREA_ROUTE = "{area:exists}/{controller=Home}/{action=Index}/{id?}"
    DEFAULT_PATTERNS   = [ConventionalRoute.new(DEFAULT_ROUTE), ConventionalRoute.new(DEFAULT_AREA_ROUTE)]

    TAGGER                       = "aspnet_core_mvc_analyzer"
    UNRESOLVED_ROUTE_DESCRIPTION = "Route template is a constant the analyzer cannot read; reported at the controller route"

    # Route value names are case-insensitive (`{Controller=Home}`).
    CONTROLLER_PLACEHOLDER_RE = /\{controller[=:?}]/i
    ACTION_PLACEHOLDER_RE     = /\{action[=:?}]/i
    AREA_PLACEHOLDER_RE       = /\{area[=:?}]/i
    DEFAULTABLE_SEGMENT_RE    = /\A\{(\w+)(?:=([^{}]+))?\}\z/
    OPTIONAL_SEGMENT_RE       = /\A\{(\w+)(?::[^{}]+)?\?\}\z/

    # A conventional route template plus the `controller`/`action`/`area` its
    # `defaults` pin. A template without a `{controller}`/`{action}`
    # placeholder (`blog/{slug}` + `new { controller = "Blog", action =
    # "Show" }`) reaches only the pinned action, never every action.
    #
    # When a needed pin can't be read statically (`action = Actions.About`),
    # the template is `standalone?`: reported once from its declaration
    # rather than attached to a guessed action or dropped.
    record ConventionalRoute, pattern : String, controller : String? = nil, action : String? = nil,
      unreadable_pin : Bool = false, file : String = "", line : Int32 = 0, area : String? = nil do
      def applies_to?(controller_name : String, action_name : String, controller_area : String? = nil) : Bool
        return false if standalone?
        reaches_area?(controller_area) &&
          reaches?(CONTROLLER_PLACEHOLDER_RE, controller, controller_name) &&
          reaches?(ACTION_PLACEHOLDER_RE, action, action_name)
      end

      def standalone? : Bool
        unreadable_pin &&
          ((controller.nil? && !pattern.matches?(CONTROLLER_PLACEHOLDER_RE)) ||
            (action.nil? && !pattern.matches?(ACTION_PLACEHOLDER_RE)))
      end

      # Reaches every action of every controller it can reach at all.
      def catch_all? : Bool
        pattern.matches?(CONTROLLER_PLACEHOLDER_RE) && pattern.matches?(ACTION_PLACEHOLDER_RE)
      end

      # An `[Area]` controller carries a required `area` route value: only a
      # route that supplies one (an `{area}` placeholder, an `area` default,
      # `MapAreaControllerRoute`) reaches it, and such a route reaches
      # nothing outside an area.
      def reaches_area?(controller_area : String?) : Bool
        if pinned = area
          !controller_area.nil? && pinned.compare(controller_area, case_insensitive: true) == 0
        elsif pattern.matches?(AREA_PLACEHOLDER_RE)
          !controller_area.nil?
        else
          controller_area.nil?
        end
      end

      # Only declared routes establish which default values the application uses.
      # Omitted segments form a suffix, and a controller or action can only
      # be omitted when its default selects the same handler.
      def each_shortened_pattern(controller_name : String, action_name : String, &)
        return if file.empty?

        segments = pattern.strip.lchop("~/").rstrip('/').split('/')
        shortened = false
        while segment = segments.pop?
          if slot = segment.match(DEFAULTABLE_SEGMENT_RE)
            default = slot[2]?
            name, default = case slot[1].downcase
                            when "controller" then {controller_name, controller || default}
                            when "action"     then {action_name, action || default}
                            when "area"       then {nil, nil}
                            else                   {nil, default}
                            end
            break unless default
            if name
              break unless default.compare(name, case_insensitive: true) == 0
              shortened = true
            end
          else
            optional = segment.match(OPTIONAL_SEGMENT_RE)
            break if optional.nil? || optional[1].downcase.in?("controller", "action", "area")
          end
          yield segments.join('/') if shortened
        end
      end

      private def reaches?(placeholder : Regex, pinned : String?, name : String) : Bool
        return true if pattern.matches?(placeholder)
        !pinned.nil? && pinned.compare(name, case_insensitive: true) == 0
      end
    end

    @type_namespaces = Hash(Noir::CSharpType, String).new
    @type_files = Hash(Noir::CSharpType, String).new
    @closed_scopes = Set(String).new
    @unread_route = false
    @convention_prefixes = Hash(String, String).new

    def analyze
      include_callee = callees_needed?
      project_roots = Common.project_roots(get_files_by_extension(".csproj"))
      route_patterns_by_scope = load_route_patterns_by_scope(project_roots)
      @convention_prefixes = load_convention_prefixes(project_roots)
      load_attribute_routes(project_roots)
      analyze_controllers(route_patterns_by_scope, project_roots, include_callee)
      route_patterns_by_scope.each_value do |patterns|
        patterns.each { |pattern| emit_standalone_route(pattern) if pattern.standalone? }
      end
      @result
    end

    private def emit_standalone_route(pattern : ConventionalRoute)
      route = normalize_route(Noir::URLPath.bind_optional_slots(pattern.pattern, [] of String))
      endpoint = Endpoint.new(route, "GET", Details.new(PathInfo.new(pattern.file, pattern.line)))
      align_params_with_route([] of Param, route).each { |param| endpoint.params << param }
      @result << endpoint
    end

    # Conventional routing is declared per project, so scope the collected
    # `MapControllerRoute` templates to the `.csproj` directory that owns the
    # declaring `Program.cs`/`Startup.cs`, falling back to the configured scan
    # base for files outside any project.
    #
    # Keying on the scan base alone cross-products every template in a
    # solution with every controller in it: dotnet/aspnetcore, scanned as one
    # project, produced routes like
    # `/ConventionalTransformerRoute/{controller}/Login` by applying one
    # sample's template to another sample's controller — 138 of its 738
    # `cs_aspnet_core_mvc` endpoints were such phantoms.
    private def route_scope_for(file : String, project_roots : Array(String)) : String
      Common.project_root_for(file, project_roots) || configured_base_for(file)
    end

    private def extract_params_from_block(block : String) : Array(Param)
      params = [] of Param
      query_regex = /Request\.Query\["([^"]+)"\]/
      header_regex = /Request\.Headers\["([^"]+)"\]/
      cookie_regex = /Request\.Cookies\["([^"]+)"\]/
      form_regex = /Request\.Form\["([^"]+)"\]/
      collection_lookup_regex = /Request\s*\.\s*(Query|Headers|Cookies|Form)\s*\.\s*(?:TryGetValue|GetValueOrDefault)\s*\(\s*"([^"]+)"/
      json_property_regex = /GetProperty\s*\(\s*"([^"]+)"\s*\)/

      block.scan(query_regex) do |match|
        key = match[1]? || match[0]
        params << Param.new(key, "", "query") if key && !key.empty?
      end
      block.scan(header_regex) do |match|
        key = match[1]? || match[0]
        params << Param.new(key, "", "header") if key && !key.empty?
      end
      block.scan(cookie_regex) do |match|
        key = match[1]? || match[0]
        params << Param.new(key, "", "cookie") if key && !key.empty?
      end
      block.scan(form_regex) do |match|
        key = match[1]? || match[0]
        params << Param.new(key, "", "form") if key && !key.empty?
      end
      if block.includes?("TryGetValue") || block.includes?("GetValueOrDefault")
        block.scan(collection_lookup_regex) do |match|
          key = match[2]
          param_type = case match[1]
                       when "Query"   then "query"
                       when "Headers" then "header"
                       when "Cookies" then "cookie"
                       else                "form"
                       end
          params << Param.new(key, "", param_type) unless key.empty?
        end
      end
      block.scan(json_property_regex) do |match|
        key = match[1]? || match[0]
        params << Param.new(key, "", "json") if key && !key.empty?
      end

      params.uniq { |param| {param.name, param.param_type} }
    end

    # Conventional routes are declared wherever the app registers them:
    # `Program.cs`/`Startup.cs`, but also an extension method or a route
    # provider class (`IRouteProvider.RegisterRoutes(IEndpointRouteBuilder
    # builder)`) the host calls. Every non-test `.cs` file that calls
    # `Map*ControllerRoute` is read.
    #
    # A project whose host file declares routes owns its routing table: what
    # it declares is all that reaches its controllers. A project that only
    # contributes routes from a library-style file (a plugin's route
    # provider) is mounted into a host the scan cannot tie it to, so its
    # controllers keep the default route next to their pinned templates.
    # Outside such a table, `[Area]` controllers that no catch-all route
    # reaches get the standard area route instead (`area_patterns`); inside
    # one they are unreachable, and reported only at their attribute routes.
    private def load_route_patterns_by_scope(project_roots : Array(String)) : Hash(String, Array(ConventionalRoute))
      patterns_by_scope = Hash(String, Array(ConventionalRoute)).new do |hash, key|
        hash[key] = [] of ConventionalRoute
      end
      hosted = Set(String).new
      unread = Set(String).new

      get_files_by_extension(".cs").each do |file|
        base = File.basename(file).downcase
        host = base == "program.cs" || base == "startup.cs"
        content = read_file_content(file)
        next unless content.includes?("ControllerRoute")
        next if !host && Common.csharp_test_path?(base_relative_path(file))
        next if !host && Common.aspnet_framework_source?(content)
        scope = route_scope_for(file, project_roots)
        @unread_route = false
        patterns = extract_route_patterns(content, file)
        hosted << scope if host && !patterns.empty?
        unread << scope if @unread_route
        patterns_by_scope[scope].concat(patterns)
      rescue e
        logger.debug "Failed to read #{file}: #{e.message}"
      end

      @base_paths.each { |base_path| patterns_by_scope[base_path] }

      # A table with a call the analyzer could not read may hold the area route.
      @closed_scopes = hosted - unread
      patterns_by_scope.each do |scope, patterns|
        unless hosted.includes?(scope) || patterns.any? { |pattern| pattern.catch_all? && pattern.reaches_area?(nil) }
          patterns << ConventionalRoute.new(DEFAULT_ROUTE)
        end
        patterns_by_scope[scope] = patterns.uniq
      end

      patterns_by_scope
    end

    # An `IApplicationModelConvention` that combines a constant
    # `RouteAttribute` with every controller selector, registered with
    # `Conventions.Add(new ApiRoutePrefixConvention("api"))`: its prefix leads
    # every attribute route of the project. The template is the class's own
    # `new RouteAttribute("api")` literal, else the registration's first
    # argument (`"api"` or `new RouteAttribute("api")`).
    CONVENTION_CLASS_RE    = /\bclass\s+(\w+)[^{;]*\bIApplicationModelConvention\b/
    CONVENTION_ADD_RE      = /\bConventions\s*\.\s*(?:Add|Insert)\s*\(\s*(?:\d+\s*,\s*)?new\s+(\w+)\s*\(\s*(?:new\s+(?:\w+\.)*RouteAttribute\s*\(\s*)?(?:@?"([^"]*)")?/
    ROUTE_ATTRIBUTE_NEW_RE = /\bnew\s+(?:\w+\.)*RouteAttribute\s*\(\s*(?:@?"([^"]*)")?/

    private def load_convention_prefixes(project_roots : Array(String)) : Hash(String, String)
      classes = Hash(String, String?).new
      adds = [] of Tuple(String, String, String?)
      get_files_by_extension(".cs").each do |file|
        content = read_file_content(file)
        next unless content.includes?("Conventions") || content.includes?("IApplicationModelConvention")
        next if Common.csharp_test_path?(base_relative_path(file))
        code = Noir::CSharpLexer.new(content).code_source
        if (decl = code.match(CONVENTION_CLASS_RE)) && code.includes?("CombineAttributeRouteModel")
          classes[decl[1]] = code.match(ROUTE_ATTRIBUTE_NEW_RE).try(&.[1]?)
        end
        code.scan(CONVENTION_ADD_RE) { |m| adds << {route_scope_for(file, project_roots), m[1], m[2]?} }
      rescue e
        logger.debug "Failed to read #{file}: #{e.message}"
      end

      prefixes = Hash(String, String).new
      adds.each do |scope, name, arg|
        next unless classes.has_key?(name)
        prefix = (classes[name] || arg).try(&.strip('/')).presence
        prefixes[scope] = prefix if prefix
      end
      prefixes
    end

    # `CombineAttributeRouteModel(prefix, route)`: an absolute route (`/x`,
    # `~/x`) stays as it is; `[Route("")]`, kept as `/`, is the prefix itself.
    # The prefix applies only to controllers with their own `[Route]`.
    private def prefixed_class_routes(routes : Array(ClassRoute), prefix : String?) : Array(ClassRoute)
      return routes unless prefix
      routes.map do |route, unread|
        if route == "/"
          {prefix, unread}
        elsif route.starts_with?('/') || route.starts_with?("~/")
          {route, unread}
        else
          {"#{prefix}/#{route}", unread}
        end
      end
    end

    # The routes that reach an `[Area]` controller: the scope's own, plus
    # the standard area route when none of them is a catch-all for its area.
    private def area_patterns(patterns : Array(ConventionalRoute), area : String?) : Array(ConventionalRoute)
      return patterns unless area
      return patterns if patterns.any? { |pattern| pattern.catch_all? && pattern.reaches_area?(area) }
      patterns + [ConventionalRoute.new(DEFAULT_AREA_ROUTE)]
    end

    ROUTE_CALL_RE = /\bMap(Area)?ControllerRoute\s*\(|\bMapDefaultControllerRoute\s*\(/

    # Every `Map[Area]ControllerRoute(...)` call, named or positional
    # (`(name, pattern, defaults, …)`, `(name, areaName, pattern, defaults,
    # …)`), whose template can be read; `MapDefaultControllerRoute()` is the
    # default template.
    private def extract_route_patterns(content : String, file : String) : Array(ConventionalRoute)
      patterns = [] of ConventionalRoute
      lexer = Noir::CSharpLexer.new(content)
      code = lexer.code_source
      masked = lexer.masked_source

      masked.scan(ROUTE_CALL_RE) do |match|
        if match[0].starts_with?("MapDefault")
          patterns << ConventionalRoute.new(DEFAULT_ROUTE, file: file)
          next
        end
        open = match.end(0) - 1
        close = lexer.matching_delimiter(open) || next
        line = content[0, match.begin(0)].count('\n') + 1
        before = code[0, match.begin(0)]
        positional = match[1]? ? %w[name areaName pattern defaults] : %w[name pattern defaults]
        args = Hash(String, String).new
        top_level_args(code[open + 1...close], masked[open + 1...close]).each_with_index do |arg, index|
          if named = arg.match(/\A\s*([A-Za-z_]\w*)\s*:(?!:)/)
            args[named[1]] = arg[named.end(0)..]
          elsif key = positional[index]?
            args[key] = arg
          end
        end

        unless pattern = args["pattern"]?.try { |expr| csharp_string_value(expr, file, before) }
          @unread_route = true
          next
        end
        defaults = defaults_object(args["defaults"]?, file, before)
        unreadable = defaults.nil?
        defaults ||= Hash(String, String?).new
        area = if area_arg = args["areaName"]?
                 csharp_string_value(area_arg, file, before) || (@unread_route = true; next)
               else
                 defaults["area"]?
               end
        if defaults.has_key?("area") && area.nil?
          @unread_route = true
          next
        end
        controller = defaults["controller"]?
        action = defaults["action"]?
        unreadable ||= (defaults.has_key?("controller") && controller.nil?) || (defaults.has_key?("action") && action.nil?)
        patterns << ConventionalRoute.new(pattern, controller, action, unreadable, file, line, area)
      end

      patterns
    end

    # `code` split at the commas `masked` (its string-blanked twin) shows
    # outside any bracket.
    private def top_level_args(code : String, masked : String) : Array(String)
      args = [] of String
      depth = 0
      start = 0
      masked.each_char_with_index do |char, i|
        case char
        when '(', '[', '{' then depth += 1
        when ')', ']', '}' then depth -= 1
        when ','
          next unless depth == 0
          args << code[start...i]
          start = i + 1
        end
      end
      args << code[start..] unless code[start..].blank?
      args
    end

    # The members of a `defaults: new { controller = "Home", … }` object,
    # each nil when its value cannot be read; nil for a `defaults` argument
    # that is not an anonymous object (a variable, a dictionary).
    private def defaults_object(expr : String?, file : String, before : String) : Hash(String, String?)?
      values = Hash(String, String?).new
      return values unless expr
      body = expr.strip.match(/\Anew\s*\{(.*)\}\z/m) || return
      body[1].split(',').each do |member|
        next unless m = member.match(/\A\s*@?([A-Za-z_]\w*)\s*=(.*)\z/m)
        values[m[1].downcase] = csharp_string_value(m[2], file, before)
      end
      values
    end

    # Discovery reads the whole solution, so the gate in front of `CSharpLexer`
    # decides what the analyzer costs: bitwarden/server ships 5,512 `.cs` files
    # and 277 controllers, and lexing all of them is a 5-6x scan.
    #
    # Every intrinsic controller marker is visible in the declaring source —
    # the `*Controller` name suffix, `[Controller]`/`[ApiController]`, and the
    # `Controller`/`ControllerBase` framework bases. Those files are lexed
    # up front. A type can still inherit a marker from a local base
    # (`class Users : BaseApiEndpoint`), so the files that name one of the
    # marked types are pulled in afterwards, and those that never spell
    # `Controller` at all only have to be checked against marked names that
    # do not spell it either — in practice none, so the bulk of a solution is
    # never read past the substring test.
    CONTROLLER_MARKER          = "Controller"
    FRAMEWORK_CONTROLLER_BASES = {"Controller", "ControllerBase"}
    CONTROLLER_SUFFIX_RE       = /Controller$/i
    CONTROLLER_MARKER_RE       = /Controller/
    CONTROLLER_DECLARATION_RE  = /\bclass\s+\w*Controller\b|[\[,]\s*(?:global::)?(?:\w+\.)*(?:Api)?Controller(?:Attribute)?\s*[\]\(,]|:\s*(?:global::)?(?:\w+\.)*Controller(?:Base)?\b/
    # Only a class with a base list can inherit a marker it does not declare.
    DERIVED_CLASS_RE = /\bclass\s+\w+[^{};:]*:/

    private def analyze_controllers(route_patterns_by_scope : Hash(String, Array(ConventionalRoute)),
                                    project_roots : Array(String), include_callee : Bool)
      queue = [] of String  # declares an intrinsic marker — lex now
      marked = [] of String # mentions `Controller`; may derive from a marked type
      plain = [] of String  # never mentions it; only a marker-free base can reach it
      get_files_by_extension(".cs").each do |file|
        next if Common.csharp_test_path?(base_relative_path(file))
        source = file_source(file)
        # `Controller` gates the expensive test: an intrinsic marker always
        # contains it, so a file without it can only ever be reached through a
        # marker-free base, and most of a solution stops here.
        if source.matches?(CONTROLLER_MARKER_RE)
          if source.matches?(CONTROLLER_DECLARATION_RE)
            queue << file
            next
          end
          marked << file if source.matches?(DERIVED_CLASS_RE)
        elsif source.matches?(DERIVED_CLASS_RE)
          plain << file
        end
      end

      types_by_scope = Hash(String, Array(Tuple(String, Noir::CSharpType))).new do |hash, key|
        hash[key] = [] of Tuple(String, Noir::CSharpType)
      end
      extracted = Set(String).new
      all_types = [] of Noir::CSharpType
      class_routes = Hash(Noir::CSharpType, ClassRoutes).new

      until queue.empty?
        queue.each do |file|
          next unless extracted.add?(file)
          lexer = file_lexer(file)
          next unless lexer
          next if Common.aspnet_framework_source?(lexer.code_source)
          scope = route_scope_for(file, project_roots)
          Noir::CSharpTypeExtractor.extract(lexer).each do |type|
            @type_namespaces[type] = type.decl.namespace
            @type_files[type] = file
            types_by_scope[scope] << {file, type}
            all_types << type
            class_routes[type] = class_header_routes(lexer, type, file)
          end
        end

        queue = [] of String
        names = marker_base_names(all_types)
        next if names.empty?
        queue.concat(take_files_naming(marked, names))
        queue.concat(take_files_naming(plain, names.reject(&.includes?(CONTROLLER_MARKER))))
      end

      # Selected controllers grouped by file so a file holding several of them
      # is lexed once, not once per class.
      selected = Hash(String, Array(Tuple(Noir::CSharpType, Array(ConventionalRoute), ClassRoutes, Array(Noir::CSharpType), Bool))).new do |hash, key|
        hash[key] = [] of Tuple(Noir::CSharpType, Array(ConventionalRoute), ClassRoutes, Array(Noir::CSharpType), Bool)
      end
      # A base class may live in another project of the solution
      # (`Squidex.Web`'s `ApiController`): names the scope does not declare
      # fall back to the solution-wide declarations.
      everywhere = Hash(String, Array(Noir::CSharpType)).new
      all_types.each { |type| (everywhere[type.name] ||= [] of Noir::CSharpType) << type }
      types_by_scope.each do |scope, entries|
        local = Hash(String, Array(Noir::CSharpType)).new
        entries.each { |_, type| (local[type.name] ||= [] of Noir::CSharpType) << type }
        index = everywhere.merge(local)
        route_patterns = route_patterns_by_scope[scope]? || DEFAULT_PATTERNS
        entries.each do |file, type|
          # A `partial` controller splits its modifiers, base list and
          # attributes across files: only one part carries `public class
          # FooController : ControllerBase`, the rest are bare `partial class
          # FooController`. Decide on the union, then analyze this part.
          parts = declaration_parts(type, index)
          modifiers = parts.flat_map(&.modifiers)
          next unless modifiers.includes?("public")
          next if parts.any?(&.generic) || modifiers.includes?("abstract") || modifiers.includes?("static")
          attributes = controller_attributes(parts, index)
          next if attributes.includes?("NonController")
          next unless CONTROLLER_SUFFIX_RE.matches?(type.name) ||
                      attributes.includes?("Controller") || attributes.includes?("ApiController")
          routes = inherited_class_routes(parts, index, class_routes)
          routes = {prefixed_class_routes(routes[0], @convention_prefixes[scope]?), routes[1]}
          patterns = @closed_scopes.includes?(scope) ? route_patterns : area_patterns(route_patterns, routes[1])
          selected[file] << {type, patterns, routes, ancestor_types(parts, index), attributes.includes?("ApiController")}
        end
      end

      lexers = Hash(String, Noir::CSharpLexer).new
      selected.each do |file, controllers|
        lexer = file_lexer(file)
        next unless lexer
        controllers.each do |type, route_patterns, routes, ancestors, api_controller|
          analyze_controller(file, lexer, type, route_patterns, routes, include_callee, api_controller)
          next if ancestors.empty?
          # ASP.NET builds an action from every public method a controller
          # inherits, and a CRUD base (`RestController<T>`) is where most of
          # a project's attributed actions live. One the controller redeclares
          # (`override`, `new`, an overload) is the controller's own.
          declared = declared_method_names(type, file)
          ancestors.each do |ancestor|
            ancestor_file = @type_files[ancestor]? || next
            ancestor_lexer = ancestor_file == file ? lexer : (lexers[ancestor_file] ||= file_lexer(ancestor_file) || next)
            analyze_controller(ancestor_file, ancestor_lexer, ancestor, route_patterns, routes, include_callee, api_controller, owner: type, owner_path: PathInfo.new(file, type.start_line + type.header.count('\n') + 1), skip: declared)
            declared = declared | declared_method_names(ancestor, ancestor_file)
          end
        end
      end
    end

    # Local base classes of a controller, nearest first.
    private def ancestor_types(parts : Array(Noir::CSharpType), index : Hash(String, Array(Noir::CSharpType))) : Array(Noir::CSharpType)
      found = [] of Noir::CSharpType
      seen = Set(String).new
      current = parts
      while base = current.compact_map(&.base_name).first?
        break unless seen.add?(base)
        candidates = index[base]?.try { |declared| pick_base(declared, current.first) }
        break if candidates.nil? || candidates.empty? || !one_declaration?(candidates)
        found.concat(candidates)
        current = candidates
      end
      found
    end

    # Names of the public methods a class declares, less the `override`s
    # without routing attributes: those keep the overridden action's
    # routing (`[Http*]`/`[Route]` are inherited), so it is reported.
    private def declared_method_names(type : Noir::CSharpType, file : String) : Set(String)
      scope = route_scope_for(file, @project_roots)
      type.decl.methods.select do |method|
        next false unless method.public? && method.type_params.nil?
        next true unless method.modifiers.includes?("override")
        action = action_attributes(method.attributes, scope, file)
        action.explicit || action.non_action || !action.renamed.nil?
      end.map(&.name).to_set
    end

    # Moves the files naming one of `names` out of `pool` and returns them.
    private def take_files_naming(pool : Array(String), names : Array(String)) : Array(String)
      return [] of String if pool.empty? || names.empty?
      referenced = Regex.union(names.map { |name| /\b#{Regex.escape(name)}\b/ })
      hits = [] of String
      keep = [] of String
      pool.each do |file|
        if file_source(file).matches?(referenced)
          hits << file
        else
          keep << file
        end
      end
      pool.replace(keep)
      hits
    end

    private def file_source(file : String) : String
      read_file_content(file)
    rescue e
      logger.debug "Failed to read #{file}: #{e.message}"
      ""
    end

    private def file_lexer(file : String) : Noir::CSharpLexer?
      Noir::CSharpLexer.new(read_file_content(file))
    rescue e
      logger.debug "Failed to read #{file}: #{e.message}"
      nil
    end

    # Names whose subclasses inherit a controller marker. The `*Controller`
    # name suffix is deliberately absent: ASP.NET Core reads it off the
    # candidate type itself, never off a base (`class Unmarked :
    # UnmarkedController` is not a controller).
    private def marker_base_names(types : Array(Noir::CSharpType)) : Array(String)
      names = Set(String).new
      types.each do |type|
        base = type.base_name
        names << type.name if type.attributes.includes?("Controller") ||
                              type.attributes.includes?("ApiController") ||
                              (base && FRAMEWORK_CONTROLLER_BASES.includes?(base))
      end
      loop do
        added = false
        types.each do |type|
          next if names.includes?(type.name)
          base = type.base_name
          next unless base && names.includes?(base)
          names << type.name
          added = true
        end
        break unless added
      end
      names.to_a
    end

    # The parts of one `partial` declaration, or just the type itself. Parts
    # are matched by simple name within one namespace, so only `partial`
    # types are grouped: two unrelated `Helper` classes in different
    # namespaces must not merge, nor a public `partial class
    # CustomerController` with an admin area's namesake.
    private def declaration_parts(type : Noir::CSharpType,
                                  index : Hash(String, Array(Noir::CSharpType))) : Array(Noir::CSharpType)
      return [type] unless type.modifiers.includes?("partial")
      namespace = @type_namespaces[type]?
      parts = (index[type.name]? || [type]).select { |part| part.modifiers.includes?("partial") && @type_namespaces[part]? == namespace }
      parts.empty? ? [type] : parts
    end

    USING_DIRECTIVE_RE = /^\s*using\s+([\w.]+)\s*;/m

    # Several projects may declare the same base name: keep the declarations
    # C# name lookup reaches first from the deriving type's file (its
    # namespace and parents, then its `using` directives). Still ambiguous:
    # all of them, which `one_declaration?` refuses, so no prefix is inherited.
    private def pick_base(candidates : Array(Noir::CSharpType), part : Noir::CSharpType) : Array(Noir::CSharpType)
      return candidates if one_declaration?(candidates)
      segments = (@type_namespaces[part]? || "").split('.')
      scopes = (1..segments.size).map { |n| segments[0, segments.size - n + 1].join('.') }
      @type_files[part]?.try { |file| read_file_content(file).scan(USING_DIRECTIVE_RE) { |m| scopes << m[1] } }
      scopes.each do |scope|
        found = candidates.select { |candidate| @type_namespaces[candidate]? == scope }
        return found if !found.empty? && one_declaration?(found)
      end
      candidates
    end

    # Several local declarations of one simple name are one type only when
    # they are the parts of one `partial` declaration.
    private def one_declaration?(candidates : Array(Noir::CSharpType)) : Bool
      candidates.size == 1 ||
        (candidates.all?(&.modifiers.includes?("partial")) && candidates.map { |part| @type_namespaces[part]? }.uniq!.size == 1)
    end

    private def controller_attributes(parts : Array(Noir::CSharpType),
                                      index : Hash(String, Array(Noir::CSharpType)),
                                      visited = Set(String).new) : Array(String)
      attributes = [] of String
      parts.each { |part| attributes.concat(part.attributes) }
      return attributes unless visited.add?(parts.first.name)

      parts.each do |part|
        next unless base = part.base_name
        candidates = index[base]?.try { |found| pick_base(found, part) }
        if candidates.nil? || candidates.empty?
          attributes << "Controller" if FRAMEWORK_CONTROLLER_BASES.includes?(base)
          next
        end
        # More than one local declaration of the same simple name is ambiguous
        # without namespace resolution — unless they are the parts of one
        # `partial` type.
        next unless one_declaration?(candidates)
        attributes.concat(controller_attributes(candidates, index, visited))
      end
      attributes
    end

    # The `[Route]` templates and `[Area]` name a controller class declares.
    # A template is `{template, unread}`: `unread` when it is a constant the
    # analyzer can only read in part (see `partial_route_template`).
    alias ClassRoute = Tuple(String, Bool)
    alias ClassRoutes = Tuple(Array(ClassRoute), String?)

    # The project's own route attributes (`[V3ApiController("series")]`,
    # `[RestGetById]`), read from their definitions.
    @attribute_routes = Noir::CSharpAttributeRoutes.new
    @custom_route_names = Set(String).new

    ATTRIBUTE_CLASS_RE = /\bclass\s+\w+Attribute\b/

    private def load_attribute_routes(project_roots : Array(String))
      @project_roots = project_roots
      get_files_by_extension(".cs").each do |file|
        next if Common.csharp_test_path?(base_relative_path(file))
        next unless file_source(file).matches?(ATTRIBUTE_CLASS_RE)
        lexer = file_lexer(file) || next
        scope = route_scope_for(file, project_roots)
        Noir::CSharpTypeExtractor.extract(lexer).each { |type| @attribute_routes.add(lexer, type, scope) }
      end
      @custom_route_names = @attribute_routes.route_names.to_set
    end

    @project_roots = [] of String

    # What one of the project's own attributes means at a usage, when it is one.
    private def custom_route(attr : Noir::CSharpDecl::Attribute, scope : String) : Noir::CSharpAttributeRoutes::Result?
      @attribute_routes.resolve(attr, scope) if @custom_route_names.includes?(attr.name)
    end

    # A `[Route]`/`[Http<Verb>]` template argument (`"x"`, `template: "x"`).
    private def template_arg(attr : Noir::CSharpDecl::Attribute) : Noir::CSharpDecl::Arg?
      attr.argument("template")
    end

    # A template argument's value: a literal, or a constant expression the
    # scan can read (`ApiRoutes.Posts.Get`, `Base + "/tags"`).
    private def route_template(arg : Noir::CSharpDecl::Arg, file : String) : String?
      arg.literal || csharp_string_value(arg.text, file)
    end

    # Reads the class's own attribute list, however many lines and other
    # attributes it spans. `[Route("")]` is a real template: it roots the
    # actions at `/` and, being the class's own, replaces an inherited
    # `[Route("[controller]")]`, so it is kept as `/`. `[Route(Constants.
    # PrefixApi)]`: a constant the scan declares is read; one it cannot read
    # is still the controller's route, kept with placeholders.
    private def class_header_routes(lexer : Noir::CSharpLexer, type : Noir::CSharpType, file : String) : ClassRoutes
      routes = [] of ClassRoute
      custom = [] of ClassRoute
      area = nil
      scope = route_scope_for(file, @project_roots)
      type.decl.attributes.each do |attr|
        case attr.name
        when "Route"
          arg = template_arg(attr) || next
          if template = route_template(arg, file)
            routes << {template.empty? ? "/" : template, false}
          else
            routes << {partial_route_template(arg.text, file), true}
          end
        when "Area"
          area ||= attr.argument("areaName").try { |arg| csharp_string_value(arg.text, file) }
        else
          found = custom_route(attr, scope) || next
          template = found.template
          custom << {template.empty? ? "/" : template, false} if found.verb.nil? && template
        end
      end
      {routes + custom, area.presence}
    end

    # `"{cryptoCode}/" + PayjoinClient.BIP21EndpointKey` with the constant
    # outside the scan: each readable operand of the concatenation, each
    # unreadable one a `{BIP21EndpointKey}` placeholder named after it.
    private def partial_route_template(expr : String, file : String) : String
      operands = concatenation_operands(expr.strip) || [expr]
      operands.join do |operand|
        csharp_string_value(operand, file) || "{#{operand.strip.match(/\A[\w.]*?(\w+)\z/).try(&.[1]) || "route"}}"
      end
    end

    # `[Route]` and `[Area]` are `Inherited = true`: a controller without its
    # own takes them from the nearest base class that declares them.
    private def inherited_class_routes(parts : Array(Noir::CSharpType),
                                       index : Hash(String, Array(Noir::CSharpType)),
                                       class_routes : Hash(Noir::CSharpType, ClassRoutes),
                                       visited = Set(String).new) : ClassRoutes
      routes = parts.flat_map { |part| class_routes[part]?.try(&.[0]) || [] of ClassRoute }.uniq!
      area = parts.compact_map { |part| class_routes[part]?.try(&.[1]) }.first?
      return {routes, area} if !routes.empty? && area
      return {routes, area} unless visited.add?(parts.first.name)

      parts.each do |part|
        next unless base = part.base_name
        candidates = index[base]?.try { |found| pick_base(found, part) }
        next if candidates.nil? || candidates.empty?
        next unless one_declaration?(candidates)
        base_routes, base_area = inherited_class_routes(candidates, index, class_routes, visited)
        routes = base_routes if routes.empty?
        area ||= base_area
        break
      end
      {routes, area}
    end

    # What an action's attributes declare: its selectors, whether any
    # routing attribute is present, `[NonAction]`, and an `[ActionName]`
    # rename. A selector is `{verb, route, unresolved}`: `route` is nil when
    # the action has no template of its own, `unresolved` when its template
    # is a constant the analyzer cannot read. As in ASP.NET Core, every
    # `[Route]` and every verb attribute with a template is a selector;
    # template-less verbs join each `[Route]` (ANY when there are none), or
    # stand alone at the controller route when the action has no `[Route]`.
    record ActionAttributes, selectors : Array(Tuple(String, String?, Bool)),
      explicit : Bool, non_action : Bool, renamed : String?

    VERB_ATTRIBUTES = {
      "HttpGet" => "GET", "HttpPost" => "POST", "HttpPut" => "PUT", "HttpDelete" => "DELETE",
      "HttpPatch" => "PATCH", "HttpHead" => "HEAD", "HttpOptions" => "OPTIONS",
    }

    # A route argument the analyzer cannot read (`ApiRoutes.Item` the scan
    # does not declare): the route exists, so the action is reported at the
    # class route, or conventionally without one, with an `unresolved-route`
    # tag. For a custom route attribute, only a name argument counts.
    UNREAD_ROUTE_ARG_RE = /\A[A-Za-z_]/

    # ASP.NET Core routing has always accepted an arbitrary method string
    # through `[AcceptVerbs(...)]`; QUERY (RFC 10008) ships natively as
    # `HttpMethods.Query` starting with .NET 10.
    ACCEPT_VERB_TOKENS  = %w[GET POST PUT DELETE PATCH HEAD OPTIONS QUERY]
    HTTP_METHODS_ARG_RE = /\A(?:\w+\.)*HttpMethods\s*\.\s*([A-Za-z]+)\z/

    private def action_attributes(attrs : Array(Noir::CSharpDecl::Attribute), scope : String, file : String) : ActionAttributes
      templated = [] of Tuple(String, String?, Bool)
      bare_verbs = [] of String
      routes = [] of Tuple(String?, Bool)
      explicit = false
      non_action = false
      renamed = nil
      attrs.each do |attr|
        next unless attr.target.nil? || attr.target == "method"
        if verb = VERB_ATTRIBUTES[attr.name]?
          arg = template_arg(attr)
          if template = arg.try { |template_arg| route_template(template_arg, file) }
            templated << {verb, template, false}
          elsif arg
            templated << {verb, nil, true}
          else
            bare_verbs << verb
          end
          explicit = true
        elsif attr.name == "Route"
          arg = template_arg(attr)
          if template = arg.try { |template_arg| route_template(template_arg, file) }
            routes << {template, false}
          elsif arg
            routes << {nil, true}
          end
          explicit = true
        elsif attr.name == "AcceptVerbs"
          # `[AcceptVerbs("PUT", "PATCH")]` / `[AcceptVerbs("PUT", Route =
          # "Bank")]`: several verbs at one route, the MVC equivalent of
          # stacking `[HttpPut]` and `[HttpPatch]`.
          verbs = attr.positional.compact_map do |arg|
            token = (arg.literal || arg.text.match(HTTP_METHODS_ARG_RE).try(&.[1]) || "").upcase
            token if ACCEPT_VERB_TOKENS.includes?(token)
          end.uniq!
          next if verbs.empty?
          if route = attr.property("Route").try { |route_arg| route_template(route_arg, file) }
            verbs.each { |accept_verb| templated << {accept_verb, route, false} }
          else
            bare_verbs.concat(verbs)
          end
          explicit = true
        elsif attr.name == "NonAction"
          non_action = true
        elsif attr.name == "ActionName"
          renamed = attr.positional.first?.try(&.literal) || renamed
        elsif (found = custom_route(attr, scope)) && (verb = found.verb)
          # A custom verb attribute stands for the `[Http<Verb>("template")]`
          # its definition reaches; an argument it cannot read keeps the
          # `unresolved-route` tag a built-in `[HttpGet(Routes.Item)]` gets.
          template = found.template
          first = attr.positional.first?
          if template && !template.includes?('"') && !template.empty?
            templated << {verb, template, false}
          elsif template.nil? && first && first.text.matches?(UNREAD_ROUTE_ARG_RE)
            templated << {verb, nil, true}
          else
            bare_verbs << verb
          end
          explicit = true
        end
      end
      selectors = templated
      routes.each do |route, unread|
        (bare_verbs.empty? ? ["ANY"] : bare_verbs).each { |route_verb| selectors << {route_verb, route, unread} }
      end
      bare_verbs.each { |bare_verb| selectors << {bare_verb, nil, false} } if routes.empty?
      ActionAttributes.new(selectors.uniq, explicit, non_action, renamed)
    end

    private def analyze_controller(file : String, lexer : Noir::CSharpLexer, type : Noir::CSharpType,
                                   route_patterns : Array(ConventionalRoute), class_routes : ClassRoutes,
                                   include_callee : Bool, api_controller : Bool, owner : Noir::CSharpType? = nil, owner_path : PathInfo? = nil, skip : Set(String)? = nil)
      controller_name = (owner || type).name.sub(CONTROLLER_SUFFIX_RE, "")
      # Slice the file's already-lexed views down to this class. `line_offset`
      # puts the reported line back in file coordinates.
      line_offset = type.start_line
      lines = lexer.code_lines[type.start_line..type.end_line]
      masked_lines = lexer.masked_lines[type.start_line..type.end_line]
      attribute_scope = route_scope_for(file, @project_roots)
      # One route per controller `[Route]`; none falls back to conventional routing.
      controller_routes, area = class_routes
      controller_routes = [{"", false}] if controller_routes.empty?

      type.decl.methods.each do |method|
        # An open generic method is never an action.
        next unless method.public? && method.type_params.nil?
        action = action_attributes(method.attributes, attribute_scope, file)
        next if action.non_action || !action_method?(method, action.explicit)
        next unless owner.nil? || action.explicit
        next if skip.try(&.includes?(method.name))
        handler = Handler.new("#{(owner || type).name}.#{method.name}", file, method.line + 1)
        # `SuppressAsyncSuffixInActionNames`, on by default since ASP.NET Core 3.0.
        action_name = action.renamed || (method.name.size > 5 ? method.name.rchop("Async") : method.name)
        body_block, body_line, skip_first = extract_callable_body(lines, masked_lines, method.header_end - line_offset)
        body_params = extract_params_from_block(body_block)

        # No routing attribute → convention-based (verb GET, at the
        # controller route or the conventional templates).
        selectors = action.selectors.empty? ? [{"GET", nil, false}] : action.selectors
        selectors.each do |emit_verb, emit_route, unresolved|
          parameters = extract_parameters(method.params, emit_verb, file, lines, masked_lines, line_offset, api_controller)
          parameters = merge_params(parameters, body_params, emit_verb)
          routes = controller_routes.flat_map do |controller_route, unread_class_route|
            effective_action_route = emit_route || ""
            # An empty template of the action's own (`[Route("")]`) is the
            # controller route, or the site root without one.
            if emit_route == "" && controller_route.empty?
              effective_action_route = "/"
            elsif !controller_route.empty? && controller_route == effective_action_route
              effective_action_route = ""
            end
            overrides = effective_action_route.starts_with?('/') || effective_action_route.starts_with?("~/")
            resolve_routes(controller_route, effective_action_route, controller_name, action_name, parameters, route_patterns, area)
              .map { |route, shortened| {route, unread_class_route && !overrides, shortened} }
          end.uniq!(&.[0])

          routes.each do |route, unread_class_route, shortened|
            details = Details.new(PathInfo.new(file, method.line + 1))
            endpoint = Endpoint.new(route, emit_verb, details)
            endpoint.handler = handler
            # An inherited action also points at the controller that
            # owns it: that class's `[Authorize]` / `[AllowAnonymous]`
            # govern it, though the method sits in the base's file.
            owner_path.try { |info| endpoint.details.add_path(info) }

            align_params_with_route(parameters, route, shortened: shortened).each do |param|
              endpoint.params << param
            end

            endpoint.add_tag(Tag.new("unresolved-route", UNRESOLVED_ROUTE_DESCRIPTION, TAGGER)) if unresolved || unread_class_route
            attach_csharp_callees(endpoint, body_block, file, line_offset + body_line + 1, include_callee, skip_first_line: skip_first)
            @result << endpoint
          end
        end
      end
    end

    OBJECT_METHOD_NAMES = {"Dispose", "ToString", "Equals", "GetHashCode", "Finalize"}

    # Every public instance method of a controller is an action, whatever it
    # returns. An `override` without routing attributes is a framework hook
    # (`OnActionExecuting`), which its base marks `[NonAction]`.
    private def action_method?(method : Noir::CSharpDecl::Member, explicit_endpoint_attribute : Bool) : Bool
      return true if explicit_endpoint_attribute
      return false if method.static? || OBJECT_METHOD_NAMES.includes?(method.name)
      (method.modifiers & %w[abstract override]).empty?
    end

    # The request source each `[FromX]` attribute binds a parameter from.
    FROM_BINDINGS = {
      "FromQuery"         => "query",
      "FromRoute"         => "path",
      "FromBody"          => "json",
      "FromHeader"        => "header",
      "FromForm"          => "form",
      "FromCookie"        => "cookie",
      "FromServices"      => "service",
      "FromKeyedServices" => "service",
    }

    private def extract_parameters(params : Array(Noir::CSharpDecl::Parameter), http_method : String, file : String,
                                   lines : Array(String), masked_lines : Array(String), line_offset : Int32, api_controller : Bool) : Array(Param)
      parameters = [] of Param
      default_param_type = default_param_type(http_method)

      params.each do |param|
        binding = param.attributes.find { |attr| FROM_BINDINGS.has_key?(attr.name) }
        param_type = binding.try { |attr| FROM_BINDINGS[attr.name] }
        next if param_type == "service"
        # `[FromRoute(Name = "organizationId")] Guid sponsoringOrgId` binds
        # the route value `organizationId`; the identifier is only the
        # local name.
        explicit_name = binding.try do |attribute|
          name_arg = attribute.args.find { |arg| arg.property == "Name" || arg.name == "Name" } || attribute.positional.first?
          name_arg.try { |arg| arg.literal || csharp_string_value(arg.text, file) }
        end if param_type
        unbound, binder_key = custom_binding(param.attributes.map { |attr| "[#{attr.text}]" }.join(' '))
        next if unbound
        explicit_name ||= binder_key

        # A complex/interface action parameter with no explicit `[FromX]`
        # attribute that names a DI service (an injected repository, the
        # DbContext, a MediatR sender, …) is not request input — model
        # binding never produces one.
        if param_type.nil?
          type_token = param.type.split(/\s+/).last?
          next if type_token && Common.csharp_service_type?(type_token)
        end

        bound = param_type
        bound ||= api_controller && explicit_name.nil? ? api_controller_binding(param, file, lines, masked_lines, line_offset) : default_param_type
        # A model-bound complex type (`LoginInputModel model`) is the members
        # a client sends, not a field named after the argument.
        # `[FromQuery] PagingQuery query` binds its members from the query string.
        expand = bound.in?("json", "form") || (bound == "query" && param_type == "query")
        members = body_type_params("#{param.type} #{param.name}", bound, file, lines, masked_lines, line_offset) if expand && explicit_name.nil?
        members ? parameters.concat(members) : (parameters << Param.new(explicit_name || param.name, "", bound))
      end

      parameters
    end

    FORM_FILE_TYPE_RE = /\bIFormFile(?:Collection)?\b/

    # What `[ApiController]` infers for a parameter without `[FromX]`: the
    # body for a complex type, the form for an upload, else the query string
    # (a parameter named after a route value is matched to it later).
    private def api_controller_binding(param : Noir::CSharpDecl::Parameter, file : String,
                                       lines : Array(String), masked_lines : Array(String), line_offset : Int32) : String
      return "form" if param.type.matches?(FORM_FILE_TYPE_RE)
      body_type_params("#{param.type} #{param.name}", "json", file, lines, masked_lines, line_offset) ? "json" : "query"
    end

    private def default_param_type(http_method : String) : String
      case http_method
      when "POST", "PUT", "PATCH", "QUERY"
        # QUERY (RFC 10008) carries its criteria in the request body, same as
        # POST — an unattributed complex-type parameter binds from there, not
        # the URL query string.
        "form"
      else
        "query"
      end
    end

    private def merge_params(signature_params : Array(Param), body_params : Array(Param), http_method : String) : Array(Param)
      merged = signature_params.dup
      default_type = default_param_type(http_method)

      body_params.each do |extra|
        if idx = merged.index { |p| p.name == extra.name }
          existing = merged[idx]
          if existing.param_type == default_type || existing.param_type == "query" || existing.param_type == "form"
            merged[idx] = extra
          end
        else
          merged << extra
        end
      end

      merged
    end

    private def resolve_routes(controller_route : String, action_route : String, controller_name : String, action_name : String, parameters : Array(Param), route_patterns : Array(ConventionalRoute), area : String? = nil) : Array(Tuple(String, Bool))
      routes = build_attribute_routes(controller_route, action_route, controller_name, action_name, parameters, area).map { |route| {route, false} }
      return routes unless routes.empty?

      aliases = [] of Tuple(String, Bool)
      route_patterns.each do |pattern|
        next unless pattern.applies_to?(controller_name, action_name, area)
        raw_route = replace_tokens(pattern.pattern, controller_name, action_name, area)
        # A catch-all's `{id?}` is a generic slot, kept only for an action
        # that binds it; a template pinned to one action is that action's
        # own URL, optional segments included.
        raw_route = pattern.catch_all? ? Noir::URLPath.bind_optional_slots(raw_route, parameters.map(&.name)) : raw_route.gsub(PLACEHOLDER_DEFAULT_RE, "{\\1}")
        routes << {normalize_route(raw_route), false}

        pattern.each_shortened_pattern(controller_name, action_name) do |template|
          raw_alias = replace_tokens(template, controller_name, action_name, area)
          # Keep the slots before the omitted suffix in their original positions.
          alias_path = Noir::URLPath.bind_optional_slots(raw_alias, Noir::URLPath.template_names(raw_alias))
          aliases << {normalize_route(alias_path), true}
        end
      end

      routes.concat(aliases)
    end

    private def build_attribute_routes(controller_route : String, action_route : String, controller_name : String, action_name : String, parameters : Array(Param), area : String? = nil) : Array(String)
      routes = [] of String
      has_controller_route = !controller_route.empty?
      has_action_route = !action_route.empty?

      return routes unless has_controller_route || has_action_route

      base_route = replace_tokens(controller_route, controller_name, action_name, area)
      action_part = replace_tokens(action_route, controller_name, action_name, area)

      if !has_action_route
        raw_route = Noir::URLPath.bind_optional_slots(base_route, parameters.map(&.name))
        routes << normalize_route(raw_route) unless raw_route.empty?
      elsif action_part.starts_with?("/") || action_part.starts_with?("~/")
        # `/x` and `~/x` both override the controller's `[Route]` prefix.
        raw_route = Noir::URLPath.bind_optional_slots(action_part, parameters.map(&.name))
        routes << normalize_route(raw_route)
      else
        combined = [base_route, action_part].reject(&.empty?).join("/")
        raw_route = Noir::URLPath.bind_optional_slots(combined, parameters.map(&.name))
        routes << normalize_route(raw_route)
      end

      routes
    end

    private def replace_tokens(route : String, controller_name : String, action_name : String, area : String? = nil) : String
      return "" if route.empty?

      normalized = route.strip
      if area
        normalized = normalized.gsub(AREA_ROUTE_TOKEN_RE, area)
        normalized = normalized.gsub(AREA_TOKEN_RE, area)
      end
      normalized = normalized.gsub(CONTROLLER_TOKEN_RE, controller_name)
      normalized = normalized.gsub(ACTION_TOKEN_RE, action_name)

      normalized
    end

    PLACEHOLDER_DEFAULT_RE = /\{([^{}=]+)=[^{}]*\}/

    AREA_TOKEN_RE = /\{area(?:[:=][^}]*)?\}/i
    # `[controller]`, `{controller}` and `{controller=Home}`, any case.
    AREA_ROUTE_TOKEN_RE = /\[area\]/i
    CONTROLLER_TOKEN_RE = /\[controller\]|\{controller(?:=[^}]+)?\}/i
    ACTION_TOKEN_RE     = /\[action\]|\{action(?:=[^}]+)?\}/i

    private def normalize_route(route : String) : String
      normalized = route.strip
      normalized = normalized.lchop('~') if normalized.starts_with?("~/") # app-root marker
      Noir::URLPath.normalize(normalized.gsub(/^\//, ""), collapse: true)
    end

    # Route values match action parameters case-insensitively
    # (`{productid}` binds `int productId`): the parameter takes the
    # template's spelling, which is what the client sends. A parameter that
    # spells it exactly takes it alone: a body member `Id` beside `Guid id`
    # stays a form field. A JSON body member is never a route value.
    private def align_params_with_route(params : Array(Param), route : String, *, shortened : Bool = false) : Array(Param)
      path_keys = Noir::URLPath.template_names(route)

      mapped = params.compact_map do |param|
        next param if param.param_type == "json"
        key = path_keys.find { |path_key| path_key == param.name } ||
              path_keys.find { |path_key| path_key.compare(param.name, case_insensitive: true) == 0 && params.none? { |other| other.name == path_key } }
        next if key.nil? && shortened && param.param_type == "path"
        next param unless key
        param.name = key
        param.param_type = "path"
        param
      end

      path_keys.each do |key|
        unless mapped.any? { |param| param.name == key && param.param_type != "json" }
          mapped << Param.new(key, "", "path")
        end
      end

      mapped
    end
  end
end
