require "../../../models/framework_tagger"
require "../../../models/endpoint"
require "../../../utils/c_comments"
require "../../../miniparsers/csharp_decl_parser"
require "./aspnet_access"

@[Noir::TaggerFor(key: "aspnet_auth", name: "ASP.NET Auth Tagger", desc: "Identifies ASP.NET authentication patterns ([Authorize], policies)", order: 170)]
class AspnetAuthTagger < FrameworkTagger
  # `[Authorize]` on a minimal API handler lambda, read off the route
  # statement's masked text (attributes on declarations are read as nodes).
  AUTHORIZE_PATTERNS = [
    {/\[Authorize\]/, "ASP.NET [Authorize]"},
    {/\[Authorize\s*\(\s*Roles\s*=/, "ASP.NET [Authorize(Roles)]"},
    {/\[Authorize\s*\(\s*Policy\s*=/, "ASP.NET [Authorize(Policy)]"},
    {/\[Authorize\s*\(\s*AuthenticationSchemes\s*=/, "ASP.NET [Authorize(AuthenticationSchemes)]"},
    # `[Authorize("Policy")]`, `[ApiController, Authorize]`, `[Authorize, HttpGet]`
    {/\[(?:[^\]]*,\s*)?Authorize\s*[(,\]]/, "ASP.NET [Authorize]"},
  ]

  # Minimal API fluent auth: `app.MapGet("/x", h).RequireAuthorization();`.
  # This is a chained method call, never a `[...]` attribute, so it can't
  # live in AUTHORIZE_PATTERNS (which is scanned in attribute position).
  MINIMAL_API_REQUIRE_AUTH = /\.RequireAuthorization\s*\(/
  MINIMAL_API_ALLOW_ANON   = /\.AllowAnonymous\s*\(/

  # Public override markers
  ALLOW_ANONYMOUS_PATTERN = /\[(?:[^\]]*,\s*)?AllowAnonymous\s*[(,\]]/

  # App-wide authorization that every endpoint without its own
  # `[AllowAnonymous]` inherits: ASP.NET Core's `FallbackPolicy`, the
  # controller-wide `MapControllers().RequireAuthorization()` / global
  # `AuthorizeFilter`, and MVC 5's `filters.Add(new AuthorizeAttribute())`.
  FALLBACK_POLICY    = /FallbackPolicy\s*=[^;]*RequireAuthenticatedUser\s*\(/
  CONTROLLERS_GLOBAL = /MapControllers\s*\(\s*\)\s*\.RequireAuthorization\s*\(|Filters\.Add\s*(?:<\s*AuthorizeFilter\s*>|\(\s*new\s+AuthorizeFilter\b)|filters\.Add\s*\(\s*new\s+(?:System\.Web\.Mvc\.)?AuthorizeAttribute\b/
  CONTROLLER_TECHS   = %w[cs_aspnet_mvc cs_aspnet_core_mvc]
  # Techs whose endpoint line is a route registration statement.
  ROUTE_STATEMENT_TECHS = %w[cs_aspnet_core_minimal_api cs_carter]
  CSPROJ                = /\.csproj\z/
  # Test hosts (`WebApplicationFactory`, a `Foo.Tests` project's Startup)
  # configure their own auth, which must not leak onto the app. The
  # conventions of `Analyzer::CSharp::Common.csharp_test_path?`, plus the
  # `*.Tests` project directory.
  TEST_PATH            = %r{/(?:[Tt]ests?|testassets|[^/]+\.\w*Tests?)/|Tests?\.cs\z}
  MINIMAL_API_RECEIVER = /^\s*(\w+)\s*\.\s*Map(?:Get|Post|Put|Delete|Patch|Methods|Group)\b/
  # `var v1 = api.MapGroup("/v1")`: a nested group, which inherits `api`'s.
  GROUP_DECLARATION_RECEIVER = /=\s*(\w+)\s*\.\s*MapGroup\b/

  # ASP.NET Core middleware auth in action body
  ACTION_AUTH_PATTERNS = [
    {/User\.Identity\.IsAuthenticated/, "ASP.NET User.Identity.IsAuthenticated"},
    {/User\.IsInRole\s*\(/, "ASP.NET User.IsInRole check"},
    {/HttpContext\.User/, "ASP.NET HttpContext.User check"},
  ]
  # A body that reads the caller is a guard only if it can turn the caller
  # away: a 401/403 result, a redirect (to the login page), or an auth
  # exception. `var isAdmin = User.IsInRole(...)` alone refuses nobody.
  BODY_REFUSAL = /\b(?:Unauthorized|Forbid|Challenge|Redirect|RedirectToAction|RedirectToPage|LocalRedirect)\s*\(|\bStatus40[13]|\bthrow\s+new\s+\w*(?:Unauthori[sz]ed|Forbidden|Authentication|Security)\w*/

  # A route-builder extension method, `static RouteGroupBuilder
  # MapOrdersApi(this IEndpointRouteBuilder app)`: its name and the name of
  # its `this` builder.
  ROUTE_BUILDER_EXTENSION = /\bstatic\s[^;{}()=]*?\b(\w+)\s*(?:<[^<>()]*>\s*)?\(\s*this\s+(?:RouteGroupBuilder|IEndpointRouteBuilder|WebApplication)\s+(\w+)/

  def self.target_techs : Array(String)
    ["cs_aspnet_mvc", "cs_aspnet_core_mvc", "cs_aspnet_core_minimal_api", "cs_carter", "cs_wolverine", "cs_signalr", "cs_razor"]
  end

  def initialize(options : Hash(String, YAML::Any))
    super
    @fallback_roots = Set(String?).new
    @controllers_global_roots = Set(String?).new
    @extension_sites = Hash(Tuple(String, String?), Array(ExtensionSite)).new
    @default_policy = nil.as(String?)
  end

  # Collects the project roots (nearest `.csproj`) whose live, non-test
  # code turns on app-wide authorization.
  def perform(endpoints : Array(Endpoint)) : Array(Endpoint)
    @fallback_roots.clear
    @controllers_global_roots.clear
    @default_policy = nil
    collect_files_by_extension(".cs").each do |path|
      content = read_file(path)
      next unless content
      fallback = content.includes?("FallbackPolicy") && content.matches?(FALLBACK_POLICY)
      controllers = content.includes?("Authorize") && content.matches?(CONTROLLERS_GLOBAL)
      default_policy = content.includes?("DefaultPolicy")
      next unless fallback || controllers || default_policy
      next if base_relative_path(path).matches?(TEST_PATH)
      code = Noir::CComments.strip(content)
      next if code.includes?("WebApplicationFactory")
      @default_policy ||= AspnetAccess.default_policy_assignment(code) if default_policy
      root = nearest_project_root(path, CSPROJ)
      @fallback_roots << root if fallback && code.matches?(FALLBACK_POLICY)
      @controllers_global_roots << root if controllers && code.matches?(CONTROLLERS_GLOBAL)
    end
    expand_fallback_roots
    collect_extension_auth
    super
  end

  PROJECT_REFERENCE_RE = /<ProjectReference\s[^>]*?Include\s*=\s*"([^"]+)"/i

  # A `FallbackPolicy` is the host's: the controllers of every project it
  # references (`<ProjectReference Include="..\Api\Api.csproj" />`, followed
  # transitively) are served by it. Sonarr sets the policy in `NzbDrone.Host`
  # while its API controllers sit in `Sonarr.Api.V3`.
  private def expand_fallback_roots : Nil
    return if @fallback_roots.empty?
    references = Hash(String, Array(String)).new
    hosts = Set(String).new
    collect_files_by_extension(".csproj").each do |csproj|
      next if base_relative_path(csproj).matches?(TEST_PATH)
      content = read_file(csproj) || next
      dir = Noir::PathScope.expand(File.dirname(csproj))
      hosts << dir if content.matches?(HOST_PROJECT_RE)
      content.scan(PROJECT_REFERENCE_RE) do |match|
        target = Noir::PathScope.expand(File.expand_path(File.dirname(match[1].tr("\\", "/")), dir))
        (references[dir] ||= [] of String) << target
      end
    end
    policy = @fallback_roots.to_a.compact
    covered = project_closure(policy, references)
    # A library a second host serves without the policy is open there: it is
    # not covered, whichever host also loads it.
    open_hosts = hosts.reject { |host| policy.includes?(host) || project_closure([host], references).any? { |dir| policy.includes?(dir) } }
    leaked = project_closure(open_hosts.to_a, references)
    (covered - leaked).each { |dir| @fallback_roots.add(dir) }
  end

  # Web SDK projects and executables are apps; the rest are libraries.
  HOST_PROJECT_RE = /Sdk\s*=\s*"Microsoft\.NET\.Sdk\.Web"|<OutputType>\s*(?:Win)?Exe\s*</i

  private def project_closure(start : Array(String), references : Hash(String, Array(String))) : Set(String)
    seen = Set(String).new
    queue = start.dup
    until queue.empty?
      references[queue.shift]?.try &.each { |target| queue << target if seen.add?(target) }
    end
    seen
  end

  # For every route-builder extension method, whether all of its call sites
  # authorize `{the builder it returns, its this-builder}`:
  #
  #   orders.MapOrdersApi().RequireAuthorization();          # returned builder
  #   app.MapGroup("/x").RequireAuthorization().MapTodos();  # both
  #
  # A convention on a group applies to every group made from it, so a
  # `.RequireAuthorization()` ahead of the call covers everything the
  # extension maps; one after it covers only the builder it returns.
  #
  # A call site: its file, the line its statement starts on, whether it
  # authorizes the returned builder (`result`) and the `this` builder
  # (`receiver`), the line of the authorized declaration the receiver takes
  # that from, if any, the lines of the authorizing statements on the
  # variable the returned builder is assigned to, and whether those are
  # read (`certain`: not a call form this does not read, not a call inside
  # a conditional). Sites are kept per extension name and declaring
  # project, for the call sites in that project or one referencing it.
  record ExtensionSite, path : String, line : Int32, result : Bool, receiver : Bool, declaration : Int32?,
    assignments : Array(Int32), certain : Bool

  # Extensions with a call in the static form (`MapOrdersApi(app)`), which
  # never counted as a call site for the tag.
  @unread_sites = Set(Tuple(String, String?)).new

  private def collect_extension_auth
    @extension_sites.clear
    @unread_sites.clear
    @helper_roots.clear
    @call_patterns.clear
    sources = [] of Tuple(String, String)
    declared_in = Hash(String, Set(String?)).new
    collect_files_by_extension(".cs").each do |path|
      content = read_file(path)
      # A convention helper can sit alone in a file that maps nothing.
      next unless content && (content.includes?("Map") || content.includes?("RouteGroupBuilder"))
      next if base_relative_path(path).matches?(TEST_PATH)
      # Strings blanked: a route template's `{orgId}` must not split a statement.
      code = lexer_for(path).try(&.masked_source) || next
      sources << {path, code}
      code.scan(ROUTE_BUILDER_EXTENSION) { |m| (declared_in[m[1]] ||= Set(String?).new) << nearest_project_root(path, CSPROJ) }
    end
    return if declared_in.empty?
    collect_authorizing_helpers(sources.map(&.[0]))

    alternatives = declared_in.keys.map { |n| Regex.escape(n) }.join('|')
    call_re = /\.\s*(#{alternatives})\s*\(/
    # `MapOrdersApi(app)`: the static call form, whose builder this does not follow.
    static_re = /(?:\A|[;{}(=,]|\breturn|\bawait)\s*(#{alternatives})\s*\((?!\s*this\b)/
    sources.each do |path, code|
      next unless code.matches?(call_re) || code.matches?(static_re)
      auth_call = call_patterns(path)[0]
      visible = visible_roots(nearest_project_root(path, CSPROJ))
      add = ->(name : String, site : ExtensionSite) do
        declared_in[name].each { |root| (@extension_sites[{name, root}] ||= [] of ExtensionSite) << site if visible.includes?(root) }
      end
      code.scan(static_re) do |m|
        declared_in[m[1]].each { |root| @unread_sites << {m[1], root} if visible.includes?(root) }
      end
      # Each statement with the offset of its first non-blank character.
      statements = code.scan(/[^;{}]+/).map { |m| {m[0], m.begin(0) + (m[0].size - m[0].lstrip.size)} }
      statements.each do |statement, start|
        statement.scan(call_re) do |m|
          before = statement[0...m.begin]
          after = statement[m.end..]
          # `.MapA().MapGet("/x", h).RequireAuthorization()` authorizes `/x` alone.
          after = after[0, after.index(/\.\s*Map\w*\s*\(/) || after.size]
          variable = before.match(/\A\s*(?:var\s+|[\w.<>?]+\s+)?(\w+)\s*=(?![=>])/)
          chain = variable ? before[variable.end(0)..] : before
          line = code[0, start].count('\n')
          # `OrdersApi.MapOrdersApi(app)`: the static form again.
          if chain.matches?(/\A\s*[A-Z][\w.]*\s*\z/) && after.matches?(/\A\s*[^\s)]/)
            add.call(m[1], ExtensionSite.new(path, line, false, false, nil, [] of Int32, false))
            next
          end
          # `.AllowAnonymous()` on the chain lifts the authorization it inherits.
          anonymous = before.matches?(MINIMAL_API_ALLOW_ANON) || after.matches?(MINIMAL_API_ALLOW_ANON)
          before_auth = !anonymous && before.matches?(auth_call)
          declared = nil
          # `admin.MapGroup("/users").MapUsers()`: a child group takes `admin`'s
          # conventions, from its nearest declaration in scope.
          if !before_auth && !anonymous && (receiver = chain.match(/\A\s*(\w+)\s*(?:\z|\.\s*MapGroup\s*\()/))
            declaration = /\A\s*(?:var\s+|[\w.<>?]+\s+)?#{Regex.escape(receiver[1])}\s*=(?![=>])/
            found = statements.reverse_each.find { |s, offset| offset < start && s.matches?(declaration) && in_scope?(code, offset, start) }
            if found && found[0].matches?(auth_call) && !found[0].matches?(MINIMAL_API_ALLOW_ANON)
              before_auth = true
              declared = code[0, found[1]].count('\n')
            end
          end
          assignments = variable && !anonymous ? assigned_conventions(code, statements, start, variable[1], auth_call) : [] of Int32
          result = !anonymous && (before_auth || after.matches?(auth_call) || !assignments.empty?)
          add.call(m[1], ExtensionSite.new(path, line, result, before_auth, declared, assignments, !conditional?(code, start)))
        end
      end
    end
  end

  # `var api = app.MapOrders(); api.RequireAuthorization();`: the lines of
  # the statements of their own on `variable`, later in the same block, that
  # authorize it. None once the variable is assigned again or opened with
  # `AllowAnonymous`.
  private def assigned_conventions(code : String, statements : Array(Tuple(String, Int32)), start : Int32,
                                   variable : String, auth_call : Regex) : Array(Int32)
    name = Regex.escape(variable)
    convention = Regex.new("\\A\\s*#{name}\\s*#{auth_call.source}")
    lines = [] of Int32
    depth = 0
    last = start
    statements.each do |later, offset|
      next if offset <= start
      between = code[last...offset]
      depth += between.count('{') - between.count('}')
      last = offset
      break if depth < 0
      return [] of Int32 if later.matches?(/\A\s*#{name}\s*=(?![=>])/) || (later.matches?(/\A\s*#{name}\s*\./) && later.matches?(MINIMAL_API_ALLOW_ANON))
      next if depth != 0 || !later.matches?(convention) || later.matches?(MINIMAL_API_ALLOW_ANON)
      lines << code[0, offset].count('\n')
    end
    lines
  end

  # Whether `from` (a statement start) sits in a block enclosing `to`: no
  # brace between them closes a block opened before `from`.
  private def in_scope?(code : String, from : Int32, to : Int32) : Bool
    depth = 0
    code[from...to].each_char do |char|
      depth += 1 if char == '{'
      depth -= 1 if char == '}'
      return false if depth < 0
    end
    true
  end

  CONDITIONAL_HEAD = /\b(?:if|else|switch|case|while|for|foreach|do|catch)\b/

  # Whether the statement at `offset` of masked `code` runs only under a
  # condition: it is itself a branch or ternary, or a block it sits in is
  # headed by `if`, `else`, `switch`, a loop or `catch`.
  private def conditional?(code : String, offset : Int32) : Bool
    head_start = (code.rindex(/[;{}]/, offset - 1) || -1) + 1
    statement_end = code.index(/[;{}]/, offset) || code.size
    return true if code[head_start...statement_end].matches?(/#{CONDITIONAL_HEAD.source}|\?/)
    depth = 0
    (offset - 1).downto(0) do |i|
      case code[i]
      when '}' then depth += 1
      when '{'
        if depth == 0
          head = code[((code.rindex(/[;{}]/, i - 1) || -1) + 1)...i]
          return true if head.matches?(CONDITIONAL_HEAD)
        else
          depth -= 1
        end
      end
    end
    false
  end

  # Authorizing helper name -> the project roots declaring it.
  @helper_roots = Hash(String, Set(String?)).new
  # Per project root: the auth-call and group-declaration patterns that
  # include the helpers it can call (its own and its referenced projects').
  @call_patterns = Hash(String?, Tuple(Regex, Regex)).new
  @project_references : Hash(String, Array(String))? = nil

  # Route-builder extensions whose returned builder carries authorization,
  # so a call to one reads like `.RequireAuthorization()` on the chain:
  #
  #   static RouteGroupBuilder WithApiDefaults(this RouteGroupBuilder group)
  #   { group.RequireAuthorization(policy); return group; }
  #   static RouteGroupBuilder MapScopedGroup(this IEndpointRouteBuilder e)
  #   { var group = e.MapGroup(""); group.RequireAuthorization(); return group; }
  #
  # Helpers built on helpers are found by iterating to a fixpoint.
  private def collect_authorizing_helpers(paths : Array(String)) : Nil
    bodies = [] of Tuple(String?, String, String, Bool)
    paths.each do |path|
      masked = lexer_for(path).try(&.masked_source) || next
      next unless masked.includes?("this")
      root = nearest_project_root(path, CSPROJ)
      masked.scan(ROUTE_BUILDER_EXTENSION) do |m|
        open = masked.match(/\G[^)]*\)\s*(?:where\s[^{=;]*)?(\{|=>)/, m.end(0)) || next
        start = open.end(0)
        if open[1] == "=>"
          bodies << {root, m[1], masked[start...(masked.index(';', start) || masked.size)], true}
        elsif close = closing_brace(masked, start - 1)
          bodies << {root, m[1], masked[start...close], false}
        end
      end
    end
    found = Set(Tuple(String?, String)).new
    5.times do
      fresh = bodies.select do |root, name, body, expression|
        !found.includes?({root, name}) && authorizes_result?(body, expression, visible_helpers(root, found))
      end
      break if fresh.empty?
      fresh.each { |root, name, _, _| found << {root, name} }
    end
    found.each { |root, name| (@helper_roots[name] ||= Set(String?).new) << root }
  end

  # The helper names of `found` a project at `root` can call: declared in it
  # or in a project it references.
  private def visible_helpers(root : String?, found : Set(Tuple(String?, String))) : Set(String)
    visible = visible_roots(root)
    found.select { |declared, _| visible.includes?(declared) }.map(&.[1]).to_set
  end

  private def visible_roots(root : String?) : Set(String?)
    roots = Set(String?){root}
    project_closure([root], project_references).each { |dir| roots << dir } if root
    roots
  end

  private def call_patterns(path : String) : Tuple(Regex, Regex)
    root = nearest_project_root(path, CSPROJ)
    @call_patterns[root] ||= begin
      visible = visible_roots(root)
      names = @helper_roots.select { |_, roots| roots.any? { |declared| visible.includes?(declared) } }.keys
      if names.empty?
        {MINIMAL_API_REQUIRE_AUTH, GROUP_DECLARATION_RE}
      else
        alternatives = names.map { |name| Regex.escape(name) }.join('|')
        {/\.\s*(?:RequireAuthorization|#{alternatives})\s*\(/, /\b(\w+)\s*=\s*[\w.]*(?:MapGroup|#{alternatives})\s*\(/}
      end
    end
  end

  # `<ProjectReference>` edges between the scan's non-test projects.
  private def project_references : Hash(String, Array(String))
    @project_references ||= begin
      references = Hash(String, Array(String)).new
      collect_files_by_extension(".csproj").each do |csproj|
        next if base_relative_path(csproj).matches?(TEST_PATH)
        content = read_file(csproj) || next
        dir = Noir::PathScope.expand(File.dirname(csproj))
        content.scan(PROJECT_REFERENCE_RE) do |match|
          target = Noir::PathScope.expand(File.expand_path(File.dirname(match[1].tr("\\", "/")), dir))
          (references[dir] ||= [] of String) << target
        end
      end
      references
    end
  end

  private def closing_brace(text : String, open : Int32) : Int32?
    depth = 0
    (open...text.size).each do |i|
      case text[i]
      when '{' then depth += 1
      when '}'
        depth -= 1
        return i if depth == 0
      end
    end
    nil
  end

  # Whether the builder an extension body returns is authorized: the
  # returned chain ends authorized, or the returned variable was declared
  # authorized or had an authorizing call as the first link of a statement
  # of its own. Only top-level statements count; a conditional one does not.
  private def authorizes_result?(body : String, expression : Bool, helpers : Set(String)) : Bool
    return chain_result_authorized?(body, helpers) if expression
    statements = top_level_statements(body)
    returned = statements.reverse_each.compact_map(&.match(/\A\s*return\s+(.+)\z/m).try(&.[1])).first? || return false
    variable = returned.strip
    return chain_result_authorized?(returned, helpers) unless variable.matches?(/\A\w+\z/)
    statements.any? do |statement|
      if declared = statement.match(/\A\s*(?:var|[\w<>]+)\s+#{variable}\s*=\s*(.+)\z/m)
        chain_result_authorized?(declared[1], helpers)
      elsif statement.matches?(/\A\s*#{variable}\s*\./)
        links = chain_links(statement)
        first_map = links.index(&.starts_with?("Map")) || links.size
        links.first(first_map).any? { |link| authorizing_link?(link, helpers) }
      else
        false
      end
    end
  end

  # An authorizing link after the last route or group map of the chain.
  private def chain_result_authorized?(chain : String, helpers : Set(String)) : Bool
    links = chain_links(chain)
    last_auth = links.rindex { |link| authorizing_link?(link, helpers) } || return false
    last_map = links.rindex { |link| link.starts_with?("Map") && !helpers.includes?(link) }
    last_map.nil? || last_auth > last_map
  end

  private def authorizing_link?(link : String, helpers : Set(String)) : Bool
    link == "RequireAuthorization" || helpers.includes?(link)
  end

  private def chain_links(chain : String) : Array(String)
    chain.scan(/\.\s*(\w+)\s*(?:<[^<>;]*>\s*)?\(/).map(&.[1])
  end

  private def top_level_statements(body : String) : Array(String)
    statements = [] of String
    depth = 0
    start = 0
    body.each_char_with_index do |char, i|
      case char
      when '(', '{', '[' then depth += 1
      when ')', ']'      then depth -= 1
      when '}'
        depth -= 1
        # A block statement (`if (x) { ... }`) ends at its brace.
        if depth == 0
          statements << body[start..i]
          start = i + 1
        end
      when ';'
        if depth == 0
          statements << body[start...i]
          start = i + 1
        end
      end
    end
    statements
  end

  private def check_endpoint(endpoint : Endpoint)
    # Razor markup is read by `check_razor_endpoint`, never as C#.
    return check_razor_endpoint(endpoint) if endpoint.details.technology == "cs_razor"
    endpoint.details.code_paths.each do |path_info|
      # Strings and comments blanked: a commented-out `[Authorize]` or a
      # `}` inside a literal reads as nothing.
      lines = lexer_for(path_info.path).try(&.masked_lines)
      next if lines.nil?
      line_num = path_info.line
      next if line_num.nil?
      # Skip stale/out-of-range line refs: a line beyond the content we
      # read would crash the lines[idx] walks below with IndexError.
      next if line_num < 1 || line_num > lines.size
      line_idx = line_num - 1
      # The controller's own declaration only supplies its attributes and
      # project (`owner_chain`); its body is not the inherited action's.
      next if owner_declaration?(endpoint, path_info, lines, line_idx)

      # Check for [AllowAnonymous] on this action or its controller:
      # anonymous access wins over any [Authorize] in ASP.NET Core.
      # A minimal API route sits in a statement: ASP.NET reads no attribute
      # of the member or class declaring it (a one-line `[Authorize] void
      # Map(...) { app.MapGet(...); }`, an `[AllowAnonymous] static class
      # AdminEndpoints`), only the handler's and the route's conventions.
      statement_route = ROUTE_STATEMENT_TECHS.includes?(endpoint.details.technology)
      class_attrs = statement_route ? [] of Attr : class_attributes(path_info.path, line_idx)
      action_attrs = statement_route ? [] of Attr : member_attributes(path_info.path, line_idx)
      # `[Authorize]`/`[AllowAnonymous]` are inherited: a controller takes
      # them from its base classes too.
      chain, project_file = owner_chain(endpoint, class_chain(path_info.path, line_idx), path_info.path)
      chain = [] of ClassDecl if statement_route
      lists = [action_attrs] + chain.map(&.attributes)
      # `[AllowAnonymous]` lifts `[Authorize]` and app-wide policies, not a
      # filter that does not read it, nor a refusal the action makes itself.
      if has_allow_anonymous?(lines, line_idx, action_attrs) || anonymous?(class_attrs) ||
         chain.any? { |decl| anonymous?(decl.attributes) } ||
         derived_attribute(lists, :anonymous)
        if tag = permission_filter_guard(lists)
          endpoint.add_tag(tag)
          return
        end
        if tag = filter_attribute_guard(lists, anonymous: true)
          endpoint.add_tag(tag)
          return unless tag.name == "authz"
        end
        if refusal = action_refusal(path_info.path, line_idx)
          endpoint.add_tag(refusal_tag(refusal))
        end
        return
      end

      # The tag names the first layer found; its requirement holds every
      # layer, since ASP.NET requires all of them.
      layered = -> { layered_requires(path_info.path, lines, line_idx, action_attrs, chain, project_file, endpoint.details.technology) }

      # Check Minimal API fluent .AllowAnonymous() first — in ASP.NET Core,
      # AllowAnonymous overrides [Authorize] even when chained after an inline
      # [Authorize] attribute on a Minimal API route handler. Guard to Map*
      # lines so a controller action never reads a later route's AllowAnonymous.
      is_minimal_api = lines[line_idx].matches?(/\.\s*Map(?:Get|Post|Put|Delete|Patch|Methods|Fallback)\s*\(/)
      fluent_description = is_minimal_api ? check_minimal_api_fluent(path_info.path, lines, line_idx) : nil
      return if fluent_description == ""

      # Check method-level [Authorize]
      description = check_method_attributes(lines, line_idx, action_attrs)
      if description
        endpoint.add_tag(guard_tag("Protected by #{description}", layered.call))
        return
      end

      # Check Minimal API fluent .RequireAuthorization() on the route statement
      fluent_description = check_minimal_api_fluent(path_info.path, lines, line_idx) unless is_minimal_api
      return if fluent_description == ""
      if fluent_description
        endpoint.add_tag(guard_tag("Protected by #{fluent_description}", layered.call))
        return
      end

      # Check class-level [Authorize] (applies to all actions)
      description = authorize_description(class_attrs)
      if description
        endpoint.add_tag(guard_tag("Protected by #{description} (class-level)", layered.call))
        return
      end
      chain.each do |decl|
        description ||= authorize_description(decl.attributes)
        if description
          endpoint.add_tag(guard_tag("Protected by #{description} (#{decl.name == chain.first.name ? "class-level" : "inherited from #{decl.name}"})", layered.call))
          return
        end
      end

      # A custom attribute that derives `AuthorizeAttribute`
      # (`class ApiPermissionAttribute : AuthorizeAttribute`) is one.
      if derived = derived_attribute(lists, :authorize)
        endpoint.add_tag(guard_tag("Protected by [#{derived[0]}] (derives AuthorizeAttribute)", layered.call))
        return
      end

      # A filter attribute the scan declares, judged by its definition.
      # One that configuration can open (`authz`) leaves the harder checks
      # below to be read too.
      if tag = filter_attribute_guard(lists, anonymous: false)
        endpoint.add_tag(tag)
        return unless tag.name == "authz"
      end

      root = nearest_project_root(project_file, CSPROJ)
      if @fallback_roots.includes?(root)
        endpoint.add_tag(Tag.new("auth", "Protected by ASP.NET FallbackPolicy (RequireAuthenticatedUser)", "aspnet_auth"))
        return
      end
      if @controllers_global_roots.includes?(root) && CONTROLLER_TECHS.includes?(endpoint.details.technology)
        endpoint.add_tag(Tag.new("auth", "Protected by ASP.NET global authorization for controllers", "aspnet_auth"))
        return
      end

      # Check action body for auth checks. A caller check next to some
      # refusal may refuse signed-in callers only, so it is left unread.
      if description = check_action_body(lines, line_idx)
        description = "Protected by #{description}"
        endpoint.add_tag(Tag.new("auth", description, "aspnet_auth", requires: [Access::Clause.unresolved(description, description)]))
        return
      end
      if refusal = action_refusal(path_info.path, line_idx)
        endpoint.add_tag(refusal_tag(refusal))
        return
      end
    end
  end

  # ---- what the guards require -------------------------------------------

  # Never an empty requirement: that reads as open to anyone.
  private def guard_tag(description : String, requires : Array(Access::Clause)) : Tag
    requires = [Access::Clause.unresolved(description, description)] if requires.empty?
    Tag.new("auth", description, "aspnet_auth", requires: requires)
  end

  # A refusal of a caller who is not signed in requires signing in plus a
  # condition noir does not read; one a setting can lift is unread.
  private def refusal_tag(refusal : Tuple(String, Symbol)) : Tag
    description = "Protected by #{refusal[0]}"
    unread = Access::Clause.unresolved(description, description)
    requires = refusal[1] == :auth ? [Access::Clause.new([Access::Atom.new(:authenticated)], description), unread] : [unread]
    Tag.new("auth", description, "aspnet_auth", requires: requires)
  end

  private def default_policy : Access::CNF
    AspnetAccess.default_policy(@default_policy)
  end

  # Every authorization layer ASP.NET applies to the action, all of them
  # required: each `[Authorize]` on the action, its class and base classes
  # or the route's handler lambda, the route's and its groups'
  # `RequireAuthorization`, an attribute deriving `AuthorizeAttribute`, a
  # refusing filter, and the controllers-wide convention. `AllowAnonymous`
  # on any level of a route's group chain lifts them all.
  private def layered_requires(path : String, lines : Array(String), line_idx : Int32, action_attrs : Array(Attr),
                               chain : Array(ClassDecl), project_file : String, technology : String?) : Array(Access::Clause)
    default = default_policy
    clauses = attribute_clauses([{action_attrs, path}] + chain.map { |decl| {decl.attributes, decl.path} }, default)
    statement = minimal_api_statement(lines, line_idx).try { |text| bounded(text) }
    if statement
      clauses.concat(statement_authorize(path, line_idx, statement, default))
      handler = handler_clauses(path, line_idx, statement, default)
      return handler if handler.any?(&.any_of.any?(&.kind.anonymous?))
      clauses.concat(handler)
    end
    # From a controller action, the statement walk runs on past the action,
    # so only a route statement's `AllowAnonymous` is its own.
    open = !fluent_requires(path, lines, line_idx, clauses)
    if open && (statement || ROUTE_STATEMENT_TECHS.includes?(technology))
      return [Access::Clause.new([Access::Atom.new(:anonymous)], "AllowAnonymous on the route or its group")]
    end
    if CONTROLLER_TECHS.includes?(technology) && @controllers_global_roots.includes?(nearest_project_root(project_file, CSPROJ))
      source = "ASP.NET global authorization for controllers"
      clauses << Access::Clause.unresolved(source, source)
    end
    # Layers that require the same thing (each floored `authenticated`)
    # need it once.
    clauses.uniq(&.any_of)
  end

  # Whether `[Authorize]` in `file` names an `AuthorizeAttribute` the
  # project declares, whose arguments mean what its body says.
  private def own_authorize?(file : String) : Bool
    !class_decls("AuthorizeAttribute", file).empty?
  end

  STATEMENT_AUTHORIZE = /\[(?:[^\[\]]*,\s*)?Authorize\s*(?=[(,\]])/
  MAP_CALL            = /\.\s*Map(?:Get|Post|Put|Delete|Patch|Methods)\s*\(/

  # `statement` through its first `;` outside a block: on input that does
  # not compile, `statement_at` runs on into later statements.
  private def bounded(statement : String) : String
    depth = 0
    statement.each_char_with_index do |char, i|
      case char
      when '{' then depth += 1
      when '}' then depth -= 1
      when ';' then return statement[0..i] if depth <= 0
      end
    end
    statement
  end

  # The authorization attribute layers of an MVC action or a Razor page,
  # each attribute list with its file: `[Authorize]`, a `TypeFilter` /
  # `ServiceFilter` (unread), and a filter whose definition refuses callers.
  private def attribute_clauses(layers : Array(Tuple(Array(Attr), String)), default : Access::CNF) : Array(Access::Clause)
    clauses = [] of Access::Clause
    layers.each do |attrs, file|
      attrs.each do |attr|
        clauses.concat(authorize_clauses(attr, file, default))
        if attr.name.in?("TypeFilter", "ServiceFilter")
          source = "[#{attr.text}]"
          clauses << Access::Clause.unresolved(source, source, file, attr.line + 1)
        end
      end
    end
    each_filter_guard(layers.map(&.[0]), anonymous: false) do |attr, description, configurable|
      source = "[#{attr.text}] (#{description})"
      clauses << Access::Clause.new([Access::Atom.new(:authenticated)], source) unless configurable
      clauses << Access::Clause.unresolved("[#{attr.text}]", source)
    end
    clauses
  end

  # `[Authorize]`, or an attribute deriving `AuthorizeAttribute`, as one
  # authorization layer; nothing for any other attribute.
  private def authorize_clauses(attr : Attr, file : String, default : Access::CNF) : Array(Access::Clause)
    source = "[#{attr.text}]"
    if attr.name == "Authorize" && !own_authorize?(file)
      Access.clauses(AspnetAccess.authorize(attr.argument_text, default), source, file, attr.line + 1)
    elsif attr.name == "Authorize" || derives?(attr, :authorize)
      Access.clauses(AspnetAccess.floor([[Access::Atom.new(:unresolved, source)]]), source, file, attr.line + 1)
    else
      [] of Access::Clause
    end
  end

  # A method-group handler (`app.MapGet("/x", Handlers.Secret)`): ASP.NET
  # adds the method's own attributes to the endpoint's metadata
  # (`RouteEndpointDataSource`: `handler.Method.GetCustomAttributes()`), not
  # its class's, and runs no MVC filter. An `[AllowAnonymous]` there lifts
  # every layer and comes back as an `anonymous` clause. A handler the scan
  # does not declare exactly once stays unread.
  private def handler_clauses(path : String, line_idx : Int32, statement : String, default : Access::CNF) : Array(Access::Clause)
    call = statement.match(MAP_CALL) || return [] of Access::Clause
    code = code_statement(path, line_idx, statement.size)
    close = Noir::CSharpLexer.new(code).matching_delimiter(call.end(0) - 1) || return [] of Access::Clause
    handler = AspnetAccess.method_group(code[call.end(0)...close]) || return [] of Access::Clause
    source = "attributes of the handler #{handler}"
    method, file = handler_method(path, line_idx, handler) || return [Access::Clause.unresolved(source, source, path, line_idx + 1)]
    attrs = method.attributes
    if attrs.any? { |attr| attr.name == "AllowAnonymous" || derives?(attr, :anonymous) }
      return [Access::Clause.new([Access::Atom.new(:anonymous)], "[AllowAnonymous] on the handler #{handler}", file, method.attr_line + 1)]
    end
    attrs.flat_map { |attr| authorize_clauses(attr, file, default) }
  end

  # The one method a method group names, with its file: `M` in the class
  # declaring the route (all parts of a `partial` one), `A.M` in class `A`
  # as C# lookup finds it from `path`. Nil when there is none, several
  # (overloads), or a local function or delegate of the same name in the
  # enclosing member could be meant.
  private def handler_method(path : String, line_idx : Int32, handler : String) : Tuple(Noir::CSharpDecl::Member, String)?
    names = handler.split('.').map(&.strip.lchop('@'))
    # `App.Admin.H.Get`: a namespace or nesting this does not follow.
    return if names.size > 2
    name = names.pop
    types = [] of Tuple(Noir::CSharpDecl::TypeDecl, String)
    if owner = names.last?
      visible = visible_roots(nearest_project_root(path, CSPROJ))
      class_decls(owner, path).each do |decl|
        next unless visible.includes?(nearest_project_root(decl.path, CSPROJ))
        declarations(decl.name, [decl.path]).each { |_, type| types << {type, decl.path} }
      end
    else
      type = enclosing_class(path, line_idx) || return
      return if local_callable?(path, type, line_idx, name)
      if type.partial?
        key = partial_key(type, nearest_project_root(path, CSPROJ))
        (class_files[type.name]? || [] of String).each do |file|
          declarations(type.name, [file]).each do |_, part|
            types << {part, file} if part.partial? && partial_key(part, nearest_project_root(file, CSPROJ)) == key
          end
        end
      else
        types << {type, path}
      end
    end
    found = types.flat_map { |candidate, file| candidate.methods.select(&.name.== name).map { |method| {method, file} } }
    found.uniq! { |method, file| {file, method.line} }
    found.first if found.size == 1
  end

  # A parameter, local function or delegate named `name` in the member
  # enclosing `line_idx`, which a bare method group would name before a
  # method.
  private def local_callable?(path : String, type : Noir::CSharpDecl::TypeDecl, line_idx : Int32, name : String) : Bool
    member = type.members.find { |candidate| candidate.line <= line_idx && line_idx <= candidate.end_line } || return false
    masked = lexer_for(path).try(&.masked_lines) || return false
    # From the signature on: a parameter of that name counts too.
    body = masked[member.line..member.end_line].join('\n')
    body.matches?(/\b[\w.]+(?:<[^<>()]*>)?[?\[\]]*\s+#{Regex.escape(name)}\s*(?:\(|=[^=>]|[,)])/)
  end

  # `[Authorize(...)]` on a route's handler lambda.
  private def statement_authorize(path : String, line_idx : Int32, statement : String, default : Access::CNF) : Array(Access::Clause)
    code = code_statement(path, line_idx, statement.size)
    lexer = Noir::CSharpLexer.new(code)
    clauses = [] of Access::Clause
    statement.scan(STATEMENT_AUTHORIZE) do |found|
      open = found.end(0)
      args = nil
      if statement[open]? == '('
        close = lexer.matching_delimiter(open) || next
        args = code[open + 1...close]
      end
      source = args ? "[Authorize(#{args})]" : "[Authorize]"
      if own_authorize?(path)
        clauses.concat(Access.clauses(AspnetAccess.floor([[Access::Atom.new(:unresolved, source)]]), source, path, line_idx + 1))
      else
        clauses.concat(Access.clauses(AspnetAccess.authorize(args, default), source, path, line_idx + 1))
      end
    end
    clauses
  end

  # The requirements of every `RequireAuthorization` the route at
  # `route_line` takes: its own, each convention of its group (a convention
  # applies however late it is added), and its group's declaration in the
  # same method, up the chain. A builder made elsewhere (a parameter, a
  # field) carries conventions this does not see. False when a level allows
  # anonymous callers.
  private def fluent_requires(path : String, lines : Array(String), route_line : Int32, clauses : Array(Access::Clause),
                              depth : Int32 = 0, chain : Array(String) = [] of String, origin : Int32 = route_line) : Bool
    statement = bounded(statement_at(lines, route_line))
    return false if statement.matches?(MINIMAL_API_ALLOW_ANON)
    clauses.concat(authorization_calls(path, route_line, statement))
    return true if depth >= 5
    receiver = (statement.match(MINIMAL_API_RECEIVER) || statement.match(GROUP_DECLARATION_RECEIVER)).try(&.[1]) || return true
    chain << receiver
    index = fluent_index(path, lines)
    group_statement_lines(index, route_line, receiver, later: true).each do |idx|
      clauses.concat(authorization_calls(path, idx, bounded(statement_at(lines, idx))))
    end
    member = nearest_before(index.members, route_line) { |idx| index.depth[idx] < index.depth[route_line] }
    if declaration = nearest_before(index.groups[receiver]?, route_line) { |idx| member.nil? || idx > member }
      return fluent_requires(path, lines, declaration, clauses, depth + 1, chain, origin)
    end
    # Inside a route-builder extension, its call site's authorization.
    clauses.concat(extension_clauses(path, lines, origin, chain))
    unless app_builder?(path, lines, receiver, member, route_line)
      source = "the conventions of #{receiver}, a builder made outside this method"
      clauses << Access::Clause.unresolved(source, source, path, route_line + 1)
    end
    true
  end

  @app_builders = Hash(Tuple(String, Int32, String), Int32).new

  # Whether `receiver` is the app itself, which carries no group
  # conventions: a `WebApplication` parameter, the `UseEndpoints` lambda's,
  # or a local built (`builder.Build()`) in the same scope before the route.
  private def app_builder?(path : String, lines : Array(String), receiver : String, member : Int32?, route_line : Int32) : Bool
    name = Regex.escape(receiver)
    return true if member && lines[member, 3].join(' ').matches?(/\bWebApplication\s+#{name}\b/)
    from = member || 0
    found = @app_builders[{path, from, receiver}] ||= begin
      app = /\b#{name}\s*=\s*(?:[^;=]*\.Build\s*\(\s*\)|WebApplication\.Create\b)|\bUseEndpoints\s*\(\s*#{name}\s*=>/
      (from...lines.size).find { |idx| lines[idx].includes?(receiver) && lines[idx].matches?(app) } || -1
    end
    found >= 0 && found <= route_line
  end

  # `.RequireAuthorization(...)` calls in a statement, read from its
  # unmasked text. An authorizing helper's body is not read.
  WITH_METADATA = /\.\s*WithMetadata\s*\(/

  # `.RequireAuthorization(...)` and `.WithMetadata(...)` calls in a
  # statement, read from its unmasked text. An authorizing helper's body,
  # and a call whose `)` is missing, are not read.
  private def authorization_calls(path : String, line_idx : Int32, statement : String) : Array(Access::Clause)
    clauses = [] of Access::Clause
    pattern = call_patterns(path)[0]
    return clauses unless statement.matches?(pattern) || statement.matches?(WITH_METADATA)
    code = code_statement(path, line_idx, statement.size)
    lexer = Noir::CSharpLexer.new(code)
    {pattern, WITH_METADATA}.each do |calls|
      statement.scan(calls) do |call|
        open = call.end(0) - 1
        name = call[0][/\w+/]
        close = lexer.matching_delimiter(open)
        args = close ? code[open + 1...close].strip : ""
        source = close ? ".#{name}(#{args})" : code[call.begin(0)..].strip
        unread = [[Access::Atom.new(:unresolved, source)]]
        cnf =
          if name == "WithMetadata"
            close ? AspnetAccess.metadata(args, default_policy) : unread
          elsif close && name == "RequireAuthorization"
            AspnetAccess.require_authorization(args, default_policy)
          else
            AspnetAccess.floor(unread)
          end
        clauses.concat(Access.clauses(cnf, source, path, line_idx + 1))
      end
    end
    clauses
  end

  # The statement `statement_at` read from masked lines, from the same
  # columns of the source with only comments blanked.
  private def code_statement(path : String, line_idx : Int32, size : Int32) : String
    code = lexer_for(path).try(&.code_lines) || return ""
    code[line_idx, STATEMENT_LINES + 1].join(' ')[0, size]
  end

  # ---- inherited attributes and custom filters ---------------------------

  # A class declaration the scan holds: its attributes, its base class,
  # and the file declaring it.
  alias Attr = Noir::CSharpDecl::Attribute
  record ClassDecl, name : String, attributes : Array(Attr), base : String?, path : String

  CLASS_DECL_NAME_RE = /\bclass\s+([A-Z]\w*)/
  USING_RE           = /^\s*(?:global\s+)?using\s+([\w.]+)\s*;/m
  # An MVC filter refusing the request: an authentication challenge, a
  # forbid, or a 401/403 status.
  FILTER_REFUSAL_RE = /\b\w+\.Result\s*=\s*new\s+(?:ChallengeResult|ForbidResult|UnauthorizedResult|UnauthorizedObjectResult)\b|\b\w+\.Result\s*=\s*new\s+StatusCodeResult\s*\(\s*(?:40[13]\b|StatusCodes\.Status40[13]|\(int\)\s*HttpStatusCode\.(?:Unauthorized|Forbidden))/
  TYPEOF_RE         = /\btypeof\s*\(\s*(\w+)\s*\)/

  @class_files : Hash(String, Array(String))? = nil
  @class_decls = Hash(String, Array(ClassDecl)).new
  @class_bodies = Hash(String, String?).new
  @filter_guards = Hash(String, Tuple(String, Bool)?).new
  @lexers = Hash(String, Noir::CSharpLexer).new
  @units = Hash(String, Noir::CSharpDecl::Unit).new

  private def class_files : Hash(String, Array(String))
    @class_files ||= begin
      index = Hash(String, Array(String)).new
      collect_files_by_extension(".cs").each do |path|
        next if base_relative_path(path).matches?(TEST_PATH)
        content = read_file(path) || next
        next unless content.includes?("class")
        content.scan(CLASS_DECL_NAME_RE) do |m|
          files = index[m[1]] ||= [] of String
          files << path unless files.includes?(path)
        end
      end
      index
    end
  end

  private def lexer_for(path : String) : Noir::CSharpLexer?
    @lexers[path] ||= Noir::CSharpLexer.new(read_file(path) || return)
  end

  private def unit_for(path : String) : Noir::CSharpDecl::Unit?
    @units[path] ||= Noir::CSharpDeclParser.parse(lexer_for(path) || return)
  end

  private def file_namespace(path : String) : String
    unit_for(path).try(&.types.first?).try(&.namespace) || ""
  end

  # Every class declaration of `name` in `paths`.
  private def declarations(name : String, paths : Array(String)) : Array(Tuple(ClassDecl, Noir::CSharpDecl::TypeDecl))
    found = [] of Tuple(ClassDecl, Noir::CSharpDecl::TypeDecl)
    paths.each do |path|
      unit_for(path).try &.types.each do |type|
        next unless type.kind == "class" && type.name == name
        found << {ClassDecl.new(name, type.attributes, type.base_name, path), type}
      end
    end
    found
  end

  # The declaration(s) base class `name` reaches from the file at `from`:
  # the scanned declarations in the first namespace C# lookup finds it in
  # (the file's namespace and its parents, then its `using`s, then the
  # global one), the parts of a `partial` type merged. Empty when the scan
  # does not declare it, or when the namesakes in reach are unrelated types.
  private def class_decls(name : String, from : String) : Array(ClassDecl)
    @class_decls["#{from}\0#{name}"] ||= begin
      found = declarations(name, class_files[name]? || [] of String)
      namespace = file_namespace(from)
      segments = namespace.split('.')
      scopes = (1..segments.size).map { |n| segments[0, segments.size - n + 1].join('.') }
      scopes.concat((read_file(from) || "").scan(USING_RE).map(&.[1]))
      scopes << ""
      by_namespace = found.group_by { |entry| file_namespace(entry[0].path) }
      scope = scopes.find { |candidate| by_namespace.has_key?(candidate) }
      # A namespace the scan cannot see imported (a project `<Using>`):
      # still one type when every namesake sits in one namespace.
      scope ||= by_namespace.keys.first if by_namespace.size == 1
      entries = scope ? by_namespace[scope] : [] of Tuple(ClassDecl, Noir::CSharpDecl::TypeDecl)
      entries.size == 1 || (entries.size > 1 && entries.all?(&.[1].partial?)) ? entries.map(&.[0]) : [] of ClassDecl
    end
  end

  # An action a controller inherits is declared in its base class's file; the
  # controller's own attributes govern it too, so its class (and bases) lead
  # the chain, and its project decides the app-wide policy. The analyzer records
  # the controller's declaration as a further code path of the endpoint.
  private def owner_chain(endpoint : Endpoint, chain : Array(ClassDecl), file : String) : Tuple(Array(ClassDecl), String)
    owner = endpoint.handler.try(&.name.partition('.')[0])
    return {chain, file} if owner.nil? || chain.empty? || chain.first.name == owner
    endpoint.details.code_paths.each do |info|
      line = info.line || next
      owner_chain = class_chain(info.path, line - 1)
      return {owner_chain + chain, info.path} if owner_chain.first?.try(&.name) == owner
    end
    {chain, file}
  end

  private def owner_declaration?(endpoint : Endpoint, info : PathInfo, lines : Array(String), idx : Int32) : Bool
    return false if endpoint.details.code_paths.size < 2 || endpoint.details.code_paths.first == info
    handler = endpoint.handler || return false
    owner = handler.name.partition('.')[0]
    return false unless class_chain(info.path, idx).first?.try(&.name) == owner
    handler_path = handler.path || return false
    handler_line = handler.line || return false
    class_chain(handler_path, handler_line - 1).first?.try(&.name) != owner
  end

  # The class whose declaration spans `line` (0-based), innermost first.
  private def enclosing_class(path : String, line : Int32) : Noir::CSharpDecl::TypeDecl?
    type = unit_for(path).try(&.type_at(line))
    while type && type.kind != "class"
      type = type.outer
    end
    type
  end

  alias PartialKey = Tuple(String?, String, String?, Array(String))
  @partial_groups = Hash(String, Hash(PartialKey, ClassDecl)).new

  # The `partial` class `type` (declared in `path`) as one declaration: the
  # attributes of every part with its name in the same project, namespace,
  # containing type and type parameters, and the first base any part names.
  # Grouped once per class name, so a controller split over many files
  # stays linear.
  private def merged_partial(type : Noir::CSharpDecl::TypeDecl, path : String) : ClassDecl?
    groups = @partial_groups[type.name] ||= begin
      parts = Hash(PartialKey, Array(ClassDecl)).new
      (class_files[type.name]? || [] of String).each do |file|
        root = nearest_project_root(file, CSPROJ)
        declarations(type.name, [file]).each do |decl, part|
          (parts[partial_key(part, root)] ||= [] of ClassDecl) << decl if part.partial?
        end
      end
      parts.transform_values do |decls|
        ClassDecl.new(type.name, decls.flat_map(&.attributes), decls.compact_map(&.base).first?, decls.first.path)
      end
    end
    groups[partial_key(type, nearest_project_root(path, CSPROJ))]?
  end

  private def partial_key(type : Noir::CSharpDecl::TypeDecl, root : String?) : PartialKey
    {root, type.namespace, type.type_params, outer_names(type)}
  end

  private def outer_names(type : Noir::CSharpDecl::TypeDecl) : Array(String)
    names = [] of String
    while outer = type.outer
      names << outer.name
      type = outer
    end
    names
  end

  # The class enclosing `method_line`, then each base class the scan
  # declares, nearest first.
  private def class_chain(path : String, method_line : Int32) : Array(ClassDecl)
    type = enclosing_class(path, method_line) || return [] of ClassDecl
    name = type.name
    own = declarations(name, [path]).select { |_, part| part.start_line == type.start_line }.map(&.[0])
    # `[Authorize]` on one part of a `partial` controller governs the actions
    # declared in its other parts.
    merged_partial(type, path).try { |merged| own << merged } if type.partial?
    own + ancestors(own.compact_map(&.base).first?, path, Set{name})
  end

  # Base class `base` as the scan declares it from `from`, then its own
  # bases, nearest first; `seen` stops a cycle.
  private def ancestors(base : String?, from : String, seen : Set(String)) : Array(ClassDecl)
    chain = [] of ClassDecl
    8.times do
      break unless base && seen.add?(base)
      decls = class_decls(base, from)
      break if decls.empty?
      chain.concat(decls)
      base = decls.compact_map(&.base).first?
      from = decls.first.path
    end
    chain
  end

  # The attributes of the member declared at `line` (its attribute lists
  # and signature): none for a line that declares no member, such as a
  # minimal API route statement.
  private def member_attributes(path : String, line : Int32) : Array(Attr)
    unit_for(path).try(&.member_at(line)).try(&.attributes) || [] of Attr
  end

  # The attributes of the class enclosing `line`.
  private def class_attributes(path : String, line : Int32) : Array(Attr)
    enclosing_class(path, line).try(&.attributes) || [] of Attr
  end

  private def anonymous?(attrs : Array(Attr)) : Bool
    attrs.any?(&.name.== "AllowAnonymous")
  end

  AUTHORIZE_KINDS = {
    "Roles"                 => "ASP.NET [Authorize(Roles)]",
    "Policy"                => "ASP.NET [Authorize(Policy)]",
    "AuthenticationSchemes" => "ASP.NET [Authorize(AuthenticationSchemes)]",
  }

  # `[Authorize]`, described by its first property argument.
  private def authorize_description(attrs : Array(Attr)) : String?
    attr = attrs.find(&.name.== "Authorize") || return
    attr.args.first?.try(&.property).try { |kind| AUTHORIZE_KINDS[kind]? } || "ASP.NET [Authorize]"
  end

  # The nearest instance of each attribute on the action, its class or a
  # base class whose definition refuses an anonymous caller. An
  # action-level instance replaces the class-level one, and an instance
  # passing `true` to a `bool` constructor parameter is an opt-out only
  # when the definition skips its check on that flag
  # (`[CheckAccess(ignore: true)]`). `[AllowAnonymous]` (`anonymous`) lifts
  # only a filter whose definition looks for it.
  # ponytail: "nearest instance wins" is the common filter override
  # convention; a filter that combines its instances some other way is
  # read the same.
  private def filter_attribute_guard(lists : Array(Array(Attr)), anonymous : Bool) : Tag?
    each_filter_guard(lists, anonymous) do |attr, description, configurable|
      return Tag.new(configurable ? "authz" : "auth", "Protected by [#{attr.name}] (#{description})", "aspnet_auth")
    end
    nil
  end

  private def each_filter_guard(lists : Array(Array(Attr)), anonymous : Bool, &)
    seen = Set(String).new
    lists.each do |list|
      list.each do |attr|
        name = attr.name
        next unless seen.add?(name)
        verdict = filter_guard(name) || next
        description, configurable = verdict
        next if opt_out?(name, attr.argument_text)
        next if anonymous && filter_definition(name).includes?("AllowAnonymous")
        yield attr, description, configurable
      end
    end
  end

  ATTRIBUTE_BASE_ROOTS = {"AuthorizeAttribute" => :authorize, "IAllowAnonymous" => :anonymous, "AllowAnonymousAttribute" => :anonymous}

  # The first attribute on the action, its class or a base class that is (or
  # derives from, through scanned attributes) ASP.NET's `AuthorizeAttribute`
  # (`:authorize`) or implements `IAllowAnonymous` / derives
  # `AllowAnonymousAttribute` (`:anonymous`): `{name, its arguments}`.
  private def derived_attribute(lists : Array(Array(Attr)), kind : Symbol) : Tuple(String, String?)?
    lists.each do |list|
      list.each do |attr|
        return {attr.name, attr.argument_text} if derives?(attr, kind)
      end
    end
    nil
  end

  private def derives?(attr : Attr, kind : Symbol) : Bool
    attribute_ancestors(attr.name, 0).any? { |ancestor| ATTRIBUTE_BASE_ROOTS[ancestor]? == kind }
  end

  # `[ApiPermissionOrAnonymous(Ids.Read)]`: authorization lets anonymous
  # callers in, but the attribute is also a filter whose definition (or a
  # base's) refuses with 401/403 when the caller lacks the named permission,
  # and which permissions an anonymous caller holds is configuration.
  # ponytail: the refusal's condition is only gated on the body speaking of
  # permissions, not parsed; a header-conditioned 403 in such a body would pass.
  private def permission_filter_guard(lists : Array(Array(Attr))) : Tag?
    lists.each do |list|
      list.each do |attr|
        name = attr.name
        args = attr.argument_text
        next if args.nil? || args.blank?
        ancestors = attribute_ancestors(name, 0)
        next unless ancestors.any? { |ancestor| ATTRIBUTE_BASE_ROOTS[ancestor]? == :authorize }
        refuses = ancestors.any? do |ancestor|
          decl = attribute_decl(ancestor) || next
          body = class_body(decl[0], decl[1]) || ""
          body.matches?(FILTER_REFUSAL_RE) && body.matches?(/[Pp]ermission/)
        end
        next unless refuses
        return Tag.new("authz", "Protected by [#{name}] (refuses callers without the named permission; a setting can grant anonymous callers it)", "aspnet_auth")
      end
    end
    nil
  end

  @attribute_ancestors = Hash(String, Array(String)).new

  # The attribute class and every base-list entry reachable from it through
  # scanned classes (a base the scan does not declare ends the walk).
  private def attribute_ancestors(name : String, depth : Int32) : Array(String)
    return @attribute_ancestors[name] if @attribute_ancestors.has_key?(name)
    found = [name]
    @attribute_ancestors[name] = found # a cycle reads what is collected so far
    if depth < 8 && (decl = attribute_decl(name)) && (lexer = lexer_for(decl[1]))
      head = lexer.masked_source.match(/\bclass\s+#{Regex.escape(decl[0])}\b([^{};]*)\{/).try(&.[1])
      head.try(&.sub(/\A\s*(?:<[^{};]*?>)?\s*(?:\((?:[^()]|\([^()]*\))*\))?\s*:/, "")).try do |bases|
        bases.split(',').each do |entry|
          base = entry.sub(/\(.*\z/m, "").strip.split('.').last
          next if base.empty? || found.includes?(base)
          found << base
          attribute_ancestors(base, depth + 1).each { |ancestor| found << ancestor unless found.includes?(ancestor) }
        end
      end
    end
    found
  end

  # Whether `args` turns the filter off: a `true` bound to a `bool`
  # constructor parameter that the definition stores and returns early on
  # (`IgnoreFilter = ignore` ... `if (_ignoreFilter) return;`). A flag that
  # makes the check stricter (`[RequireLogin(adminOnly: true)]`) is not.
  private def opt_out?(name : String, args : String?) : Bool
    return false unless args && args.matches?(/(?:\A|[,:])\s*true\s*(?:,|\z)/)
    return false unless attribute_decl(name)
    body = filter_definition(name)
    # Constructor parameters: `bool x` ending a parameter, not a field.
    flags = body.scan(/\bbool\s+(\w+)\s*(?:=\s*\w+\s*)?[,)]/).map(&.[1]).to_set
    return false if flags.empty?
    named = args.match(/(\w+)\s*:\s*true/).try(&.[1])
    return false if named && !flags.includes?(named)
    # Fields and properties the flags are stored in.
    3.times do
      body.scan(/\b(\w+)\s*=\s*(\w+)\s*;/) { |assign| flags << assign[1] if flags.includes?(assign[2]) }
    end
    body.scan(/\bif\s*\(([^()]*(?:\([^()]*\)[^()]*)*)\)\s*return\s*;/).any? do |early|
      flags.any? { |flag| early[1].matches?(/(?<![!\w])(?:\w+\??\.)*#{Regex.escape(flag)}\b(?!\s*(?:==\s*false|!=\s*true))/) }
    end
  end

  private def attribute_decl(name : String) : Tuple(String, String)?
    {"#{name}Attribute", name}.each do |candidate|
      paths = class_files[candidate]? || next
      return {candidate, paths.first} if paths.size == 1
    end
    nil
  end

  private def class_body(name : String, path : String) : String?
    @class_bodies["#{path}\0#{name}"] ||= begin
      type = declarations(name, [path]).map(&.[1]).find(&.open)
      if type && (open = type.open) && (close = type.close) && (lexer = lexer_for(path))
        lexer.code_source[open..close]
      end
    end
  end

  # The attribute's body plus the filter type it instantiates through
  # `typeof(...)`, when that type is declared elsewhere.
  private def filter_definition(name : String) : String
    decl = attribute_decl(name) || return ""
    body = class_body(decl[0], decl[1]) || ""
    body.scan(TYPEOF_RE) do |m|
      next if body.includes?("class #{m[1]}")
      body += (class_files[m[1]]?.try { |paths| paths.size == 1 ? class_body(m[1], paths.first) : nil } || "")
    end
    body
  end

  # `{description, configurable}` when the attribute `name` is a filter the
  # scan declares whose definition refuses an anonymous caller: a refusal
  # result under a condition that tests for one (`caller_refusal_reason`),
  # or one reached only when a permission lookup failed. A refusal on
  # anything else (a header, a feature flag) is not an auth guard.
  private def filter_guard(name : String) : Tuple(String, Bool)?
    return @filter_guards[name] if @filter_guards.has_key?(name)
    @filter_guards[name] = begin
      body = filter_definition(name)
      verdict = nil
      body.scan(FILTER_REFUSAL_RE) do |refusal|
        result = refusal[0].sub(/\A\w+\.Result\s*=\s*new\s+/, "").split(/[\s(]/).first
        reason = refusal_reason(body, refusal.begin(0)) || next
        verdict = describe_refusal(result, reason)
        break
      end
      verdict
    end
  end

  private def describe_refusal(result : String, reason : Tuple(Symbol, String)) : Tuple(String, Bool)
    {"refuses with #{result} #{refusal_wording(reason)}", reason[0] != :auth}
  end

  # ---- refusals and the caller ------------------------------------------

  # `return Challenge();` / `Forbid()` / `Unauthorized()` / a 401/403 status.
  ACTION_REFUSAL_RE = /\breturn\s+(?:(?:base|this)\.)?(?:Challenge|Forbid|Unauthorized)\s*\(|\breturn\s+new\s+(?:ChallengeResult|ForbidResult|UnauthorizedResult)\b|\breturn\s+StatusCode\s*\(\s*(?:40[13]\b|StatusCodes\.Status40[13]|\(int\)\s*HttpStatusCode\.(?:Unauthorized|Forbidden))/
  # The request's ClaimsPrincipal: the controller's `User`, or
  # `HttpContext.User` (not a model's `request.User`).
  PRINCIPAL_EXPR = /(?<![\w.])User\b|\bHttpContext\.User\b/
  # A call naming the current caller: an accessor for the signed-in
  # user/customer, or a lookup handed the ClaimsPrincipal.
  CALLER_CALL         = /\bGetCurrent(?:User|Customer|Account|Member|Principal)\w*\s*\(|\w+\s*\(\s*(?:(?:\w+\.)*HttpContext\.)?User\s*\)/
  LOCAL_ASSIGNMENT_RE = /\b(?:var|[A-Z][\w<>]*\??)\s+(\w+)\s*=\s*([^;]+);/
  # A permission lookup on an injected service: which roles hold the
  # permission is data, so configuration decides who gets through.
  PERMISSION_CALL = /\A(?:await\s+)?_\w+\s*\.\s*\w*(?:Authorize|Permission)\w*\s*\(/

  # Why a refusal at `pos` of `body` refuses an anonymous caller, or nil:
  # `{:auth, condition}` when the `if` governing it tests for one (no
  # caller, not signed in, not registered, not the owner, a negated check
  # on the caller), `{:permission, call}` when it tests a failed permission
  # lookup or follows an `if (permission) return;`. A condition on input
  # (`if (!ModelState.IsValid)`), on one identity (`Name == "banned"`), or
  # a positive role check refuses someone else.
  private def refusal_reason(body : String, pos : Int32, handed = [] of String) : Tuple(Symbol, String)?
    lexer = Noir::CSharpLexer.new(body)
    masked = lexer.masked_source
    principals, callers = caller_locals(body)
    callers += handed
    if condition = governing_condition(body, masked, pos)
      return condition_reason(condition, principals, callers)
    end
    # Reached only past early returns: `if (granted) return;` then refuse.
    body[0, pos].scan(/\bif\s*\(\s*((?:await\s+)?[^;{}]*?)\s*\)\s*return\s*;/) do |early|
      test = early[1].strip
      return {:permission, test} if test.matches?(PERMISSION_CALL)
      return {:auth, "!(#{test})"} if test.matches?(/\A(?:#{principal_source(principals)})\.Identity\??\.IsAuthenticated\z/)
    end
    nil
  end

  # The `x` of the `if (x)` whose statement (or block) the refusal at `pos`
  # opens, or nil when it sits elsewhere (an `else`, a plain statement).
  private def governing_condition(code : String, masked : String, pos : Int32) : String?
    chars = masked.chars
    head = masked[0, pos].rstrip
    unless head.ends_with?(')')
      depth = 0
      open = nil
      (pos - 1).downto(0) do |i|
        case chars[i]
        when '}' then depth += 1
        when '{'
          if depth == 0
            open = i
            break
          end
          depth -= 1
        end
      end
      return unless open
      head = masked[0, open].rstrip
      return unless head.ends_with?(')')
    end
    close = head.size - 1
    depth = 0
    close.downto(0) do |i|
      depth += 1 if chars[i] == ')'
      depth -= 1 if chars[i] == '('
      next unless depth == 0
      return unless masked[0, i].rstrip.matches?(/\bif\z/)
      return code[i + 1...close]
    end
    nil
  end

  # Locals holding the ClaimsPrincipal, and locals holding the current
  # caller (`var customer = await _workContext.GetCurrentCustomerAsync()`,
  # `var user = await _userManager.GetUserAsync(User)`).
  private def caller_locals(body : String) : Tuple(Array(String), Array(String))
    principals = [] of String
    callers = [] of String
    body.scan(LOCAL_ASSIGNMENT_RE) do |m|
      value = m[2].strip
      if value.matches?(/\A(?:\w+\.)*(?:HttpContext\.)?User\z/) && value.matches?(PRINCIPAL_EXPR)
        principals << m[1]
      elsif value.matches?(CALLER_CALL)
        callers << m[1]
      end
    end
    {principals, callers}
  end

  # The ClaimsPrincipal as a regex source: `User`, `HttpContext.User`, or a
  # local holding it.
  private def principal_source(principals : Array(String)) : String
    return PRINCIPAL_EXPR.source if principals.empty?
    "#{PRINCIPAL_EXPR.source}|(?<![\\w.])(?:#{principals.map { |n| Regex.escape(n) }.join('|')})\\b"
  end

  private def condition_reason(condition : String, principals : Array(String), callers : Array(String)) : Tuple(Symbol, String)?
    principal = principal_source(principals)
    caller = callers.empty? ? nil : "(?<![\\w.])(?:#{callers.map { |n| Regex.escape(n) }.join('|')})\\b"
    mentions_caller = ->(text : String) do
      text.matches?(CALLER_CALL) || text.matches?(/#{principal}/) || (caller ? text.matches?(/#{caller}/) : false)
    end
    atom = ->(text : String) do
      if text.matches?(/\A!\s*\(?\s*(?:#{principal})\.Identity\??\.IsAuthenticated\b/) ||
         text.matches?(/(?:#{principal})\.Identity\??\.IsAuthenticated\s*(?:==\s*false|!=\s*true)/) ||
         text.matches?(/\A(?:#{principal})(?:\.Identity)?\s*(?:==|is)\s*null\z/)
        :auth
      elsif caller && (text.matches?(/\A#{caller}\s*(?:==|is)\s*null\z/) ||
                       text.matches?(/\A#{caller}\.\w*Id\s*!=|!=\s*#{caller}\.\w*Id\z/))
        :auth
      elsif text.matches?(/\A!\s*(?:await\s+)?/) && text.lchop('!').strip.matches?(PERMISSION_CALL)
        :permission
      elsif text.starts_with?('!') && text.matches?(/\A!\s*(?:await\s+)?[\w.?]+\s*\(.*\)\z/m) && mentions_caller.call(text)
        :auth
      elsif text.matches?(/\A(?:await\s+)?[\w.?]*\.IsGuest\w*\s*\(.*\)\z/m) && mentions_caller.call(text)
        :auth
      end
    end
    split_top(condition, "||").each do |part|
      conjuncts = split_top(part, "&&")
      if conjuncts.size == 1
        reason = atom.call(part) || next
        return {reason, reason == :permission ? part.lchop('!').strip : part}
      end
      # `IsGuest(customer) && !settings.AnonymousCheckoutAllowed`: an
      # anonymous caller is refused only while the rest holds, and the rest
      # does not ask who the caller is, so a setting decides.
      tested, rest = conjuncts.partition { |conjunct| atom.call(conjunct) == :auth }
      next if tested.empty? || rest.any? { |conjunct| mentions_caller.call(conjunct) }
      return {:conditional, part}
    end
    nil
  end

  # `condition` split at its top-level `||` or `&&`, outer parentheses
  # dropped.
  private def split_top(condition : String, operator : String) : Array(String)
    text = unwrap(condition)
    parts = [] of String
    depth = 0
    start = 0
    i = 0
    while i < text.size
      case text[i]
      when '(' then depth += 1
      when ')' then depth -= 1
      else
        if depth == 0 && text[i, 2]? == operator
          parts << text[start...i]
          start = i + 2
          i += 1
        end
      end
      i += 1
    end
    parts << text[start..]
    parts.map { |part| unwrap(part) }
  end

  private def unwrap(text : String) : String
    text = text.strip
    while text.starts_with?('(') && text.ends_with?(')') && balanced_inside?(text)
      text = text[1...-1].strip
    end
    text
  end

  private def balanced_inside?(text : String) : Bool
    depth = 0
    text.each_char_with_index do |char, i|
      depth += 1 if char == '('
      depth -= 1 if char == ')'
      return false if depth == 0 && i < text.size - 1
    end
    true
  end

  # A refusal of an anonymous caller in the action body, or in a helper of
  # the same file whose result the action returns.
  private def action_refusal(path : String, method_line : Int32) : Tuple(String, Symbol)?
    lexer = lexer_for(path) || return
    lines = lexer.code_lines
    masked = lexer.masked_lines
    body = action_body(lines, masked, method_line)
    if found = caller_refusal(body)
      return {"an in-action #{found[0]}", found[1]}
    end
    file = lines.join('\n')
    body.scan(/(?:\b(\w+)\s*=\s*)?(?:await\s+)?\b([A-Z]\w*)\s*\(/) do |call|
      helper = call[2]
      returned = body.matches?(/\breturn\s+(?:await\s+)?#{Regex.escape(helper)}\s*\(/) ||
                 (call[1]? && body.matches?(/\breturn\s+#{Regex.escape(call[1])}\s*;/))
      next unless returned
      definition = file.match(/\b(?:private|protected|internal|public)\b[^;{}=()]*\bIActionResult\b[^;{}=()]*\b#{Regex.escape(helper)}\s*\(([^)]*)\)\s*\{/) || next
      helper_line = file[0, definition.begin(0)].count('\n')
      # A parameter the action hands the current caller is the caller.
      args = body[call.end(0)..].split(')', 2).first
      _, action_callers = caller_locals(body)
      handed = args.matches?(CALLER_CALL) || action_callers.any? { |name| args.matches?(/\b#{Regex.escape(name)}\b/) }
      params = handed ? definition[1].scan(/(\w+)\s*(?:=[^,]*)?(?:,|\z)/).map(&.[1]) : [] of String
      if found = caller_refusal(action_body(lines, masked, helper_line), params)
        return {"#{helper}() (#{found[0]})", found[1]}
      end
    end
    nil
  end

  private def caller_refusal(body : String, callers = [] of String) : Tuple(String, Symbol)?
    body.scan(ACTION_REFUSAL_RE) do |refusal|
      reason = refusal_reason(body, refusal.begin(0), callers) || next
      result = refusal[0].sub(/\Areturn\s+(?:new\s+)?/, "").rstrip(" (")
      return {"#{result} #{refusal_wording(reason)}", reason[0]}
    end
    nil
  end

  private def refusal_wording(reason : Tuple(Symbol, String)) : String
    kind, detail = reason
    case kind
    when :permission
      "unless `#{detail}` grants it; which roles hold that permission is configuration, so a setting can admit anonymous callers"
    when :conditional
      "when `#{detail}`: an anonymous caller is refused only while the rest of that condition holds, so a setting can admit anonymous callers"
    else
      "when `#{detail}`"
    end
  end

  # The text of the member declared at `method_line`, through the brace
  # that closes its body (or its expression body's `;`). Braces are counted
  # on `masked`, the text comes from `lines`.
  private def action_body(lines : Array(String), masked : Array(String), method_line : Int32) : String
    idx = method_line
    end_idx = [method_line + 400, lines.size - 1, masked.size - 1].min
    depth = 0
    opened = false
    String.build do |io|
      while idx <= end_idx
        current = masked[idx]
        io << lines[idx] << '\n'
        depth += current.count('{') - current.count('}')
        opened ||= current.includes?('{')
        break if opened ? depth <= 0 : current.strip.ends_with?(';')
        idx += 1
      end
    end
  end

  private def has_allow_anonymous?(lines : Array(String), method_line : Int32, attrs : Array(Attr)) : Bool
    return true if minimal_api_statement(lines, method_line).try(&.matches?(ALLOW_ANONYMOUS_PATTERN))
    anonymous?(attrs)
  end

  private def check_method_attributes(lines : Array(String), method_line : Int32, attrs : Array(Attr)) : String?
    if statement = minimal_api_statement(lines, method_line)
      AUTHORIZE_PATTERNS.each do |pattern, desc|
        return desc if statement.matches?(pattern)
      end
    end
    authorize_description(attrs)
  end

  # Minimal API registrations chain auth fluently after the Map* call,
  # e.g. `app.MapGet("/x", h).RequireAuthorization();`, possibly split
  # across lines until the `;` terminator. Scan the whole statement, and
  # let a chained `.AllowAnonymous()` opt the route back out — returned as
  # "" so no app-wide policy re-tags it. A route mapped on a group variable
  # inherits the group's `.RequireAuthorization()` (`var api =
  # app.MapGroup("/api").RequireAuthorization(); api.MapGet(...)`).
  #
  # Inside a route-builder extension method, the chain reaching the builder
  # the method returns, or its `this` builder, inherits the authorization
  # its call sites chain on (`orders.MapOrdersApi().RequireAuthorization()`).
  private def check_minimal_api_fluent(path : String, lines : Array(String), route_line : Int32, depth : Int32 = 0,
                                       chain : Array(String) = [] of String, origin : Int32 = route_line) : String?
    statement = statement_at(lines, route_line)

    return "" if statement.matches?(MINIMAL_API_ALLOW_ANON)
    return "ASP.NET .RequireAuthorization()" if statement.matches?(call_patterns(path)[0])
    return if depth >= 5

    receiver = (statement.match(MINIMAL_API_RECEIVER) || statement.match(GROUP_DECLARATION_RECEIVER)).try(&.[1])
    return unless receiver
    chain << receiver
    index = fluent_index(path, lines)
    return "ASP.NET .RequireAuthorization() (route group)" if group_statement_auth?(index, route_line, receiver)
    unless receiver == "app"
      if idx = nearest_before(index.groups[receiver]?, route_line)
        return check_minimal_api_fluent(path, lines, idx, depth + 1, chain, origin)
      end
    end
    extension_auth(path, lines, origin, chain)
  end

  # Per file: the brace depth before each line, the member declarations,
  # and the lines holding each receiver's `x.RequireAuthorization(...)`
  # statement and `x = ….MapGroup(` declaration. Built once, so a file
  # mapping thousands of routes on one group stays linear.
  record FluentIndex, depth : Array(Int32), members : Array(Int32),
    statements : Hash(String, Array(Int32)), groups : Hash(String, Array(Int32))

  GROUP_STATEMENT_RE   = /^\s*(\w+)\s*\.\s*RequireAuthorization\s*\(/
  GROUP_DECLARATION_RE = /\b(\w+)\s*=\s*[\w.]*MapGroup\s*\(/

  @fluent_indexes = Hash(String, FluentIndex).new

  private def fluent_index(path : String, lines : Array(String)) : FluentIndex
    @fluent_indexes[path] ||= begin
      depth = [] of Int32
      members = [] of Int32
      statements = Hash(String, Array(Int32)).new
      groups = Hash(String, Array(Int32)).new
      level = 0
      lines.each_with_index do |line, idx|
        depth << level
        level += line.count('{') - line.count('}')
        members << idx if line.matches?(MEMBER_DECLARATION)
        line.match(GROUP_STATEMENT_RE).try { |m| (statements[m[1]] ||= [] of Int32) << idx }
        line.scan(call_patterns(path)[1]) { |m| (groups[m[1]] ||= [] of Int32) << idx }
      end
      depth << level
      FluentIndex.new(depth, members, statements, groups)
    end
  end

  private def nearest_before(lines : Array(Int32)?, route_line : Int32, & : Int32 -> Bool) : Int32?
    return unless lines
    lines.reverse_each do |idx|
      return idx if idx < route_line && yield idx
    end
    nil
  end

  private def nearest_before(lines : Array(Int32)?, route_line : Int32) : Int32?
    nearest_before(lines, route_line) { true }
  end

  # A `group.RequireAuthorization(...)` statement of its own, earlier in the
  # scope the route at `route_line` is mapped in: a convention added to a
  # group applies to every endpoint of it. The scope runs back through
  # enclosing blocks and stops at the enclosing member's declaration: the
  # nearest statement at or above the route's depth must come after the
  # nearest member declaration enclosing it.
  private def group_statement_auth?(index : FluentIndex, route_line : Int32, receiver : String) : Bool
    !group_statement_lines(index, route_line, receiver).empty?
  end

  # Every such statement: each convention added to the group applies.
  # `later` also takes the ones after the route, to the end of its scope.
  private def group_statement_lines(index : FluentIndex, route_line : Int32, receiver : String, later : Bool = false) : Array(Int32)
    return [] of Int32 if receiver == "app"
    at = index.depth[route_line]
    member = nearest_before(index.members, route_line) { |idx| index.depth[idx] < at }
    finish = later ? ((route_line + 1...index.depth.size).find { |idx| index.depth[idx] < at } || index.depth.size) : route_line
    (index.statements[receiver]? || [] of Int32).select do |idx|
      idx < finish && idx != route_line && index.depth[idx] <= at && (member.nil? || idx > member)
    end
  end

  # A method or local function, with or without an access modifier.
  # The name is one identifier, so a call (`group.MapGet(`, `Task.Delay(`)
  # is not one, and `if (` / `using (` are not either.
  MEMBER_DECLARATION = /^\s*(?:\[[^\]]*\]\s*)*(?:(?:public|private|protected|internal|static|async|override|virtual|sealed|unsafe|partial|new|extern)\s+)*(?:[\w?<>,\[\]]+\s+)?(?!(?:if|for|foreach|while|switch|catch|using|lock|fixed)\b)[\w]+\s*\(/

  # The authorization a route mapped through `chain` (route receiver first,
  # root builder last) inherits from the call sites of the route-builder
  # extension method enclosing `route_line`.
  private def extension_auth(path : String, lines : Array(String), route_line : Int32, chain : Array(String)) : String?
    key, receiver, result = extension_reach(path, lines, route_line, chain) || return
    sites = @extension_sites[key]
    "ASP.NET .RequireAuthorization() (route group)" if (receiver && sites.all?(&.receiver)) || (result && sites.all?(&.result))
  end

  # What the call sites of the extension enclosing `route_line` add to a
  # route mapped through `chain`: the authorization calls read from the one
  # call site, or, for several, one unread clause, since the route is
  # served once per call site. A site this does not read (a static call, a
  # conditional one) leaves only that unread clause.
  private def extension_clauses(path : String, lines : Array(String), route_line : Int32, chain : Array(String)) : Array(Access::Clause)
    key, receiver, result = extension_reach(path, lines, route_line, chain) || return [] of Access::Clause
    name = key[0]
    sites = @extension_sites[key]
    applying = sites.select { |site| (receiver && site.receiver) || (result && site.result) }
    certain = sites.all?(&.certain) && !@unread_sites.includes?(key)
    return [] of Access::Clause if applying.empty? && certain
    if sites.size > 1 || !certain
      source = "the authorization of #{sites.size} call site(s) of #{name}"
      cnf = [[Access::Atom.new(:unresolved, source)]]
      return Access.clauses(certain && applying.size == sites.size ? AspnetAccess.floor(cnf) : cnf, source, path, route_line + 1)
    end
    site = sites.first
    source = "the authorization at the call site of #{name}"
    unread = Access.clauses(AspnetAccess.floor([[Access::Atom.new(:unresolved, source)]]), source, site.path, site.line + 1)
    masked = lexer_for(site.path).try(&.masked_lines) || return unread
    statement = bounded(statement_at(masked, site.line))
    call = statement.match(/\.\s*#{Regex.escape(name)}\s*\(/) || return unread
    clauses = [] of Access::Clause
    if receiver && site.receiver
      declared = site.declaration
      clauses.concat(declared ? authorization_calls(site.path, declared, bounded(statement_at(masked, declared))) : authorization_calls(site.path, site.line, statement[0, call.begin(0)]))
    end
    # Blanked up to the call, so columns still line up with the source.
    if result && site.result
      rest = statement[call.end(0)..]
      rest = rest[0, rest.index(/\.\s*Map\w*\s*\(/) || rest.size]
      clauses.concat(authorization_calls(site.path, site.line, " " * call.end(0) + rest))
      site.assignments.each { |idx| clauses.concat(authorization_calls(site.path, idx, bounded(statement_at(masked, idx)))) }
    end
    clauses.empty? ? unread : clauses
  end

  # `{extension name, whether the route's root builder is its this-builder,
  # whether the route's chain reaches the builder it returns}` for the
  # route-builder extension method enclosing `route_line`.
  private def extension_reach(path : String, lines : Array(String), route_line : Int32, chain : Array(String)) : Tuple(Tuple(String, String?), Bool, Bool)?
    return if @extension_sites.empty?
    decl_idx = (0..route_line).reverse_each.find { |idx| lines[idx].includes?("this") && lines[idx].matches?(ROUTE_BUILDER_EXTENSION) } || return
    decl = lines[decl_idx].match(ROUTE_BUILDER_EXTENSION) || return
    key = {decl[1], nearest_project_root(path, CSPROJ)}
    return unless @extension_sites.has_key?(key)

    # The route must sit inside the method body, and the `return x;` of
    # that body names the builder the call sites' chain applies to.
    depth = 0
    opened = false
    returned = nil
    (decl_idx...lines.size).each do |idx|
      line = lines[idx]
      return if opened && depth <= 0 && idx <= route_line
      # Only the method's own `return`, not one inside a handler lambda.
      returned ||= line.match(/\breturn\s+(\w+)\s*;/).try(&.[1]) if opened && depth == 1
      depth += line.count('{') - line.count('}')
      opened ||= line.includes?('{')
      break if opened && depth <= 0
    end

    {key, chain.last? == decl[2], !returned.nil? && chain.includes?(returned)}
  end

  # A minimal API route carries its attributes on the handler lambda inside
  # its own statement (`app.MapGet("/x", [Authorize] () => ...)`), never on
  # the lines above it.
  private def minimal_api_statement(lines : Array(String), line_idx : Int32) : String?
    statement_at(lines, line_idx) if lines[line_idx].matches?(MINIMAL_API_RECEIVER)
  end

  # The statement starting on `line_idx`, through the `;` outside every
  # bracket: a block-bodied lambda's own `;`s do not end it, so auth
  # chained after its `})` is part of it. A closing bracket the statement
  # did not open (the end of the enclosing block) ends it too.
  STATEMENT_LINES = 80

  private def statement_at(lines : Array(String), line_idx : Int32) : String
    end_idx = [line_idx + STATEMENT_LINES, lines.size - 1].min
    depth = 0
    String.build do |sb|
      (line_idx..end_idx).each do |idx|
        line = lines[idx]
        line.each_char do |char|
          case char
          when '(', '{', '[' then depth += 1
          when ')', '}', ']'
            depth -= 1
            return sb.to_s if depth < 0
          when ';'
            if depth <= 0
              sb << char
              return sb.to_s
            end
          end
          sb << char
        end
        sb << ' '
      end
    end
  end

  # Scans the action from its declaration to its end: the brace that closes
  # its body, or the `;` of an expression body (`Public() => Ok("x");`) or
  # one-statement route, so the next action's checks are never read.
  private def check_action_body(lines : Array(String), method_line : Int32) : String?
    idx = method_line
    end_idx = [method_line + 200, lines.size - 1].min
    depth = 0
    opened = false
    found = nil
    refuses = false

    while idx <= end_idx
      current = lines[idx].strip
      found ||= ACTION_AUTH_PATTERNS.find { |pattern, _| current.matches?(pattern) }.try(&.[1])
      refuses ||= current.matches?(BODY_REFUSAL)

      depth += current.count('{') - current.count('}')
      opened ||= current.includes?('{')
      break if opened ? depth <= 0 : current.ends_with?(';')
      idx += 1
    end

    found if refuses
  end
end
