require "../../../miniparsers/csharp_calls"
require "../../../models/analyzer"
require "./common"

module Analyzer::CSharp
  # Extracts endpoints from ServiceStack (https://servicestack.net/) request
  # DTOs. Unlike ASP.NET (Core) MVC, the routable unit is the *request DTO
  # class itself*, not a controller method:
  #
  #   [Route("/hello/{Name}", "GET")]
  #   public class Hello : IReturn<HelloResponse>
  #   {
  #       public string Name { get; set; }
  #   }
  #
  # A DTO class can carry more than one `[Route(...)]` attribute (one per
  # path/verb combination it answers), and the verb list is a comma (or
  # space) delimited string on the attribute itself — omitted entirely means
  # "every verb". Because each attribute names its own verbs, routes are
  # *not* cross-multiplied against each other the way FastEndpoints'
  # independent `Routes()`/`Verbs()` calls are: `/movies` and `/movies/{Id}`
  # in the same class can (and in ServiceStack's own examples do) answer
  # completely different verb sets.
  #
  # ServiceStack also supports registering the same DTOs from code, inside
  # `AppHostBase.Configure()`:
  #
  #   Routes.Add<Hello>("/hello/{Name}");
  #   Routes.Add<GetContact>("/Contacts", "GET");
  #
  # which is handled separately: the call site (usually `AppHost.cs`) rarely
  # lives next to the DTO declaration, so resolving `Hello`'s properties
  # needs a small cross-file type index, similar in spirit to (but simpler
  # than) FastEndpoints' `Endpoint<TRequest>` resolution.
  #
  # `[Route]` is also a legal attribute on Controller actions in classic
  # ASP.NET MVC / Web API, and ASP.NET Core MVC controllers use it too. To
  # avoid stealing those routes (the concern the analyzer project-scoping
  # campaign fixed across the language), this analyzer only looks at files
  # carrying a genuine ServiceStack signal (`IReturn`/`IReturnVoid`, `using
  # ServiceStack`, or the fluent `Routes.Add` API) and additionally refuses
  # any class whose base list names `Controller`/`ControllerBase` — a
  # ServiceStack request DTO never derives from either.
  class ServiceStack < Analyzer
    analyzer_for "cs_servicestack"

    include Common

    # Whole-file gate: only files that show a real ServiceStack fingerprint
    # are scanned at all. `\bIReturn\b` also matches `IReturn<T>` (the `<` is
    # a non-word char, so `\b` still lands right after "IReturn").
    SERVICESTACK_SOURCE_RE = /\bIReturn(?:Void)?\b|using\s+ServiceStack\b|\bRoutes\.Add\b/

    private record FluentRegistration,
      file : String,
      line : Int32,
      type_name : String,
      path : String,
      verbs_raw : String?

    private record TypeDef, file : String, params : Array(Param)

    def analyze
      include_callee = callees_needed?

      cs_files = get_files_by_extension(".cs").reject { |f| Common.csharp_test_path?(base_relative_path(f)) }

      servicestack_files = [] of String
      fluent_registrations = [] of FluentRegistration
      wanted = Set(String).new

      cs_files.each do |file|
        next unless File.exists?(file)
        content = read_file_content(file)
        next unless content_matches?(content, SERVICESTACK_SOURCE_RE)

        servicestack_files << file
        collect_fluent_registrations(content, file).each do |reg|
          fluent_registrations << reg
          wanted << reg.type_name
        end
      end

      return @result if servicestack_files.empty?

      servicestack_files.each do |file|
        analyze_attribute_routes(file, read_file_content(file), include_callee)
      end

      unless fluent_registrations.empty?
        type_index = build_type_index(cs_files, wanted)
        fluent_registrations.each do |reg|
          analyze_fluent_registration(reg, type_index, include_callee)
        end
      end

      @result
    end

    # ---- attribute-routed DTOs ---------------------------------------------

    private def analyze_attribute_routes(file : String, content : String, include_callee : Bool)
      lexer = Noir::CSharpLexer.new(content)
      Noir::CSharpDeclParser.parse(lexer).types.each do |type|
        next unless type.kind.in?("class", "record", "struct")
        next if type.base_name.in?("Controller", "ControllerBase")
        type.attributes.each do |attr|
          next unless attr.name == "Route"
          path = (attr.property("Path") || attr.argument("path")).try(&.literal) || next
          raw = (attr.property("Verbs") || attr.argument("verbs", 1)).try(&.literal)
          params = request_props(type)
          verbs(raw).each do |method|
            endpoint = build_endpoint(path, method, file, type.line + 1, params)
            if include_callee
              block = lexer.code_lines[type.line..type.end_line].join('\n')
              attach_csharp_callees(endpoint, block, file, type.line + 1, include_callee)
            end
            @result << endpoint
          end
        end
      end
    end

    private def verbs(verbs_raw : String?) : Array(String)
      return ["ANY"] if verbs_raw.nil? || verbs_raw.strip.empty?

      list = verbs_raw.split(/[,\s]+/).map(&.strip.upcase).reject(&.empty?)
      list.empty? ? ["ANY"] : list.uniq
    end

    private def request_props(type : Noir::CSharpDecl::TypeDecl) : Array(Param)
      params = [] of Param
      if type.kind.in?("record", "struct")
        type.params.try &.each { |param| params << Param.new(param.name, "", "") }
      end
      type.members.each do |member|
        next if member.static?
        next unless member.kind == :property && member.public? && member.accessors
        params << Param.new(member.name, "", "")
      end
      params.uniq(&.name)
    end

    private def collect_fluent_registrations(content : String, file : String) : Array(FluentRegistration)
      registrations = [] of FluentRegistration
      return registrations unless content.includes?("Routes")
      lexer = Noir::CSharpLexer.new(content)
      finish = nil
      Noir::CSharpDeclParser.new(lexer).calls(["Add"]).each do |call|
        if call.receiver == "Routes"
          finish = lexer.statement_end(call.start)
        end
        next unless finish && call.start < finish
        type_name = call.type_args || next
        path = call.argument("path").try(&.literal) || next
        next if path.empty?
        verbs = call.argument("verbs", 1).try(&.literal)
        registrations << FluentRegistration.new(file, call.row + 1, type_name, path, verbs)
      end
      registrations
    end

    private def build_type_index(files : Array(String), wanted : Set(String)) : Hash(String, Array(TypeDef))
      index = Hash(String, Array(TypeDef)).new
      return index if wanted.empty?

      wanted_re = Regex.union(wanted.to_a.map { |name| /\b#{Regex.escape(name)}\b/ })
      files.each do |file|
        next unless File.exists?(file)
        content = read_file_content(file)
        next unless content_matches?(content, wanted_re)

        Noir::CSharpDeclParser.parse(Noir::CSharpLexer.new(content)).types.each do |type|
          next unless wanted.includes?(type.name)
          params = request_props(type)
          next if params.empty?
          defs = index[type.name] ||= [] of TypeDef
          defs << TypeDef.new(file, params) unless defs.any? { |d| d.file == file }
        end
      end

      index
    end

    # Nearest-first resolution: the file the `Routes.Add<T>` call itself
    # lives in, then a repo-unique declaration. Ambiguous (several
    # unrelated same-named DTOs, none in the call's own file) resolves to no
    # extra params rather than guessing — path params still come through
    # from the route template regardless.
    private def resolve_fluent_params(type_index : Hash(String, Array(TypeDef)), type_name : String, file : String) : Array(Param)
      defs = type_index[type_name]?
      return [] of Param if defs.nil? || defs.empty?

      if same_file = defs.find { |d| d.file == file }
        return same_file.params
      end

      defs.size == 1 ? defs.first.params : [] of Param
    end

    private def analyze_fluent_registration(reg : FluentRegistration, type_index : Hash(String, Array(TypeDef)), include_callee : Bool)
      params = resolve_fluent_params(type_index, reg.type_name, reg.file)
      verbs(reg.verbs_raw).each do |http_method|
        endpoint = build_endpoint(reg.path, http_method, reg.file, reg.line, params)
        @result << endpoint
      end
    end

    # ---- shared endpoint construction --------------------------------------

    private def build_endpoint(raw_route : String, http_method : String, file : String, line : Int32, dto_params : Array(Param)) : Endpoint
      route = Noir::URLPath.normalize_prefixed_template(raw_route)
      path_params = Noir::URLPath.template_names(route, Noir::URLPath::BRACE_SEGMENT_BODY, trailing_star: true).reject!(&.empty?).map { |name| Param.new(name, "", "path") }
      default_type = default_param_type(http_method)

      collected = [] of Param
      path_params.each { |param| collected << param }

      dto_params.each do |param|
        next if collected.any? { |p| p.name == param.name }
        if path_params.any? { |p| p.name == param.name }
          collected << Param.new(param.name, "", "path")
        else
          ptype = param.param_type.empty? ? default_type : param.param_type
          collected << Param.new(param.name, param.value, ptype)
        end
      end

      details = Details.new(PathInfo.new(file, line))
      endpoint = Endpoint.new(route, http_method, details)
      collected.each { |param| endpoint.params << param }
      endpoint
    end

    # GET/HEAD/OPTIONS/DELETE read from the query string; POST/PUT/PATCH and
    # the unspecified-verb `ANY` (ServiceStack itself treats "any verb" as
    # including body-carrying ones) bind from the JSON request body.
    private def default_param_type(http_method : String) : String
      case http_method
      when "GET", "HEAD", "OPTIONS", "DELETE"
        "query"
      else
        "json"
      end
    end
  end
end
