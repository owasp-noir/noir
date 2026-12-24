require "../../../miniparsers/csharp_decl_parser"
require "../../../models/analyzer"
require "./common"

module Analyzer::CSharp
  # Razor Pages (`.cshtml`) and Blazor components (`.razor`) declare their
  # routes with an `@page` directive in the markup, not in C# routing code.
  #
  # A Razor page's URL defaults to its path under `Pages/` (`Areas/{area}/Pages/`
  # adds the area), a relative template is appended to that and a `/` or `~/`
  # template replaces it. Verbs come from its `On{Verb}{Handler}[Async]`
  # handlers, in the `.cshtml.cs` page model or an inline `@functions` block.
  # A Blazor component lists absolute templates, one per `@page` or
  # `@attribute [Route]`; it is navigated to with GET and, when it takes
  # `[SupplyParameterFromForm]` values, posted to as a static-SSR form.
  class Razor < Analyzer
    analyzer_for "cs_razor"

    # Line-anchored so a `@@page` CSS rule (Razor's escaped `@`) and prose
    # mentioning `@page` do not count.
    PAGE_DIRECTIVE  = /^[ \t]*@page\b(?:[ \t]+"([^"\n]*)")?/m
    ROUTE_ATTRIBUTE = /^[ \t]*@attribute\s+\[Route\(\s*"([^"\n]*)"/m
    PLACEHOLDER     = /\{([^{}]+)\}/

    # Razor `@* *@`, C# block and line comments. Removed before matching so a
    # commented-out route or handler does not count; newlines are kept so line
    # numbers still line up.
    COMMENT = %r{@\*.*?\*@|/\*.*?\*/|//[^\n]*}m

    HANDLER = /\AOn(Get|Post|Put|Delete|Patch)(\w*)\z/
    alias TypeDecl = Noir::CSharpDecl::TypeDecl

    # A .NET MAUI Blazor Hybrid app renders its components in a native
    # WebView: there is no HTTP server, so its `@page` routes are not
    # endpoints.
    USE_MAUI = /<UseMaui>\s*true\s*<\/UseMaui>/i

    def analyze
      # Keyed case-folded: `Index.CSHTML` pairs with `Index.cshtml.cs` on the
      # case-insensitive filesystems Razor projects are written on.
      code_files = get_files_by_extension(".cs").index_by(&.downcase)
      csprojs = get_files_by_extension(".csproj")
      roots = Common.project_roots(csprojs)
      maui_roots = csprojs.select { |path| read_file_content(path).matches?(USE_MAUI) }.map { |path| File.dirname(path) }.to_set

      get_files_by_extensions([".cshtml", ".razor"]).each do |file|
        relative = base_relative_path(file)
        next if Common.csharp_test_path?(relative)
        next if !maui_roots.empty? && maui_roots.includes?(Common.project_root_for(file, roots))

        content = read_file_content(file)
        next unless content.includes?("@page") || content.includes?("@attribute")
        content = strip_comments(content)
        # Code-behind: `Index.cshtml.cs` page model, `Counter.razor.cs` partial.
        code_behind = code_files["#{file}.cs".downcase]?
        types = inline_types(content)
        if code_behind
          lexer = Noir::CSharpLexer.new(read_file_content(code_behind))
          Noir::CSharpDeclParser.parse(lexer).types.each { |type| types << {type, code_behind} }
        end
        if File.extname(file).downcase == ".razor"
          analyze_component(file, content, types)
        else
          analyze_page(file, relative, content, types)
        end
      end

      @result
    end

    private def strip_comments(source : String) : String
      source.gsub(COMMENT) { |comment| "\n" * comment.count('\n') }
    end

    # Razor markup owns @page and @attribute. Parse the C# islands as
    # class bodies, preserving source rows for lifecycle methods.
    private def inline_types(content : String) : Array(Tuple(TypeDecl, String?))
      types = [] of Tuple(TypeDecl, String?)
      content.scan(/@(?:code|functions)\s*\{/) do |match|
        open = match.end - 1
        fragment = content[open..]
        close = Noir::CSharpLexer.new(fragment).matching_delimiter(0) || next
        source = "\n" * content[0...open].count('\n') + "class RazorComponent " + fragment[0..close]
        Noir::CSharpDeclParser.parse(Noir::CSharpLexer.new(source)).types.each { |type| types << {type, nil} }
      end
      types
    end

    private def analyze_component(file : String, content : String, types : Array(Tuple(TypeDecl, String?)))
      handler = nil.as(Handler?)
      query = [] of Param
      form = [] of Param
      types.each do |(type, behind)|
        type.members.each do |member|
          if member.kind == :method && member.modifiers.includes?("override") &&
             member.name.in?("OnInitialized", "OnInitializedAsync") && member.params.empty?
            handler ||= Handler.new(member.name, behind || file, member.line + 1)
          end
          next unless member.kind == :property && member.public?
          member.attributes.each do |attr|
            next unless attr.name.in?("SupplyParameterFromQuery", "SupplyParameterFromForm")
            name = attr.property("Name").try(&.literal) || member.name
            location = attr.name.ends_with?("Query") ? "query" : "form"
            (location == "query" ? query : form) << Param.new(name, "", location)
          end
        end
      end

      {PAGE_DIRECTIVE, ROUTE_ATTRIBUTE}.each do |directive|
        content.scan(directive) do |m|
          next unless template = m[1]?
          path = url(template)
          line = line_at_byte_offset(content, m.byte_begin)
          endpoint = new_endpoint(path, "GET", file, line)
          endpoint.handler = handler
          query.each { |param| endpoint.push_param(param) }
          @result << endpoint
          next if form.empty?
          endpoint = new_endpoint(path, "POST", file, line)
          form.each { |param| endpoint.push_param(param) }
          @result << endpoint
        end
      end
    end

    # The component's `OnInitialized[Async]` override, in the `.razor` file
    # (`code` starts with `content`) or its code-behind.
    private def analyze_page(file : String, relative : String, content : String, types : Array(Tuple(TypeDecl, String?)))
      return unless m = PAGE_DIRECTIVE.match(content)
      template = m[1]?.presence
      path = if template && template.starts_with?(/~?\//)
               url(template.lchop('~'))
             elsif route = default_route(relative)
               url([route, template].compact.join('/'))
             else
               return
             end
      line = line_at_byte_offset(content, m.byte_begin)

      endpoints = {"GET" => new_endpoint(path, "GET", file, line)}
      bound = [] of Tuple(String, Bool)
      types.each do |(type, _)|
        bind_all = type.attributes.any? { |attr| attr.name == "BindProperties" }
        type.members.each do |member|
          next unless member.public?
          if member.kind == :property
            if attr = member.attributes.find { |a| a.name == "BindProperty" }
              bound << {member.name, attr.property("SupportsGet").try(&.text) == "true"}
            elsif bind_all && member.accessors.try(&.matches?(/get\s*;\s*set\s*;/))
              bound << {member.name, false}
            end
          elsif member.kind == :method && (h = HANDLER.match(member.name))
            verb = h[1].upcase
            endpoint = endpoints[verb] ||= new_endpoint(path, verb, file, line)
            handler = h[2].rchop("Async")
            if !handler.empty? && !path.includes?("{handler}")
              endpoint.push_param(Param.new("handler", handler, "query"))
            end
            push_handler_params(endpoint, member.params, verb)
          end
        end
      end

      bound.each do |name, supports_get|
        endpoints.each do |verb, endpoint|
          if verb != "GET"
            endpoint.push_param(Param.new(name, "", "form"))
          elsif supports_get
            endpoint.push_param(Param.new(name, "", "query"))
          end
        end
      end

      @result.concat(endpoints.values)
    end

    # `Pages/Users/Edit.cshtml` → `Users/Edit`, `Areas/Admin/Pages/Index.cshtml`
    # → `Admin`. ASP.NET only routes pages under the `Pages` root, so a file
    # outside one gets no default route.
    private def default_route(relative : String) : String?
      segments = relative.rchop(File.extname(relative)).split('/').reject(&.empty?)
      return unless root = segments.index("Pages")
      area = segments[root - 1] if root >= 2 && segments[root - 2] == "Areas"
      segments = [area].compact + segments[(root + 1)..]
      segments.pop if segments.last?.try(&.compare("Index", case_insensitive: true)) == 0
      segments.join('/')
    end

    private def url(template : String) : String
      path = template.gsub(PLACEHOLDER) { "{#{Common.route_placeholder_name($1)}}" }
      "/#{path.strip('/')}"
    end

    # `path` is already normalised by `url`, so its placeholders are bare names.
    private def new_endpoint(path : String, verb : String, file : String, line : Int32) : Endpoint
      endpoint = Endpoint.new(path, verb, Details.new(PathInfo.new(file, line)))
      path.scan(PLACEHOLDER) { |m| endpoint.push_param(Param.new(m[1], "", "path")) }
      endpoint
    end

    private def push_handler_params(endpoint : Endpoint, params : Array(Noir::CSharpDecl::Parameter), verb : String)
      params.each do |param|
        source = Common.binding_attribute_type(param.text)
        next if source == "service" || (source.nil? && Common.csharp_service_type?(param.type))
        name = Common.explicit_binding_name(param.text) || param.name
        next if endpoint.params.any? { |p| p.param_type == "path" && p.name.compare(name, case_insensitive: true) == 0 }
        endpoint.push_param(Param.new(name, "", source || (verb == "GET" || verb == "DELETE" ? "query" : "form")))
      end
    end
  end
end
