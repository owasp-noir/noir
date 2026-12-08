require "../../../models/framework_tagger"
require "../../../models/endpoint"
require "./python_guard_definitions"
require "./django_middleware_guard"
require "./django_access"

@[Noir::TaggerFor(key: "django_auth", name: "Django Auth Tagger", desc: "Identifies Django authentication patterns (decorators, mixins, DRF permissions)", order: 10)]
class DjangoAuthTagger < FrameworkTagger
  include PythonGuardDefinitions
  include DjangoMiddlewareGuard

  DECORATOR_PATTERNS = [
    /\@login_required/,
    /\@permission_required\s*\(/,
    /\@user_passes_test\s*\(/,
    /\@staff_member_required/,
  ]

  # `@method_decorator(login_required)` on a method, or
  # `@method_decorator([never_cache, login_required], name="dispatch")` on the
  # class. Its argument runs to the next decorator.
  METHOD_DECORATOR      = /@method_decorator\s*\(([^@]*)/
  METHOD_DECORATOR_AUTH = /^\s*\[?\s*(?:[\w.]+\s*,\s*)*(login_required|permission_required|user_passes_test|staff_member_required)\b/
  METHOD_DECORATOR_NAME = /\bname\s*=\s*['"](\w+)['"]/

  MIXIN_PATTERNS = [
    /LoginRequiredMixin/,
    /PermissionRequiredMixin/,
    /UserPassesTestMixin/,
    /StaffMemberRequiredMixin/,
  ]

  # DRF permissions that demand an authenticated caller for every method,
  # and the `...OrReadOnly` ones that only do for unsafe methods.
  DRF_AUTH_PERMISSION_NAME = /\A(?:IsAuthenticated|IsAdminUser|DjangoModelPermissions|DjangoObjectPermissions)\z/
  # djangorestframework-api-key's `HasAPIKey` / `BaseHasAPIKey` refuse a
  # request without a valid key. A project class of the same name is
  # judged by its own definition instead.
  DRF_API_KEY_PERMISSION_NAME    = /\A(?:HasAPIKey|BaseHasAPIKey)\z/
  DRF_WRITE_ONLY_PERMISSION_NAME = /\A(?:IsAuthenticatedOrReadOnly|DjangoModelPermissionsOrAnonReadOnly)\z/
  SAFE_METHODS                   = %w[GET HEAD OPTIONS]

  # A DRF view: `APIView` / `GenericAPIView` / `ListCreateAPIView` / any
  # `ViewSet`. Only these read `permission_classes`.
  DRF_VIEW_BASE = /\w*(?:APIView|ViewSet)\b/

  # Django 5.1's `LoginRequiredMiddleware` makes every view login-only; these
  # opt out. The built-in login and password-reset views (and subclasses)
  # are marked `login_not_required` by Django itself.
  LOGIN_NOT_REQUIRED      = /\blogin_not_required\b/
  LOGIN_NOT_REQUIRED_BASE = /\b(?:LoginView|PasswordReset\w*View)\b/

  LOGIN_REQUIRED_MIDDLEWARE = "django.contrib.auth.middleware.LoginRequiredMiddleware"
  MIDDLEWARE_ASSIGNMENT     = /^\s*MIDDLEWARE\s*\+?=/m
  # Test settings and docs configure throwaway projects.
  TEST_OR_DOCS_PATH = %r{/(?:tests?|docs?)/|/(?:test_[^/]*|[^/]*_tests?|tests|conftest)\.py\z}

  def self.target_techs : Array(String)
    ["python_django"]
  end

  # A project permission class: its bases and its `has_permission` body
  # (nil when it inherits the method).
  private record PermissionClass, path : String, bases : Array(String), has_permission : String?, authenticated_users_only : String?

  # Whatever an anonymous `request.user` fails: `AnonymousUser` is never
  # authenticated, active, staff or superuser, and holds no permissions.
  ANONYMOUS_REFUSING_CHECK = /\b(?:is_authenticated|is_active|is_staff|is_superuser|has_perms?|has_module_perms)\b/

  # The view class's own attributes for the endpoint being judged, and
  # whether every class it inherits from was read.
  @drf_view_attrs : Tuple(Hash(String, String), Bool)? = nil

  def initialize(options : Hash(String, YAML::Any))
    super
    @login_required_middleware = false
    @drf_default_permissions = [] of String
    @permission_classes = {} of String => Array(PermissionClass)
    @method_def_res = {} of String => Regex
    @dispatch_guards = {} of {String, Int32, String, Hash(String, String)} => Guard | Symbol?
  end

  def perform(endpoints : Array(Endpoint)) : Array(Endpoint)
    @login_required_middleware = false
    @drf_default_permissions.clear
    @permission_classes.clear
    @dispatch_guards.clear
    @as_view_guards.clear
    @mro_cache.clear
    @middlewares.clear
    @settings_lists.clear
    @middleware_guards.clear
    @django_roots.clear
    scan_settings
    super
  end

  # Project-wide auth defaults from settings: `LoginRequiredMiddleware` in
  # MIDDLEWARE, and REST_FRAMEWORK's `DEFAULT_PERMISSION_CLASSES`. Test and
  # docs settings are skipped, and the middleware counts only inside a
  # `MIDDLEWARE = [...]` / `+= [...]` value, not wherever it is mentioned.
  #
  # Split settings (`base.py`, `dev.py`, `prod.py`) can each set their own
  # DRF default, and which one runs is decided at deploy time. Every value
  # is kept, and the default protects a method only if all of them agree
  # (`check_drf_permissions`), so the answer never depends on file order.
  private def scan_settings
    collect_files_by_extension(".py").each do |path|
      content = read_file(path)
      next unless content
      has_middleware = content.includes?("LoginRequiredMiddleware")
      has_drf_default = content.includes?("DEFAULT_PERMISSION_CLASSES")
      has_middleware_list = content.includes?("MIDDLEWARE")
      has_urlconf = content.includes?("ROOT_URLCONF")
      next unless has_middleware || has_drf_default || has_middleware_list || has_urlconf
      next if base_relative_path(path).matches?(TEST_OR_DOCS_PATH)
      code = content.lines.map(&.sub(/#.*/, "")).join("\n")
      register_django_root(path, code) if has_urlconf
      scan_middleware(path, code) if has_middleware_list && code.matches?(MIDDLEWARE_ASSIGNMENT)
      if has_middleware && middleware_values(code).any?(&.[1].includes?(LOGIN_REQUIRED_MIDDLEWARE))
        @login_required_middleware = true
      end
      if has_drf_default && (perms = bracketed_after(code, /DEFAULT_PERMISSION_CLASSES['"]\s*:/))
        @drf_default_permissions << perms
      end
    end
    scan_permission_classes
  end

  # Every `class X(...Permission...)` in the project, and every class that
  # defines `has_permission` whatever it extends (a django-oauth-toolkit
  # `TokenHasScope` subclass), so a custom DRF permission is judged by what
  # its definition does, not by its name.
  private def scan_permission_classes
    collect_files_by_extension(".py").each do |path|
      content = read_file(path)
      next unless content && (content.includes?("Permission") || content.includes?("has_permission") || content.includes?("APIKey"))
      next if base_relative_path(path).matches?(TEST_OR_DOCS_PATH)
      lines = read_file_lines(path) || next
      lines.each_with_index do |line, idx|
        next unless line.lstrip.starts_with?("class ") && (name = line.match(/^\s*class\s+(\w+)\s*\(/).try(&.[1]))
        header = class_header(lines, idx)
        open = header.index('(') || next
        bases_text = header[(open + 1)..].sub(/\)\s*:[\s\S]*\z/, "")
        # `super(EventCRUDPermission, self)` is Python 2's spelling of `super()`.
        has_permission = method_body(lines, idx, "has_permission").try(&.gsub(/\bsuper\s*\(\s*#{Regex.escape(name)}\s*,\s*self\s*\)/, "super()"))
        bases = bases_text.split(',').map(&.strip.split('.').last.strip).reject(&.empty?)
        next unless bases_text.includes?("Permission") || has_permission || bases_text.includes?("APIKey")
        flag = class_body(lines, idx).match(/\b(?:self\.)?authenticated_users_only\s*=(?!=)\s*([^\n]+)/).try(&.[1].strip)
        (@permission_classes[name] ||= [] of PermissionClass) << PermissionClass.new(path, bases, has_permission, flag)
      end
    end
  end

  # The lines of the class body whose header is at `class_idx`.
  private def class_body(lines : Array(String), class_idx : Int32) : String
    class_indent = lines[class_idx].size - lines[class_idx].lstrip.size
    body = [] of String
    ((class_idx + 1)...lines.size).each do |idx|
      current = lines[idx].lstrip
      break if !current.empty? && !current.starts_with?('#') && lines[idx].size - current.size <= class_indent && !current.starts_with?(')')
      body << lines[idx]
    end
    body.join("\n")
  end

  # The body of method `name` in the class whose header is at `class_idx`.
  private def method_body(lines : Array(String), class_idx : Int32, name : String) : String?
    class_indent = lines[class_idx].size - lines[class_idx].lstrip.size
    def_re = @method_def_res[name] ||= /\Adef\s+#{name}\s*\(/
    ((class_idx + 1)...lines.size).each do |idx|
      raw = lines[idx]
      current = raw.lstrip
      next if current.empty? || current.starts_with?('#')
      indent = raw.size - current.size
      break if indent <= class_indent && !current.starts_with?(')')
      next unless current.matches?(def_re)
      body = [] of String
      ((idx + 1)...lines.size).each do |j|
        stripped = lines[j].lstrip
        break if !stripped.empty? && lines[j].size - stripped.size <= indent
        body << lines[j]
      end
      return body.join("\n")
    end
    nil
  end

  # The `[...]` / `(...)` value following `key`, across lines.
  private def bracketed_after(text : String, key : Regex, from : Int32 = 0) : String?
    match = text.match(key, from)
    return unless match
    open = text.index(/[\[(]/, match.end)
    return unless open
    depth = 0
    (open...text.size).each do |i|
      case text[i]
      when '[', '(' then depth += 1
      when ']', ')'
        depth -= 1
        return text[open..i] if depth == 0
      end
    end
    nil
  end

  # A guard one layer applies: the tag text it reports and what it requires.
  private record Guard, description : String, requires : Array(Access::Clause)

  # A guard is never open to anyone: a reader that disagrees with the
  # verdict that tagged it reads nothing instead.
  private def guard(description : String, cnf : Access::CNF, source : String = description) : Guard
    cnf = DjangoAccess.unresolved(source) if cnf.empty?
    Guard.new(description, Access.clauses(cnf, source))
  end

  # Layers that all run: the first one with text names the tag, each
  # one's requirement holds. A layer with no text is one the tagger does
  # not judge a guard but that may refuse: it never makes a tag itself.
  private def joined(guards : Array(Guard)) : Guard?
    first = guards.find { |found| !found.description.empty? } || return
    Guard.new(first.description, guards.flat_map(&.requires).uniq!)
  end

  private def add_guard(endpoint : Endpoint, guard : Guard)
    endpoint.add_tag(Tag.new("auth", guard.description, "django_auth", requires: guard.requires))
  end

  # The view's own guards, then a project middleware refusing anonymous
  # requests. The middleware runs ahead of every view, so on a guarded view
  # its requirement joins the view's tag, whose text stays.
  private def check_endpoint(endpoint : Endpoint)
    check_view_guards(endpoint)
    if description = middleware_guard(endpoint)
      add_guard(endpoint, guard(description, middleware_access(description)))
    end
  end

  MIDDLEWARE_REFUSES = "settings.MIDDLEWARE refuses unauthenticated requests outside its exempt paths)"

  # `middleware_guard` says in its text when a setting, or a test it could
  # not read, may let the request through. It reads the anonymous caller
  # only: a refusal besides the login check, or a test of the user past
  # signing in, may turn away a signed-in caller too.
  private def middleware_access(description : String) : Access::CNF
    signed_in = [[Access::Atom.new(:authenticated)]]
    return DjangoAccess.liftable(signed_in, description) unless description.ends_with?(MIDDLEWARE_REFUSES)
    klass = @middlewares.find { |candidate| description.starts_with?("Protected by #{candidate.name} (") }
    texts = klass ? mw_texts(klass.body) : [] of String
    return signed_in if texts.count { |text| mw_refusal?(text) } == 1 && texts.none?(&.matches?(MW_OTHER_IDENTITY))
    signed_in + DjangoAccess.unresolved(description)
  end

  MW_OTHER_IDENTITY = /\buser\.(?!is_authenticated\b|is_anonymous\b)\w+/

  private def mw_texts(statements : Array(MwStmt)) : Array(String)
    statements.flat_map { |statement| [statement.text] + mw_texts(statement.children) }
  end

  private def check_view_guards(endpoint : Endpoint)
    contexts = read_source_context(endpoint)
    return if contexts.empty?
    urlconf = urlconf_entries(contexts, endpoint.url)
    # `AdminSite.admin_view` sends a caller who is not active staff to the
    # admin login; the index is what the mount itself serves.
    if !urlconf.empty? && urlconf.all? { |entry| urlconf_args(entry)[1]?.try(&.matches?(/\A(?:include\s*\(\s*)?admin\.site\.urls\b/)) }
      add_guard(endpoint, guard("Protected by Django admin site", DjangoAccess::ADMIN_SITE))
      return
    end
    # A view served by a base class's method lists the view class itself
    # among its code paths (its `class` line): that class's MRO, not the
    # base's, decides what its `dispatch` and permissions do.
    view_class = contexts.find do |ctx|
      line = ctx.line
      line && line >= 1 && line <= ctx.lines.size && ctx.lines[line - 1].lstrip.starts_with?("class ")
    end

    contexts.each do |ctx|
      line = ctx.line
      lines = ctx.lines

      # Skip stale/out-of-range line refs: a line beyond the content we
      # read would crash the lines[idx] walks below with IndexError.
      next unless line && line >= 1 && line <= lines.size
      # Every layer runs, in this order: the handler's decorators, a
      # function view's own body check, the class (its `as_view`,
      # `dispatch` and mixins), DRF's permissions, then Django 5.1's
      # LoginRequiredMiddleware unless the view opts out. The first one
      # found names the tag.
      guards = check_decorators(lines, line, ctx.path)
      refusals = [] of String
      body_guard(ctx.path, lines, line, endpoint.method, 0, refusals).try { |found| guards << found }
      refusals.each { |condition| guards << guard("", DjangoAccess.unresolved(condition), condition) }
      class_ctx = view_class || ctx
      class_line = class_ctx.line || line
      guards.concat check_enclosing_class_mixins(class_ctx.lines, class_line, class_ctx.path, endpoint.method, urlconf)
      # Empty text: a DRF view whose permissions leave this method open.
      drf = check_drf_permissions(lines, line, endpoint.method, endpoint.url, class_ctx.lines, class_line)
      guards << drf if drf && !drf.description.empty?
      if @login_required_middleware && !login_not_required?(lines, line)
        signed_in = [[Access::Atom.new(:authenticated)]]
        if drf.nil?
          guards << guard("Protected by Django LoginRequiredMiddleware", signed_in)
        elsif !guards.empty?
          # DRF 3.16 sets `login_required = False` on its views; earlier
          # versions leave them to the middleware.
          guards << guard("Protected by Django LoginRequiredMiddleware", DjangoAccess.liftable(signed_in, "DRF 3.16+ exempts its views from LoginRequiredMiddleware"))
        end
      end
      if found = joined(guards)
        add_guard(endpoint, found)
        return
      end
      return if drf
    end
  end

  URLCONF_CALL = /(?<![\w.])(?<!def )(?:re_path|path|url)\s*(?=\()/

  # The `path(...)` / `re_path(...)` / `url(...)` call each code path points
  # at, through its closing parenthesis: of the entries starting on that
  # line, the one whose route `url` ends with (the longest), or the only one.
  private def urlconf_entries(contexts : Array(SourceContext), url : String) : Array(String)
    contexts.compact_map do |ctx|
      line = ctx.line || next
      next unless line >= 1 && line <= ctx.lines.size
      text = ctx.lines[line - 1, 20].map { |raw| Analyzer::Python::Helper.strip_python_comment(raw) }.join('\n')
      head = text.index('\n') || text.size
      entries = [] of String
      pos = 0
      while (call = text.match(URLCONF_CALL, pos)) && call.begin < head && (entry = bracketed_after(text, URLCONF_CALL, call.begin))
        entries << entry
        pos = call.end + entry.size
      end
      next entries.first? if entries.size < 2
      routed = entries.compact_map do |candidate|
        route = urlconf_args(candidate).first?.try { |literal| route_text(literal) }
        {route, candidate} if route && url.ends_with?(route)
      end
      routed.max_by?(&.[0].size).try(&.[1])
    end
  end

  # The positional arguments of a URLconf call: route, then view.
  private def urlconf_args(entry : String) : Array(String)
    Noir::TopLevelSplit.split(entry[1...-1], ',', Noir::TopLevelSplit::Rules::PYTHON).map(&.strip).reject do |arg|
      arg.empty? || arg.matches?(/\A\w+\s*=(?!=)/)
    end
  end

  # A route string literal without its regex anchors: `r"^admin/"` -> `admin/`.
  private def route_text(literal : String) : String?
    literal.match(/\A[rRuU]?(['"])(.*)\1\z/).try(&.[2].lchop('^').rchop('$'))
  end

  # The `name=value` arguments `ClassName.as_view(...)` passes in the
  # entries that build the view. A name the entries pass different values
  # for (or only some pass) holds "", a value not read.
  private def as_view_kwargs(urlconf : Array(String), class_name : String) : Hash(String, String)
    call = /\b#{Regex.escape(class_name)}\s*\.\s*as_view\s*(?=\()/
    passed = urlconf.compact_map { |entry| bracketed_after(entry, call) }.map do |args|
      Noir::TopLevelSplit.split(args[1...-1], ',', Noir::TopLevelSplit::Rules::PYTHON).compact_map do |arg|
        arg.strip.match(/\A(\w+)\s*=(?!=)\s*(.+)\z/m).try { |m| {m[1], m[2].strip} }
      end.to_h
    end
    kwargs = {} of String => String
    passed.flat_map(&.keys).uniq!.each do |name|
      values = passed.map(&.[name]?).uniq!
      kwargs[name] = values.size == 1 ? values.first || "" : ""
    end
    kwargs
  end

  # The guards the decorators stacked above the `def` apply, nearest first:
  # every one of them runs.
  private def check_decorators(lines : Array(String), endpoint_line : Int32, path : String) : Array(Guard)
    guards = [] of Guard
    # Walk backwards with no fixed limit — Python decorators stack directly above the def,
    # separated only by other decorators, so we stop at the first blank line or definition.
    idx = endpoint_line - 2 # 0-indexed, one line before

    while idx >= 0
      current = lines[idx].strip
      # Stop at blank lines or other definitions
      break if current.empty?
      if current.starts_with?('#')
        idx -= 1
        next
      end
      break if current.starts_with?("class ") || (current.starts_with?("def ") && idx < endpoint_line - 2)

      # The decorator's arguments may wrap onto the lines below it.
      if found = judge_decorator(current, path, lines[idx, 20].join('\n').lstrip)
        guards << found
      elsif found = unjudged_refusal(current, path)
        guards << found
      end

      idx -= 1
    end

    guards
  end

  # The guard one decorator line applies: a Django one by name, a project
  # one by what its definition does. `full` is the source from the line on.
  private def judge_decorator(current : String, path : String, full : String = current) : Guard?
    DECORATOR_PATTERNS.each do |pattern|
      if current.matches?(pattern)
        decorator_name = current.split("(").first.lstrip('@')
        description = "Protected by Django #{decorator_name} decorator"
        if read = django_decorator(full, path)
          return guard(description, read[0], read[1])
        end
        return guard(description, DjangoAccess.unread(description))
      end
    end
    if found = method_decorator_auth(current, nil, path, full)
      return found
    end
    return unless current.starts_with?('@')
    decorator_guard(current, path).try { |name| project_guard("Protected by #{name}") }
  end

  # A Django auth decorator's requirement and its call text; nil for a
  # name that is not Django's own (`login_required_unless_debug`, a
  # `login_required` the project defines).
  private def django_decorator(text : String, path : String) : {Access::CNF, String}?
    name, args, source = DjangoAccess.call(text) || return
    return if resolve_def(path, name)
    cnf = DjangoAccess.decorator(name, args, "@#{source}") || return
    {cnf, "@#{source}"}
  end

  # A project decorator that is not judged a guard but whose definition
  # refuses some callers (`if not request.user.is_staff: return
  # HttpResponseForbidden()`): a layer with no text and an unread check.
  private def unjudged_refusal(current : String, path : String) : Guard?
    name = current.match(DECORATOR_NAME).try(&.[1]) || return
    file, def_name = resolve_def(path, name) || return
    return unless python_defs(file)[def_name]?.try { |body| refusal?(body) }
    guard("", DjangoAccess.unresolved("@#{name}"), "@#{name}")
  end

  # A project guard is judged by whether it refuses an anonymous caller,
  # not by what else it checks; one a setting can turn off may let anyone in.
  private def project_guard(description : String) : Guard
    cnf = DjangoAccess.unread(description)
    cnf = DjangoAccess.liftable(cnf, description) if description.ends_with?("(a setting can make it public)")
    guard(description, cnf)
  end

  # Library decorators are judged by `DECORATOR_PATTERNS` before this is
  # asked; an unresolved name says nothing.
  private def decorator_description(line : String, file : String) : String?
    nil
  end

  # Django spells the refusal of an anonymous caller its own way too: the
  # 403 response class, a 401/403 status, `PermissionDenied`, or the login
  # redirect.
  DJANGO_REFUSAL = /\bHttpResponseForbidden\s*\(|\bredirect_to_login\s*\(|\bstatus\s*=\s*(?:#{STATUS_401.source}|#{STATUS_403.source})|\braise\s+(?:\w+\.)*PermissionDenied\b/
  USER_ALIAS     = /\A([A-Za-z_]\w*)\s*=\s*(?:self\.)?request\.user\z/
  # A statement that writes before the check runs, so an anonymous caller
  # gets it done even though the response is refused.
  WRITE_CALL = /\.(?:delete|save)\s*\(|\bobjects\b[^\n]*\.(?:create|update|bulk_create|bulk_update|get_or_create|update_or_create)\s*\(/
  COMPOUND   = /\A(?:if|elif|else|for|while|with|try|except|finally|match|case|async\s+(?:for|with))\b/
  # Refusing an anonymous caller by sending it to the login page.
  LOGIN_REDIRECT  = /\breturn\s+(?:redirect|HttpResponseRedirect)\s*\([^\n]*\blogin/i
  METHOD_TEST     = /^(?:if|elif)\b.*(?<![\w.])request\.method\b/
  RETURNED_HELPER = /\breturn\s+([A-Za-z_][\w.]*)\s*\(\s*request\s*[,)]/
  DEF_LINE        = /^(?:async\s+)?def\s/

  private def refuses_caller?(body : String) : Bool
    super || ((body.matches?(CALLER_IDENTITY) || body.matches?(/\bis_anonymous\b/)) && body.matches?(DJANGO_REFUSAL))
  end

  # The guard a function view's own body applies to `method`, read off its
  # top-level statements up to the first unconditional `return`: an
  # `if not request.user.is_authenticated:` block that refuses, or the
  # guard on the function a dispatcher returns for this verb (`if
  # request.method == "POST": return create_check(request)`, a trailing
  # `return get_check(request)` for the verbs no branch took).
  # `refusals` collects the conditions of the other refusing `if` blocks it
  # passes (`if not request.user.is_staff: raise PermissionDenied`).
  private def body_guard(path : String, lines : Array(String), def_line : Int32, method : String, depth : Int32,
                         refusals : Array(String)? = nil) : Guard?
    def_idx = def_line - 1
    return unless (head = lines[def_idx]?) && head.lstrip.matches?(DEF_LINE)
    def_indent = head.size - head.lstrip.size
    idx = def_idx
    parens = 0
    while idx < lines.size
      code = Analyzer::Python::Helper.strip_python_comment(lines[idx]).rstrip
      parens += code.count('(') - code.count(')')
      break if parens <= 0 && code.ends_with?(':')
      idx += 1
    end
    body = [] of {Int32, String}
    ((idx + 1)...lines.size).each do |j|
      code = Analyzer::Python::Helper.strip_python_comment(lines[j]).rstrip
      next if code.strip.empty?
      break if code.size - code.lstrip.size <= def_indent
      body << {code.size - code.lstrip.size, code.strip}
    end
    level = body.first?.try(&.[0]) || return
    method = method.upcase
    branched = Set(String).new
    # `user = request.user`, then `if not user.is_authenticated:`; a name
    # assigned anywhere else in the function may hold another user.
    aliases = body.compact_map { |indent, statement| statement.match(USER_ALIAS).try(&.[1]) if indent == level }
    aliases.select! { |name| body.count { |_, statement| assigns?(statement, name) } == 1 }
    written = false
    body.each_with_index do |(indent, code), k|
      next unless indent == level
      next if code.matches?(USER_ALIAS)
      block = body[(k + 1)..].take_while { |entry| entry[0] > level }
      if code.starts_with?("if ") && anonymous_test?(code.partition(':')[0], aliases)
        return identity_check if !written && refusing_block?(code.partition(':')[2].strip, block)
      elsif code.starts_with?("if ") && signed_in_test?(code.partition(':')[0], aliases)
        # `if request.user.is_authenticated: ... return` then a refusal: the
        # signed-in callers leave inside the block, the rest are refused.
        return identity_check if !written && exits?(code.partition(':')[2].strip, block) && refusal_follows?(body, k + 1 + block.size, level)
      elsif refusals && code.starts_with?("if ") && !code.matches?(METHOD_TEST) && refusing_block?(code.partition(':')[2].strip, block)
        refusals << code.partition(':')[0].lchop("if ").strip
      elsif code.matches?(METHOD_TEST)
        test = code.split("request.method", 2)[1]
        next if test.matches?(/\A\s*(?:!=|not\s+in)/)
        verbs = test.partition(':')[0].scan(/['"]([A-Za-z]+)['"]/).map(&.[1].upcase)
        branched.concat(verbs)
        next unless verbs.includes?(method)
        statements = block.map(&.[1])
        inline = code.partition(':')[2].strip
        statements.unshift(inline) unless inline.empty?
        if depth == 0
          statements.each do |statement|
            if (helper = statement.match(RETURNED_HELPER)) && (guard = helper_guard(path, helper[1], method))
              return guard
            end
          end
        end
        # This verb may be answered here, before any check below.
        return if statements.any?(&.starts_with?("return"))
      elsif code.starts_with?("return")
        if depth == 0 && !branched.includes?(method) && (helper = code.match(RETURNED_HELPER))
          return helper_guard(path, helper[1], method)
        end
        return
      end
      written ||= code.matches?(WRITE_CALL) || block.any?(&.[1].matches?(WRITE_CALL))
    end
    nil
  end

  # Whether every anonymous caller entering an `if` block is refused: its
  # first top-level `return`/`raise` (or the inline one) refuses, and no
  # nested branch before it returns anything else. A refusal under a
  # further condition (`if strict: return redirect("login")`) leaves the
  # other callers through.
  private def refusing_block?(inline : String, block : Array({Int32, String})) : Bool
    return refusal?(inline) unless inline.empty?
    top = block.first?.try(&.[0]) || return false
    block.each_with_index do |(indent, code), k|
      next unless indent == top
      if code.matches?(COMPOUND)
        nested = block[(k + 1)..].take_while { |entry| entry[0] > top }
        return false if nested.any? { |_, line| line.starts_with?("return") && !refusal?(line) }
        next
      end
      next unless code.starts_with?("return") || code.starts_with?("raise")
      statement = ([code] + block[(k + 1)..].take_while { |entry| entry[0] > top }.map(&.[1])).join('\n')
      return refusal?(statement)
    end
    false
  end

  private def refusal?(text : String) : Bool
    text.matches?(DJANGO_REFUSAL) || text.matches?(UNAUTHENTICATED) || text.matches?(FORBIDDEN) || text.matches?(LOGIN_REDIRECT)
  end

  # Whether statement `code` binds `name` (`name = ...`, `a, name = ...`,
  # `for name in`, `with ... as name`).
  private def assigns?(code : String, name : String) : Bool
    target = code.partition(/(?<![=!<>])=(?!=)/)
    return true if !target[1].empty? && target[0].matches?(/(?<![\w.])#{name}\b(?!\s*[.\[(])/)
    code.matches?(/\A(?:async\s+)?for\s+[^:]*(?<![\w.])#{name}\b[^:]*\sin\s|\bas\s+#{name}\b/)
  end

  # `if not request.user.is_authenticated:` / `if request.user.is_anonymous:`
  # (read off `self.request` in a class view, or a `request.user` alias).
  # `not request.user.is_anonymous` / `not(...)` is the signed-in branch.
  private def anonymous_test?(condition : String, aliases : Array(String)) : Bool
    return false unless condition.includes?("is_authenticated") || condition.includes?("is_anonymous")
    (["(?:self\\.)?request\\.user"] + aliases).any? do |subject|
      next true if condition.matches?(/\bnot\s*\(?\s*(?<![\w.])#{subject}\.is_authenticated\b/)
      condition.matches?(/(?<![\w.])#{subject}\.is_anonymous\b/) && !condition.matches?(/\bnot\s*\(?\s*(?<![\w.])#{subject}\.is_anonymous\b/)
    end
  end

  # A condition only a signed-in caller passes: `request.user.is_authenticated`
  # or `not request.user.is_anonymous`, not widened by `or`.
  private def signed_in_test?(condition : String, aliases : Array(String)) : Bool
    return false unless condition.includes?("is_authenticated") || condition.includes?("is_anonymous")
    return false if condition.matches?(/\bor\b/)
    (["(?:self\\.)?request\\.user"] + aliases).any? do |subject|
      next true if condition.matches?(/\bnot\s*\(?\s*(?<![\w.])#{subject}\.is_anonymous\b/)
      condition.matches?(/(?<![\w.])#{subject}\.is_authenticated\b/) && !condition.matches?(/\bnot\s*\(?\s*(?<![\w.])#{subject}\.is_authenticated\b/)
    end
  end

  # Whether an `if` block always leaves the function: a top-level
  # `return`/`raise` in it (or the inline statement).
  private def exits?(inline : String, block : Array({Int32, String})) : Bool
    return inline.starts_with?("return") || inline.starts_with?("raise") unless inline.empty?
    top = block.first?.try(&.[0]) || return false
    block.any? { |indent, code| indent == top && (code.starts_with?("return") || code.starts_with?("raise")) }
  end

  # Whether the top-level statement at `index` of `body` refuses the caller.
  private def refusal_follows?(body : Array({Int32, String}), index : Int32, level : Int32) : Bool
    indent, code = body[index]? || return false
    return false unless indent == level && (code.starts_with?("return") || code.starts_with?("raise"))
    refusal?(([code] + body[(index + 1)..].take_while { |entry| entry[0] > level }.map(&.[1])).join('\n'))
  end

  # The guard on function `name` as `path` refers to it: its decorators,
  # then its own body.
  private def helper_guard(path : String, name : String, method : String) : Guard?
    site = python_definition_site(path, name) || return
    file, def_name = site
    lines = read_file_lines(file) || return
    def_re = /^(?:async\s+)?def\s+#{Regex.escape(def_name)}\s*\(/
    def_idx = lines.index(&.matches?(def_re)) || return
    guards = check_decorators(lines, def_idx + 1, file)
    body_guard(file, lines, def_idx + 1, method, 1).try { |own| guards << own }
    found = joined(guards) || return
    Guard.new("#{found.description} (via #{def_name})", found.requires)
  end

  private def identity_check : Guard
    guard("Protected by Django request.user.is_authenticated check", [[Access::Atom.new(:authenticated)]])
  end

  private def check_enclosing_class_mixins(lines : Array(String), endpoint_line : Int32, path : String, method : String,
                                           urlconf : Array(String)) : Array(Guard)
    guards = [] of Guard
    idx = enclosing_class(lines, endpoint_line).try(&.[0]) || return guards
    # `@method_decorator(..., name=...)` above the class decorates the
    # handler it names (or all of them, via `dispatch`).
    handler = lines[endpoint_line - 1].match(/\bdef\s+(\w+)/).try(&.[1])
    method_decorator_auth(decorator_text(lines, idx + 1), handler, path).try { |found| guards << found }
    as_view_guard(path, lines, idx).try { |found| guards << found }
    # Its bases, wherever the header wraps.
    header = class_header(lines, idx)
    kwargs = as_view_kwargs(urlconf, header.match(/\bclass\s+(\w+)/).try(&.[1]) || "")
    key = {path, idx, method.upcase, kwargs}
    verdict = @dispatch_guards.has_key?(key) ? @dispatch_guards[key] : (@dispatch_guards[key] = dispatch_guard(path, lines, idx, method.upcase, kwargs))
    if verdict.is_a?(Guard)
      guards << verdict
    elsif verdict != :stop
      # The walk did not see where the request is served: the header's
      # mixins are taken at their word.
      bases = class_bases(header).map(&.rpartition('.')[2])
      mro = class_mro(path, lines, idx)
      MIXIN_PATTERNS.each do |pattern|
        next unless header.matches?(pattern)
        name = pattern.source.gsub("\\", "")
        guards << mixin_guard(name, bases.includes?(name), mro, kwargs)
      end
    end
    guards
  end

  # What one of the auth mixins in `MIXIN_PATTERNS` requires of the view
  # whose MRO is `mro`; `exact` when the base is that mixin by name, not a
  # class merely named like it.
  private def mixin_guard(name : String, exact : Bool, mro : Array(MroClass), kwargs : Hash(String, String)) : Guard
    description = "Protected by Django #{name}"
    return guard(description, DjangoAccess.unread(description)) unless exact
    cnf = case name
          when "LoginRequiredMixin"       then [[Access::Atom.new(:authenticated)]]
          when "StaffMemberRequiredMixin" then DjangoAccess::STAFF
          when "PermissionRequiredMixin"  then permission_mixin_access(mro, kwargs)
          else
            # `test_func` runs on `AnonymousUser` too.
            DjangoAccess.unresolved(test_func_text(mro))
          end
    guard(description, cnf, name)
  end

  # `PermissionRequiredMixin.dispatch` refuses unless `has_permission()`,
  # which by default asks `has_perms(get_permission_required())`, and that
  # returns `permission_required`.
  private def permission_mixin_access(mro : Array(MroClass), kwargs : Hash(String, String)) : Access::CNF
    if owner = defining_class(mro, "has_permission")
      return DjangoAccess.unresolved("#{owner}.has_permission")
    end
    if owner = defining_class(mro, "get_permission_required")
      return DjangoAccess.unread("#{owner}.get_permission_required")
    end
    value = view_attribute_text(mro, kwargs, "permission_required")
    return DjangoAccess.unread("permission_required") if value.nil? || value.empty?
    DjangoAccess.permission_required(value)
  end

  # The first project class in `mro` defining method `name`.
  private def defining_class(mro : Array(MroClass), name : String) : String?
    mro.each do |klass|
      file = klass.path || next
      class_lines = read_file_lines(file) || next
      return klass.name if method_body(class_lines, klass.idx, name)
    end
    nil
  end

  # The value of attribute `name` as the view reads it off `self`: an
  # `as_view(name=...)` keyword, else the first class in `mro` setting it
  # in its body, through a bracketed value's closing bracket. "" for a
  # value not read; nil when no project class sets it.
  private def view_attribute_text(mro : Array(MroClass), kwargs : Hash(String, String), name : String) : String?
    return kwargs[name] if kwargs.has_key?(name)
    mro.each do |klass|
      file = klass.path || next
      class_lines = read_file_lines(file) || next
      value = class_attributes(class_lines, klass.idx)[name]? || next
      return value unless value.starts_with?('(') || value.starts_with?('[')
      return bracketed_after(class_body(class_lines, klass.idx), /\b#{name}\s*=(?!=)/) || ""
    end
    nil
  end

  # What a `UserPassesTestMixin` view tests: the expression a one-line
  # `test_func` returns, else where the test is defined.
  private def test_func_text(mro : Array(MroClass)) : String
    mro.each do |klass|
      file = klass.path || next
      class_lines = read_file_lines(file) || next
      body = method_body(class_lines, klass.idx, "test_func") || next
      statements = body.lines.map { |line| Analyzer::Python::Helper.strip_python_comment(line).strip }.reject(&.empty?)
      return statements[0].lchop("return").strip if statements.size == 1 && statements[0].starts_with?("return ")
      return "#{klass.name}.test_func"
    end
    "UserPassesTestMixin.test_func"
  end

  # The `as_view` override pretix's permission mixins spell, and only that:
  # `view = super(...).as_view(**kw)`, then `view = deco(...)(view)` and
  # `return view`, or `return deco(...)(view)` / `return deco(view)` /
  # `return deco(super().as_view(**kw))`. Any other statement (a branch, a
  # nested def, a return of something else) is a body this does not read.
  AS_VIEW_SUPER_CALL     = /(?<![\w.])super\s*\(([^()]*)\)\s*\.\s*as_view\s*\([^()]*\)/
  AS_VIEW_WRAP           = /\A([A-Za-z_][\w.]*)\s*(?:\([^()]*\)\s*)?\(\s*(\w+|#{AS_VIEW_SUPER_CALL.source})\s*(?:,(?:[^()]|\([^()]*\))*)?\)\z/
  PASS_THROUGH_DECORATOR = /\A(?:csrf_exempt|csrf_protect|ensure_csrf_cookie|requires_csrf_token|never_cache|cache_page|cache_control|vary_on_\w+|xframe_options_\w+|gzip_page|condition|etag|last_modified|sensitive_post_parameters|sensitive_variables)\z/
  PLAIN_DJANGO_BASE      = /\A(?:object|ABC|Protocol|Generic|(?:Context|TemplateResponse|SingleObject(?:TemplateResponse)?|MultipleObject(?:TemplateResponse)?|Form|ModelForm|Deletion|Access|LoginRequired|PermissionRequired|UserPassesTest|SuccessMessage|(?:List|Create|Retrieve|Update|Destroy)Model)Mixin)\z/
  AS_VIEW_SUPER_ONLY     = /\A#{AS_VIEW_SUPER_CALL.source}\z/
  AS_VIEW_STATEMENT      = /\A(?:(\w+)\s*=(?!=)|return\b)\s*(.*)\z/

  @as_view_guards = {} of {String, Int32} => Guard?

  # The decorator an `as_view` override in the view's MRO wraps the view
  # in, judged like one stacked on the handler. The first override is the
  # one Django calls; the walk follows it only through `super()`, and stops
  # at a framework view, whose `as_view` calls none, and at an override it
  # cannot read.
  private def as_view_guard(path : String, lines : Array(String), class_idx : Int32) : Guard?
    key = {path, class_idx}
    return @as_view_guards[key] if @as_view_guards.has_key?(key)
    @as_view_guards[key] = compute_as_view_guard(path, lines, class_idx)
  end

  private def compute_as_view_guard(path : String, lines : Array(String), class_idx : Int32) : Guard?
    class_mro(path, lines, class_idx).each do |klass|
      # A base the scan does not hold may serve its own view: a framework
      # view always does, a library mixin may. Django's own mixins, `object`
      # and the typing bases define no `as_view`.
      unless file = klass.path
        next if klass.name.matches?(PLAIN_DJANGO_BASE)
        return
      end
      class_lines = read_file_lines(file) || return
      body = method_body(class_lines, klass.idx, "as_view") || next
      decorators = as_view_wrappers(body, klass.name) || return
      # Outermost first. A wrapper that is no guard counts only when it is
      # one of Django's that hands every request on; any other may answer
      # some itself before the guarded view inside it runs. Past the first
      # guard, every guard inside it runs too.
      found = [] of Guard
      decorators.each do |decorator|
        if guard = as_view_decorator_guard(decorator, file)
          found << Guard.new("#{guard.description} (via #{klass.name}.as_view)", guard.requires)
        elsif found.empty? && !decorator.rpartition('.')[2].matches?(PASS_THROUGH_DECORATOR)
          return
        end
      end
      return joined(found) unless found.empty?
    end
    nil
  end

  # The decorators an `as_view` body in the `AS_VIEW_WRAP` shape wraps
  # `super().as_view()` in, outermost first; nil for any other body, and
  # for a `super(Ancestor, cls)` that skips the classes after this one.
  private def as_view_wrappers(body : String, class_name : String) : Array(String)?
    statements = permission_statements(body)
    # A one-line docstring in plain quotes; `permission_statements` drops
    # triple-quoted ones.
    statements.shift if statements.first?.try(&.[1].matches?(/\A[rRuU]?(["']).*\1\z/))
    indent = statements.first?.try(&.[0]) || return
    view : String? = nil
    decorators = [] of String
    statements.each do |depth, code|
      return unless depth == indent
      statement = code.match(AS_VIEW_STATEMENT) || return
      local, expr = statement[1]?, statement[2]
      if super_call = expr.match(AS_VIEW_SUPER_CALL)
        # Built again after a wrap: which one is served is not read.
        return unless decorators.empty? && next_in_mro?(super_call[1], class_name)
      end
      if expr.matches?(AS_VIEW_SUPER_ONLY)
        view = local
      elsif expr == view
        view = local
      elsif (wrap = expr.match(AS_VIEW_WRAP)) && (wrap[2] == view || wrap[2].matches?(AS_VIEW_SUPER_ONLY))
        decorators.unshift(wrap[1])
        view = local
      else
        return
      end
      return decorators unless local
    end
    nil
  end

  # A project decorator by its definition (a `login_required_unless_debug`
  # is not Django's), anything else as a decorator line is judged.
  private def as_view_decorator_guard(decorator : String, file : String) : Guard?
    line = "@#{decorator}("
    return judge_decorator(line, file) unless resolve_def(file, decorator)
    decorator_guard(line, file).try { |name| project_guard("Protected by #{name}") }
  end

  # `super()` or `super(ThisClass, cls)`: the next class in the MRO.
  private def next_in_mro?(args : String, class_name : String) : Bool
    args.strip.empty? || args.split(',').map(&.strip) == [class_name, "cls"]
  end

  # `AccessMixin.handle_no_permission` sends the caller to the login page
  # or raises `PermissionDenied`.
  NO_PERMISSION = /\bself\.handle_no_permission\s*\(/
  SETTING_READ  = /\bsettings\.([A-Z][A-Z0-9_]*)\b/
  # A framework view whose `dispatch` serves the request without calling
  # `super()` (Django's `View` and its generic views, DRF's `APIView` and
  # viewsets): classes after it in the MRO never see the request.
  FRAMEWORK_VIEW = /(?:View|ViewSet)\z/

  # One class of a view's MRO: a project class (`path`, header line `idx`),
  # or a base the scan does not hold (`path` nil).
  private record MroClass, name : String, path : String?, idx : Int32

  # The guard the `dispatch` of a class-based view applies for `method`,
  # walking its MRO (C3, as Python computes it): the first `dispatch` that
  # turns away a caller who is not logged in, as `Class.dispatch`, naming
  # the setting its test depends on. `:stop` when the walk reaches a
  # `dispatch` that serves the request without passing it on (a project one
  # with no `super()`, a framework view's) before any guard; nil when it
  # found nothing either way. A base the scan does not hold is judged by
  # its name (`MIXIN_PATTERNS`), unless a class overrides
  # `handle_no_permission` with one that does not refuse.
  private def dispatch_guard(path : String, lines : Array(String), class_idx : Int32, method : String,
                             kwargs : Hash(String, String)) : Guard | Symbol?
    mro = class_mro(path, lines, class_idx)
    soft = soft_no_permission?(mro)
    # The view's attributes as `dispatch` reads them off `self`: the first
    # class in the MRO to set one, unless `as_view(name=...)` overrides it.
    attrs = kwargs.dup
    mro.each do |klass|
      file = klass.path || next
      class_lines = read_file_lines(file) || next
      class_attributes(class_lines, klass.idx).each { |name, value| attrs[name] = value unless attrs.has_key?(name) }
    end
    # Each guard that passes the request on lets the next one run, so the
    # walk goes on past the first guard to where the request is served.
    guards = [] of Guard
    stopped = false
    mro.each do |klass|
      unless file = klass.path
        if pattern = MIXIN_PATTERNS.find { |mixin| klass.name.matches?(mixin) }
          stopped = soft
          break if soft
          name = pattern.source.gsub("\\", "")
          guards << mixin_guard(name, klass.name == name, mro, kwargs)
          next
        end
        stopped = klass.name.matches?(FRAMEWORK_VIEW)
        break if stopped
        next
      end
      class_lines = read_file_lines(file) || next
      body = method_body(class_lines, klass.idx, "dispatch") || next
      if setting = dispatch_refusal(body, file, class_lines, klass.idx, method, soft, attrs)
        description = setting.empty? ? "Protected by #{klass.name}.dispatch" : "Protected by #{klass.name}.dispatch (settings.#{setting} decides; a setting can make it public)"
        cnf = DjangoAccess.unread(description)
        guards << guard(description, setting.empty? ? cnf : DjangoAccess.liftable(cnf, "settings.#{setting}"))
      end
      stopped = !body.matches?(/\bsuper\s*\(/)
      break if stopped
    end
    joined(guards) || (stopped ? :stop : nil)
  end

  # Whether the first `handle_no_permission` in the MRO is a project one
  # that lets the caller through instead of refusing.
  private def soft_no_permission?(mro : Array(MroClass)) : Bool
    mro.each do |klass|
      file = klass.path || next
      class_lines = read_file_lines(file) || next
      body = method_body(class_lines, klass.idx, "handle_no_permission") || next
      return !(body.matches?(/\braise\b|\bsuper\s*\(/) || body.matches?(DJANGO_REFUSAL) || body.matches?(LOGIN_REDIRECT) ||
        body.matches?(/\bredirect\s*\(/) || body.matches?(FORBIDDEN))
    end
    false
  end

  @mro_cache = {} of {String, Int32} => Array(MroClass)

  # The class at `class_idx` and its bases in C3 order, project classes
  # resolved across files and package re-exports. Falls back to the
  # depth-first order when the bases admit no C3 order.
  private def class_mro(path : String, lines : Array(String), class_idx : Int32, depth = 0) : Array(MroClass)
    key = {path, class_idx}
    if cached = @mro_cache[key]?
      return cached
    end
    name = lines[class_idx].match(/^\s*class\s+(\w+)/).try(&.[1]) || ""
    own = MroClass.new(name, path, class_idx)
    @mro_cache[key] = [own] # cycle guard
    return [own] if depth > 8
    bases = class_bases(class_header(lines, class_idx)).map do |base|
      if (site = class_site(path, base)) && (base_lines = read_file_lines(site[0]))
        class_mro(site[0], base_lines, site[1], depth + 1)
      else
        [MroClass.new(imported_as(path, base.rpartition('.')[2]), nil, -1)]
      end
    end
    heads = bases.map(&.first)
    mro = [own] + (c3_merge(bases + [heads]) || bases.flatten.uniq!)
    @mro_cache[key] = mro
  end

  # The name a library class bound to `name` in `path` was imported as:
  # `from django.contrib.auth.mixins import LoginRequiredMixin as Base`.
  private def imported_as(path : String, name : String) : String
    source = read_file(path) || return name
    alias_re = /\b(\w+)\s+as\s+#{Regex.escape(name)}\b/
    source.scan(/^[ \t]*from[ \t]+[\w.]+[ \t]+import[ \t]+(\([^)]*\)|[^\n]*)/m) do |statement|
      if found = statement[1].match(alias_re)
        return found[1]
      end
    end
    name
  end

  private def c3_merge(seqs : Array(Array(MroClass))) : Array(MroClass)?
    seqs = seqs.map(&.dup).reject(&.empty?)
    merged = [] of MroClass
    until seqs.empty?
      head = seqs.map(&.first).find { |candidate| seqs.none?(&.[1..].includes?(candidate)) } || return
      merged << head
      seqs.each { |seq| seq.shift if seq.first == head }
      seqs.reject!(&.empty?)
    end
    merged
  end

  # The setting an `if` in a `dispatch` body tests ("" for none) when that
  # `if` holds for an anonymous caller of `method` and its block refuses;
  # nil when none does.
  private def dispatch_refusal(body : String, path : String, lines : Array(String), class_idx : Int32,
                               method : String, soft : Bool, attrs : Hash(String, String)) : String?
    code = body.lines.map { |line| Analyzer::Python::Helper.strip_python_comment(line).rstrip }
    code.each_with_index do |line, k|
      m = line.strip.match(/\A(?:if|elif)\s+(.+?):(.*)\z/) || next
      indent = line.size - line.lstrip.size
      nested = code[(k + 1)..].take_while { |inner| inner.strip.empty? || inner.size - inner.lstrip.size > indent }.reject(&.strip.empty?)
      # Only the block's own statements: a refusal nested deeper (in the
      # `except` of a token check) turns away a bad credential, not the
      # anonymous caller.
      level = nested.min_of? { |inner| inner.size - inner.lstrip.size }
      text = ([m[2]] + nested.select { |inner| inner.size - inner.lstrip.size == level }).join('\n')
      refuses = (!soft && text.matches?(NO_PERMISSION)) || text.matches?(DJANGO_REFUSAL) || text.matches?(FORBIDDEN) ||
                text.matches?(UNAUTHENTICATED) || text.matches?(LOGIN_REDIRECT)
      next unless refuses
      if setting = anonymous_condition(m[1], method, path, lines, class_idx, attrs)
        return setting
      end
    end
    nil
  end

  NEGATED_IDENTITY  = /\Anot\s+[\w.]*\b(?:is_authenticated|is_active|is_staff|is_superuser)\b|\Anot\s+[\w.]*\bhas_(?:module_)?perms?\s*\(/
  POSITIVE_IDENTITY = /\b(?:is_authenticated|is_active|is_staff|is_superuser|has_perms?|has_module_perms)\b/
  METHOD_CONDITION  = /\Arequest\.method\s*(==|!=|not\s+in|in)\s*(.+)\z/

  # Whether `cond` holds for an anonymous caller of `method`: "" when it
  # does, the setting it also tests when one decides, nil when it does not
  # hold or this cannot tell. A disjunct holds when each of its conjuncts
  # does: a negated identity test (`not request.user.is_authenticated`,
  # `not self.has_permission()`), `is_anonymous`, a verb test naming
  # `method`, or a setting; a positive identity test fails for anonymous.
  private def anonymous_condition(cond : String, method : String, path : String, lines : Array(String), class_idx : Int32,
                                  attrs : Hash(String, String)) : String?
    # Grouping parentheses are not parsed; a verb tuple is no grouping.
    return if cond.gsub(/\bin\s*\([^()]*\)/, "in _").matches?(/(?:\A|[\s!])\(/)
    cond.split(/\s+or\s+/).each do |disjunct|
      setting = ""
      anonymous = false
      holds = disjunct.split(/\s+and\s+/).all? do |conjunct|
        conjunct = conjunct.strip
        if conjunct.matches?(/\bis_anonymous\b/)
          anonymous = !conjunct.starts_with?("not ")
        elsif conjunct.matches?(NEGATED_IDENTITY)
          anonymous = true
        elsif (call = conjunct.match(/\Anot\s+self\.(\w+)\s*\(/)) &&
              chain_method_body(path, lines, class_idx, call[1], 0).try(&.matches?(ANONYMOUS_REFUSING_CHECK))
          anonymous = true
        elsif conjunct.matches?(POSITIVE_IDENTITY) || conjunct.matches?(/\bself\.\w+\s*\(/)
          false
        elsif (flag = conjunct.match(/\A(not\s+)?self\.(\w+)\z/)) && !(value = literal_truth(attrs[flag[2]]?)).nil?
          value != !flag[1]?.nil?
        elsif verb = conjunct.match(METHOD_CONDITION)
          verbs = verb[2].scan(/['"](\w+)['"]/).map(&.[1].upcase)
          next false if verbs.empty?
          verb[1].in?("==", "in") ? verbs.includes?(method) : !verbs.includes?(method)
        elsif conjunct.includes?("request.method")
          false
        elsif named = conjunct.match(SETTING_READ)
          setting = named[1]
          true
        else
          true
        end
      end
      return setting if holds && anonymous
    end
    nil
  end

  # The truth of a literal attribute value; nil for anything else.
  private def literal_truth(value : String?) : Bool?
    case value
    when "True"                                         then true
    when "False", "None", "0", "[]", "()", "''", "\"\"" then false
    end
  end

  private def chain_method_body(path : String, lines : Array(String), class_idx : Int32, name : String, depth : Int32) : String?
    return if depth > 8
    if body = method_body(lines, class_idx, name)
      return body
    end
    class_bases(class_header(lines, class_idx)).each do |base|
      file, idx = class_site(path, base) || next
      base_lines = read_file_lines(file) || next
      if body = chain_method_body(file, base_lines, idx, name, depth + 1)
        return body
      end
    end
    nil
  end

  # `class X(A, mixins.B, C[T], metaclass=M):` -> ["A", "mixins.B", "C"].
  private def class_bases(header : String) : Array(String)
    open = header.index('(') || return [] of String
    header[(open + 1)..].sub(/\)\s*:[\s\S]*\z/, "").split(',').compact_map do |base|
      base = base.strip
      next if base.includes?('=')
      base.sub(/\[[\s\S]*\z/, "").strip.match(/\A[A-Za-z_][\w.]*\z/).try(&.[0])
    end
  end

  # The module file `name` binds in `path` (`from views import generic`),
  # tried from each enclosing directory outward. A binding back to `path`
  # itself is skipped: `shop/views.py` importing `views` means the
  # top-level `views` package, not itself.
  private def imported_module(path : String, name : String) : String?
    content = read_file(path) || return
    dir = File.dirname(path)
    while @base_paths.any? { |base| Noir::PathScope.under_root?(dir, base) }
      if (target = Noir::ImportGraph::Python.find_imported_symbols(dir, path, content)[name]?) &&
         target[1].empty? && target[0] != path
        return target[0]
      end
      parent = File.dirname(dir)
      break if parent == dir
      dir = parent
    end
    nil
  end

  # `{file, line index}` of the class declaration `base` names in `path`.
  private def class_site(path : String, base : String) : {String, Int32}?
    mod, _, leaf = base.rpartition('.')
    site = if mod.empty?
             python_definition_site(path, leaf)
           elsif module_file = imported_module(path, mod)
             python_definition_site(module_file, leaf)
           end
    file, name = site || return
    file_lines = read_file_lines(file) || return
    class_re = /^\s*class\s+#{Regex.escape(name)}\b/
    idx = file_lines.index(&.matches?(class_re)) || return
    {file, idx}
  end

  # The auth decorator a `@method_decorator(...)` in `decorators` wraps, if
  # it reaches `handler`: a class-level one names the method it decorates.
  # Every one that reaches `handler` runs; the first names the guard.
  # `full` starts with `decorators` and runs on past it.
  private def method_decorator_auth(decorators : String, handler : String?, path : String, full : String = decorators) : Guard?
    found = [] of Guard
    decorators.scan(METHOD_DECORATOR) do |m|
      next unless auth = m[1].match(METHOD_DECORATOR_AUTH)
      target = m[1].match(METHOD_DECORATOR_NAME).try(&.[1])
      next unless target.nil? || target == "dispatch" || target == handler
      description = "Protected by Django #{auth[1]} decorator"
      # Each decorator it applies, judged as if stacked on the handler.
      wrapped = DjangoAccess.call(full[m.begin(0)..]).try(&.[1]).try { |args| DjangoAccess.method_decorator_targets(args) }
      guards = wrapped.try(&.compact_map { |decorator| judge_decorator("@#{decorator}", path) }) || [] of Guard
      found << (guards.empty? ? guard(description, DjangoAccess.unread(description)) : Guard.new(description, guards.flat_map(&.requires).uniq!))
    end
    joined(found)
  end

  # The `class` statement at `idx` through the line that closes its bases:
  # `class WrappedView(\n    LoginRequiredMixin,\n    View,\n):`.
  private def class_header(lines : Array(String), idx : Int32) : String
    String.build do |io|
      depth = 0
      lines[idx, 30].each do |line|
        io << line << ' '
        depth += line.count('(') - line.count(')')
        break if depth <= 0
      end
    end
  end

  # The decorator lines stacked directly above the `def` at `endpoint_line`.
  private def decorator_text(lines : Array(String), endpoint_line : Int32) : String
    idx = endpoint_line - 2
    stack = [] of String
    while idx >= 0
      current = lines[idx].strip
      break if current.empty? || current.starts_with?("def ") || current.starts_with?("class ")
      stack << current
      idx -= 1
    end
    stack.reverse.join(" ")
  end

  # The class enclosing `endpoint_line` (or declared on it, as a ViewSet
  # route is): its header line index and indentation.
  private def enclosing_class(lines : Array(String), endpoint_line : Int32) : {Int32, Int32}?
    idx = endpoint_line - 1
    # A class nested in the body above the method (`class Meta`, a local
    # filter class) is not the one the method belongs to: that one sits
    # at a shallower indent.
    target = lines[idx]
    limit = target.lstrip.starts_with?("class ") ? Int32::MAX : target.size - target.lstrip.size
    while idx >= 0
      raw = lines[idx]
      current = raw.lstrip
      indent = raw.size - current.size
      return {idx, indent} if current.starts_with?("class ") && indent < limit
      return if current.starts_with?("def ") && indent == 0
      idx -= 1
    end
    nil
  end

  # The class-body `permission_classes = ...` value, wherever in the body it
  # sits: a ViewSet route points at the `class` line, above it. The
  # statement comes along when text after the list (`[A] + [B]`) is not read.
  private def class_permission_classes(lines : Array(String), class_idx : Int32, class_indent : Int32) : {String, String?}?
    # The body starts after the header, whose closing `):` of a wrapped
    # bases list sits at the class's own indent.
    idx = class_idx
    depth = 0
    while idx < lines.size
      depth += lines[idx].count('(') - lines[idx].count(')')
      idx += 1
      break if depth <= 0
    end
    while idx < lines.size
      raw = lines[idx]
      current = raw.lstrip
      unless current.empty? || current.starts_with?('#')
        break if raw.size - current.size <= class_indent
        if current.matches?(/^permission_classes\s*=/)
          text = lines[idx, 20].join("\n")
          value = bracketed_after(text, /permission_classes\s*=/) || return
          rest = text[(text.index(value) || 0) + value.size..].lines.first? || ""
          return {value, Analyzer::Python::Helper.strip_python_comment(rest).strip.empty? ? nil : current.strip}
        end
      end
      idx += 1
    end
    nil
  end

  # `{line index, indent}` of each base in `header` that is declared in
  # this same file.
  # ponytail: same file only; a base imported from another module is not read.
  private def same_file_bases(lines : Array(String), header : String) : Array({Int32, Int32})
    open = header.index('(') || return [] of {Int32, Int32}
    names = header[(open + 1)..].sub(/\)\s*:[\s\S]*\z/, "").split(',').compact_map do |base|
      base.strip.sub(/\[[\s\S]*\z/, "").match(/\A[A-Za-z_]\w*\z/).try(&.[0])
    end
    return [] of {Int32, Int32} if names.empty?
    found = [] of {Int32, Int32}
    lines.each_with_index do |line, idx|
      next unless line.includes?("class ") && (m = line.match(/^(\s*)class\s+(\w+)\s*[(:]/))
      found << {idx, m[1].size} if names.includes?(m[2])
    end
    found
  end

  # The guard; one with empty text when the view is DRF but its
  # permissions leave this method open (so nothing else may tag it); nil
  # when DRF has nothing to say about the endpoint. DRF reads one list,
  # each source replacing the next: `get_permissions`, then an action's or
  # `@permission_classes`' list, then the view's `permission_classes`, then
  # `DEFAULT_PERMISSION_CLASSES` (DRF API guide, Permissions: "Setting the
  # permission policy").
  private def check_drf_permissions(lines : Array(String), endpoint_line : Int32, method : String, url : String,
                                    class_lines : Array(String) = lines, class_line : Int32 = endpoint_line) : Guard?
    decorators = decorator_text(lines, endpoint_line)
    # `@action(..., permission_classes=[...])` / `@permission_classes([...])`
    own = bracketed_after(decorators, /permission_classes\s*[=(]/)
    decorator_own = !own.nil?
    unread_list = nil
    drf = decorators.includes?("@api_view")
    action = drf_action(lines, endpoint_line, method, url)
    get_permissions = nil
    lines = class_lines
    @drf_view_attrs = nil
    if klass = enclosing_class(class_lines, class_line)
      # The class, then the bases it inherits from in the same file: a
      # `permission_classes` (or the APIView base) set on a shared mixin
      # applies to every view built on it.
      queue = [klass]
      seen = Set(Int32).new
      attrs = Hash(String, String).new
      complete = true
      while (current = queue.shift?) && seen.size < 8
        class_idx, class_indent = current
        next unless seen.add?(class_idx)
        header = class_header(lines, class_idx)
        get_permissions ||= method_body(lines, class_idx, "get_permissions")
        unless decorator_own
          drf ||= header.matches?(DRF_VIEW_BASE)
          if own.nil? && (statement = class_permission_classes(lines, class_idx, class_indent))
            own, unread_list = statement
          end
        end
        class_attributes(lines, class_idx).each { |name, value| attrs[name] = value unless attrs.has_key?(name) }
        bases = same_file_bases(lines, header)
        complete &&= class_base_names(header).size == bases.size + library_base_count(lines, header) &&
                     !attributes_set_outside?(lines, class_idx, header)
        queue.concat bases
      end
      @drf_view_attrs = {attrs, complete && queue.empty?}
    end

    # A `get_permissions` override decides in place of `permission_classes`
    # for the actions it answers itself (`:inherit` hands over to the list).
    listed = get_permissions.try { |body| listed_permissions(body, action, method) }
    project = drf_project(lines, method)
    found =
      if listed.is_a?(String)
        drf_guard(listed, method, "DRF get_permissions", project) || open_drf
      elsif own
        drf_guard(own, method, "DRF permission_classes", project) || (drf ? open_drf : nil)
      elsif drf
        default_drf_guard(method)
      end
    return found if found.nil? || found.description.empty?
    requires = found.requires
    if own && unread_list && !listed.is_a?(String)
      requires = Access.clauses(DjangoAccess.unread(unread_list), unread_list)
    end
    if get_permissions && listed.nil?
      # DRF calls the override, which this did not read, instead of the
      # list; only `super().get_permissions() + [...]` keeps the list.
      requires =
        if extra = get_permissions.strip.match(SUPER_PERMISSIONS_PLUS).try(&.[1].gsub(/\(\s*\)/, ""))
          requires + Access.clauses(DjangoAccess.drf(extra, method, project), extra)
        else
          Access.clauses(DjangoAccess.unread("get_permissions"), "get_permissions")
        end
    end
    # With no authenticator every request is anonymous to DRF.
    if decorators.matches?(NO_AUTHENTICATORS) || @drf_view_attrs.try(&.[0]["authentication_classes"]?.in?("[]", "()"))
      requires += Access.clauses(DjangoAccess.unresolved("authentication_classes = []"), "authentication_classes = []")
    end
    Guard.new(found.description, requires)
  end

  SUPER_PERMISSIONS_PLUS = /\Areturn\s+super\([^)]*\)\.get_permissions\(\)\s*\+\s*(\[[\w.\s,()]*\])\z/
  NO_AUTHENTICATORS      = /\bauthentication_classes\s*[=(]\s*[\[(]\s*[\])]/

  private def default_drf_guard(method : String) : Guard
    defaults = @drf_default_permissions
    verdicts = defaults.map { |perms| permissions_refusal(perms, method) }
    return open_drf if verdicts.empty? || verdicts.any?(Nil)
    setting = verdicts.compact.max_by(&.size)
    description = setting.empty? ? "Protected by DRF DEFAULT_PERMISSION_CLASSES" : "Protected by DRF DEFAULT_PERMISSION_CLASSES (settings.#{setting} decides; a setting can make it public)"
    project = drf_project([] of String, method)
    cnfs = defaults.map { |perms| DjangoAccess.drf(perms, method, project) }.uniq!
    # Which settings module runs is decided at deploy time: only what
    # they all require is known.
    cnf = cnfs.size == 1 ? cnfs[0] : cnfs.reduce { |left, right| left & right } + DjangoAccess.unresolved("DEFAULT_PERMISSION_CLASSES differs between settings modules")
    guard(description, cnf, "DEFAULT_PERMISSION_CLASSES")
  end

  # A permission class that is not DRF's own, by import or because the
  # project defines one of that name, is read by this tagger's verdict on
  # it: whether it refuses an anonymous caller is known, nothing more.
  private def drf_project(lines : Array(String), method : String) : Proc(String, String, Access::CNF?)
    ->(name : String, source : String) { drf_project_class(name, source, lines, method) }
  end

  private def drf_project_class(name : String, source : String, lines : Array(String), method : String) : Access::CNF?
    leaf = name.rpartition('.')[2]
    shadowed = @permission_classes.has_key?(leaf)
    return if drf_library?(name, lines) || (DjangoAccess::DRF_CLASSES.includes?(leaf) && !shadowed)
    verdicts = shadowed ? @permission_classes[leaf].map { |klass| class_refusal(klass, method, 0) }.uniq! : [permission_refusal(leaf, method)]
    case verdict = verdicts.size == 1 ? verdicts[0] : nil
    when nil then DjangoAccess.unresolved(source)
    when ""  then DjangoAccess.unread(source)
    else          DjangoAccess.liftable(DjangoAccess.unread(source), "settings.#{verdict}")
    end
  end

  # Whether `name` is DRF's in the module whose `lines` are given: a dotted
  # settings path, or a name or module imported from `rest_framework`.
  private def drf_library?(name : String, lines : Array(String)) : Bool
    return true if name.starts_with?("rest_framework.")
    bound = Regex.escape(name.partition('.')[0])
    lines.any? do |line|
      line.matches?(/\A\s*from\s+rest_framework(?:\.\w+)*\s+import\b[^#]*\b#{bound}\b/) ||
        line.matches?(/\A\s*import\s+rest_framework(?:\.\w+)*\s+as\s+#{bound}\b/)
    end
  end

  private def open_drf : Guard
    Guard.new("", [] of Access::Clause)
  end

  DRF_WRITE_ACTIONS = {"POST" => "create", "PUT" => "update", "PATCH" => "partial_update", "DELETE" => "destroy"}

  # The ViewSet action serving the endpoint: the method it points at, past
  # its decorators (`@action def publish`, `def list`), else the one a
  # router maps its verb to: GET is `retrieve` on a detail route and `list`
  # on the collection.
  private def drf_action(lines : Array(String), endpoint_line : Int32, method : String, url : String) : String
    depth = 0
    lines[(endpoint_line - 1)..]?.try &.each do |raw|
      code = raw.lstrip
      if depth == 0
        if name = code.match(/\A(?:async\s+)?def\s+(\w+)/).try(&.[1])
          return name
        end
        break unless code.starts_with?('@')
      end
      depth += code.count("([{") - code.count(")]}")
    end
    verb = method.upcase
    return url.rstrip('/').ends_with?('}') ? "retrieve" : "list" if verb == "GET" || verb == "HEAD"
    DRF_WRITE_ACTIONS[verb]? || ""
  end

  PERMISSION_BRANCH  = /\A(if|elif|else)\b\s*(.*?)\s*:\s*(.*)\z/
  PERMISSION_TEST    = /\Aself\.(action|request\.method)\s*(==|!=|in|not\s+in)\s*(.+)\z/
  PERMISSION_ASSIGN  = /\A(?:self\.)?permission_classes\s*=\s*([\[(].*[\])])\z/
  PERMISSION_INHERIT = /\Areturn\s+(?:super\([^)]*\)\.get_permissions\(\)|\[\s*\w+\(\)\s+for\s+\w+\s+in\s+(?:self\.)?permission_classes\s*\])\z/
  PERMISSION_RETURN  = /\Areturn\s+([\[(].*[\])])\z/

  # The permission classes the `get_permissions` body returns for a request
  # of `action` / `method`, as the text of the list. Read: an `if` / `elif`
  # / `else` chain whose tests compare `self.action` or
  # `self.request.method` with string literals (or `SAFE_METHODS`), a
  # returned list of instances, and a `permission_classes = [...]`
  # assignment the return then instantiates. Nil when the body hands over
  # to the view's `permission_classes` (`super().get_permissions()`) or does
  # anything else: the caller then judges the view as if it had no override.
  private def listed_permissions(body : String, action : String, method : String) : String | Symbol?
    statements = [] of {Int32, String}
    depth = 0
    body.each_line do |raw|
      code = Analyzer::Python::Helper.strip_python_comment(raw).rstrip
      next if code.blank?
      if depth > 0
        statements[-1] = {statements[-1][0], "#{statements[-1][1]} #{code.strip}"}
      else
        statements << {code.size - code.lstrip.size, code.strip}
      end
      depth += code.count("([{") - code.count(")]}")
    end
    level = statements.first?.try(&.[0]) || return

    assigned = nil
    chain_open = false
    statements.each_with_index do |(indent, code), index|
      next unless indent == level
      next if code.starts_with?('"') || code.starts_with?('\'')
      executed = [code]
      if branch = code.match(PERMISSION_BRANCH)
        taken = case branch[1]
                when "if"   then permission_test(branch[2], action, method)
                when "elif" then chain_open ? permission_test(branch[2], action, method) : false
                else             chain_open
                end
        return if taken.nil?
        chain_open = !taken if branch[1] == "if" || taken
        next unless taken
        executed = statements[(index + 1)..].take_while { |entry| entry[0] > level }.map(&.[1])
        executed.unshift(branch[3]) unless branch[3].empty?
      end
      executed.each do |statement|
        if statement.matches?(PERMISSION_INHERIT)
          return assigned || :inherit
        elsif listed = (statement.match(PERMISSION_ASSIGN) || statement.match(PERMISSION_RETURN)).try(&.[1].gsub(/\(\s*\)/, ""))
          # Only class names and DRF's `|` `&` `~` composition: not a
          # comprehension or a conditional expression.
          return if !listed.matches?(/\A[\w.\s,|&~()\[\]]*\z/) || listed.matches?(/\b(?:for|if|else|lambda)\b/)
          return listed if statement.starts_with?("return")
          assigned = listed
        else
          return
        end
      end
    end
    nil
  end

  # Whether a `get_permissions` branch test holds for the request; nil when
  # it is not one comparison of `self.action` / `self.request.method`.
  private def permission_test(condition : String, action : String, method : String) : Bool?
    test = condition.match(PERMISSION_TEST) || return
    return if test[3].matches?(/\s(?:and|or)\s/)
    verb = test[1] != "action"
    values = test[3].scan(/['"]([^'"]*)['"]/).map(&.[1])
    values = SAFE_METHODS if values.empty? && verb && test[3].matches?(/\A(?:\w+\.)?SAFE_METHODS\z/)
    return if values.empty?
    holds = values.includes?(verb ? method.upcase : action)
    test[2] == "==" || test[2] == "in" ? holds : !holds
  end

  # A setting decides only inside a project class, which `project` reads.
  private def drf_guard(perms : String, method : String, source : String, project : Proc(String, String, Access::CNF?)) : Guard?
    setting = permissions_refusal(perms, method) || return
    description = setting.empty? ? "Protected by #{source}" : "Protected by #{source} (settings.#{setting} decides; a setting can make it public)"
    guard(description, DjangoAccess.drf(perms, method, project), perms.gsub(/\s+/, " "))
  end

  # DRF checks every class in `permission_classes` and refuses when any
  # one does, and composes classes with `~`, `&` and `|` (binding in that
  # order, parentheses grouping): `A | B` refuses only when both
  # alternatives do, `A & B` when either does, and `~A` is not judged.
  # Nil when anonymous gets through; else the setting the refusal depends
  # on ("" for none).
  private def permissions_refusal(perms : String, method : String) : String?
    # Settings name classes by dotted path in quotes.
    tokens = perms.gsub(/"([^"\n]*)"|'([^'\n]*)'/) { " #{$1? || $2?} " }.scan(/[A-Za-z_][\w.]*|[&|~()\[\],]/).map(&.[0])
    perm_any(tokens, 0, method)[0]
  end

  private def perm_any(tokens : Array(String), pos : Int32, method : String) : {String?, Int32}
    verdict, pos = perm_all(tokens, pos, method)
    verdicts = [verdict]
    while tokens[pos]? == "|"
      verdict, pos = perm_all(tokens, pos + 1, method)
      verdicts << verdict
    end
    {verdicts.any?(Nil) ? nil : verdicts.compact.max_by(&.size), pos}
  end

  # `&`, and the commas between `permission_classes` entries.
  private def perm_all(tokens : Array(String), pos : Int32, method : String) : {String?, Int32}
    verdict, pos = perm_atom(tokens, pos, method)
    verdicts = [verdict]
    while tokens[pos]?.in?("&", ",")
      pos += 1
      break if tokens[pos]?.nil? || tokens[pos].in?(")", "]")
      verdict, pos = perm_atom(tokens, pos, method)
      verdicts << verdict
    end
    {verdicts.compact.min_by?(&.size), pos}
  end

  private def perm_atom(tokens : Array(String), pos : Int32, method : String) : {String?, Int32}
    case token = tokens[pos]?
    when nil, ")", "]", "&", "|", "," then {nil, pos}
    when "~"                          then {nil, perm_atom(tokens, pos + 1, method)[1]}
    when "(", "["
      verdict, pos = perm_any(tokens, pos + 1, method)
      pos += 1 if tokens[pos]?.in?(")", "]")
      {verdict, pos}
    else
      pos += 1
      # An instance (`HasScope()`): its arguments are not the expression.
      if tokens[pos]? == "("
        depth = 0
        while pos < tokens.size
          depth += 1 if tokens[pos] == "("
          depth -= 1 if tokens[pos] == ")"
          pos += 1
          break if depth == 0
        end
      end
      {permission_refusal(token.split('.').last, method), pos}
    end
  end

  # Whether permission class `name` refuses an anonymous caller `method`,
  # as `permissions_refusal` reports it. A project class is judged by its
  # `has_permission` (or, when that hands on to `super()`, its bases'),
  # and a DjangoModelPermissions subclass by the `authenticated_users_only`
  # it sets: False lets anonymous through, a setting makes it conditional.
  EARLY_ALLOW = /^[ \t]*if[ \t]+([^\n]+?):[ \t]*(?:\n[ \t]*)?return[ \t]+True\b/m

  private def permission_refusal(name : String, method : String, depth = 0) : String?
    return "" if name.matches?(DRF_AUTH_PERMISSION_NAME)
    return "" if name.matches?(DRF_API_KEY_PERMISSION_NAME) && !@permission_classes.has_key?(name)
    if name.matches?(DRF_WRITE_ONLY_PERMISSION_NAME)
      return SAFE_METHODS.includes?(method.upcase) ? nil : ""
    end
    return if depth > 4
    candidates = @permission_classes[name]? || return
    # Two project classes sharing the name: only a verdict they agree on.
    verdicts = candidates.map { |klass| class_refusal(klass, method, depth) }.uniq!
    verdicts.size == 1 ? verdicts.first : nil
  end

  private def class_refusal(klass : PermissionClass, method : String, depth : Int32) : String?
    setting = nil
    # Decided statement by statement. A refusal reached through `super()`
    # is left to the readers below, which note a setting the base reads.
    if (body = klass.has_permission) && (branch = branch_verdict(klass, body, method, depth))
      return if branch.t?
      return "" if branch.f? && !body.matches?(SUPER_HAS_PERMISSION)
    end
    if (body = klass.has_permission) && (verdict = return_verdict(klass, body, method, depth))
      return verdict.f? ? "" : nil
    end
    if body = klass.has_permission
      # `if request.method in SAFE_METHODS: return True` opens reads; `if
      # not settings.LOGIN_REQUIRED: return True` makes the rest conditional.
      body.scan(EARLY_ALLOW) do |allow|
        cond = allow[1]
        return if cond.includes?("SAFE_METHODS") && !cond.matches?(/\bnot\s+in\b/) && SAFE_METHODS.includes?(method.upcase)
        setting ||= cond.match(SETTING_READ).try(&.[1])
      end
      if body.matches?(ANONYMOUS_REFUSING_CHECK) || refusing_helper_call?(klass.path, body)
        return if body.includes?("SAFE_METHODS") && SAFE_METHODS.includes?(method.upcase)
        return setting || body.match(SETTING_READ).try(&.[1]) || ""
      end
      # A key compared to a setting (`token == settings.TOKEN`) is the check
      # itself: only an allow gated by a setting makes it conditional.
      if refuses_missing_credential?(body)
        return if body.includes?("SAFE_METHODS") && SAFE_METHODS.includes?(method.upcase)
        return setting || ""
      end
      return unless body.matches?(/\bsuper\s*\(\s*\)\s*\.has_permission\b/)
    end
    # DjangoModelPermissions refuses anonymous callers only while
    # `authenticated_users_only` holds.
    if flag = klass.authenticated_users_only
      return if flag == "False"
      setting ||= flag.match(SETTING_READ).try(&.[1])
    end
    klass.bases.each do |base|
      return setting || "" if library_api_key_base?(base, klass.path)
      if verdict = permission_refusal(base, method, depth + 1)
        return setting || verdict
      end
    end
    nil
  end

  # A base bound to djangorestframework-api-key's class in `path`: by its
  # own name in a module that uses the library, or by an import alias
  # (`HasAPIKey as LibHasAPIKey`).
  private def library_api_key_base?(base : String, path : String) : Bool
    source = read_file(path) || return false
    return false unless source.includes?("rest_framework_api_key")
    return true if base.matches?(DRF_API_KEY_PERMISSION_NAME)
    source.matches?(/\bimport\b[^\n]*\b(?:HasAPIKey|BaseHasAPIKey)\s+as\s+#{Regex.escape(base)}\b/)
  end

  # `key = self.get_key(request)` (or `request.headers.get(...)`), then
  # `if not key: return False` at the same level (not under a verb or other
  # branch), or a top-level `return request.headers.get("X-Api-Key") ==
  # settings.KEY`, with no truthy `return` before it but one under a plain
  # `SAFE_METHODS` test (only reached for safe verbs) or a `return True` a
  # setting gates (the caller notes the setting): the class turns away a
  # caller who brings no credential (Read the Docs' `HasBuildAPIKey`). The
  # variable or compared field must name a credential, or the value it is
  # compared to be a setting or the environment: anyone can send
  # `X-Requested-With: XMLHttpRequest`, and a `debug =
  # request.GET.get("debug")` flag decides nothing.
  CREDENTIAL_READ    = /^([ \t]*)(\w*(?:key|token|secret|signature|credential|password)\w*)[ \t]*=(?!=)[^\n]*\brequest\b/im
  MISSING_REFUSAL    = /^([ \t]*)if[ \t]+(?:not[ \t]+(\w+)|(\w+)[ \t]+is[ \t]+None)[ \t]*:[ \t]*(?:\n[ \t]*)?(?:return[ \t]+False\b|raise\b)/m
  ALLOW_RETURN       = /\breturn[ \t]+(?!False\b|None\b|0\b)\S/
  SAFE_METHODS_ALLOW = /^[ \t]*if[ \t]+([^\n]*)\bin[ \t]+(?:\w+\.)?SAFE_METHODS[ \t]*:[ \t]*(?:\n[ \t]*)?return[ \t]+(?!False\b|None\b)\S/m
  REQUEST_COMPARE    = /^([ \t]*)return[ \t]+request\.(?:headers|META|GET|POST|query_params|data)\b([^\n=]*)==[ \t]*([^\n]+)/m
  CREDENTIAL_NAME    = /key|token|secret|signature|credential|password|authorization/i
  SECRET_VALUE       = /\A(?:settings\.|(?:os\.)?(?:environ|getenv)\b|\w*(?:key|token|secret)\w*\b)/i

  private def refuses_missing_credential?(body : String) : Bool
    return false unless body.matches?(CREDENTIAL_READ) || body.matches?(REQUEST_COMPARE)
    # The first allow a caller without a credential could reach.
    # A verb test `or`-ed with another admit (`view.public or request.method
    # in SAFE_METHODS`) lets unsafe verbs through too: not excused.
    excused = body.scan(SAFE_METHODS_ALLOW).reject(&.[1].matches?(/\bor\b|\bnot\s*\z/)).map { |m| m.begin(0)...m.end(0) }
    body.scan(EARLY_ALLOW) { |m| excused << (m.begin(0)...m.end(0)) if m[1].matches?(SETTING_READ) }
    first_allow = body.scan(ALLOW_RETURN).find { |m| excused.none?(&.includes?(m.begin(0))) }.try(&.begin(0)) || body.size
    top = body.each_line.reject(&.blank?).min_of? { |line| line.size - line.lstrip.size } || 0
    compared = body.scan(REQUEST_COMPARE).any? do |m|
      next false unless m[1].size == top && m.begin(0) + m[1].size <= first_allow
      value = m[3].strip
      next false if value.starts_with?("None")
      m[2].matches?(CREDENTIAL_NAME) || value.matches?(SECRET_VALUE)
    end
    return true if compared
    refusals = body.scan(MISSING_REFUSAL)
    body.scan(CREDENTIAL_READ).any? do |read|
      read[1].size == top && refusals.any? do |refusal|
        (refusal[2]? || refusal[3]?) == read[2] && refusal[1] == read[1] &&
          refusal.begin(0) > read.end(0) && refusal.begin(0) < first_allow
      end
    end
  end

  # A helper that turns an anonymous caller away before anything lets it
  # through: `if not request.user.is_authenticated: return False`.
  ANONYMOUS_EARLY_REFUSAL = /^[ \t]*if[ \t]+(?:not[ \t]+[\w.]*\buser\.is_authenticated|[\w.]*\buser\.is_anonymous)\b(?:[ \t]+or\b[^:\n]*)?[ \t]*:[ \t]*(?:\n[ \t]*)?(?:return[ \t]+False\b|raise\b)/m

  # A `has_permission` that is a single `return` of a boolean expression
  # calling a project helper (`return (in_group(request, ["guest"]) and
  # request.method in SAFE_METHODS) or in_group(request, ["user"])`),
  # evaluated for an anonymous caller of `method`: F when it refuses, T or
  # Unknown when it may let the caller through. Nil when the body is any
  # other shape, which the readers below judge.
  private def return_verdict(klass : PermissionClass, body : String, method : String, depth : Int32) : MwTri?
    code = [] of String
    pending = ""
    body.each_line do |line|
      line = Analyzer::Python::Helper.strip_python_comment(line).strip
      next if line.empty?
      pending = pending.empty? ? line : "#{pending} #{line}"
      next if mw_mask(pending)[1] > 0
      code << pending
      pending = ""
    end
    returned = code.last?.try(&.match(/\Areturn\s+(.+)\z/)).try(&.[1]) || return
    # Only plain assignments may come before it.
    return unless code[0...-1].all?(&.matches?(/\A\w+\s*=(?!=)/))
    calls = returned.scan(/(?<![\w.])([A-Za-z_]\w*)\s*\(/).map(&.[1])
    # `return request.method in permissions.SAFE_METHODS` (a read-only
    # permission) is decided by the verb alone.
    verb_only = calls.empty? && returned.includes?("request.method")
    return unless verb_only || calls.any? { |name| resolve_def(klass.path, name) }
    verdict = perm_bool(returned, klass, method, depth)
    # Undecided past the verb (`or request.user.has_perm(...)`): the
    # readers below judge the body, as they did before verbs were read.
    verdict unless verb_only && verdict.unknown?
  end

  private def perm_bool(expr : String, klass : PermissionClass, method : String, depth : Int32) : MwTri
    expr = expr.strip
    while expr.starts_with?('(') && mw_mask(expr)[0].index(')') == expr.size - 1
      expr = expr[1...-1].strip
    end
    masked = mw_mask(expr)[0]
    {/\s+or\s+/, /\s+and\s+/}.each_with_index do |word, kind|
      parts = mw_split(expr, masked, word)
      next if parts.size < 2
      values = parts.map { |part| perm_bool(part, klass, method, depth) }
      return kind == 0 ? mw_or(values) : mw_and(values)
    end
    return mw_not(perm_bool(expr[4..], klass, method, depth)) if masked.matches?(/\Anot\s/)
    if verb = expr.match(/\Arequest\.method(?:\.upper\(\))?\s*(==|!=|not\s+in|in)\s*(.+)\z/)
      verbs = verb[2].strip.split('.').last == "SAFE_METHODS" ? SAFE_METHODS : mw_literals(verb[2]).map(&.upcase)
      # A verb list held in a name (`self.ADD_METHODS`) is not read.
      return MwTri::Unknown if verbs.empty?
      hit = verbs.includes?(method.upcase)
      return (verb[1] == "==" || verb[1] == "in") == hit ? MwTri::T : MwTri::F
    end
    return MwTri::F if expr.matches?(/\A[\w.]*\buser\.(?:is_authenticated|is_staff|is_superuser|is_active)\z/)
    return MwTri::T if expr.matches?(/\A[\w.]*\buser\.is_anonymous\z/)
    return MwTri::T if expr == "True"
    return MwTri::F if expr.in?("False", "None")
    # An anonymous request carries no `request.auth`.
    return MwTri::F if expr.matches?(/\A(?:request\.auth|isinstance\s*\(\s*request\.auth\s*,[^()]*(?:\([^()]*\))?[^()]*\))\z/)
    if attr = expr.match(VIEW_ATTRIBUTE_TEST)
      kind = attr[1]? ? :present : attr[2]? ? :value : :getattr
      return view_attribute_value(attr[1]? || attr[2]? || attr[3], kind, attr[4]?)
    end
    if expr.matches?(/\Asuper\s*\(\s*\)\s*\.has_permission\s*\(/)
      return MwTri::F if klass.bases.any? { |base| permission_refusal(base, method, depth + 1) }
      # Every base read and letting the caller through (DRF's own
      # `BasePermission` allows): open.
      open = depth < 4 && klass.bases.all? do |base|
        base == "BasePermission" ||
          @permission_classes[base]?.try(&.all? { |candidate| class_refusal(candidate, method, depth + 1).nil? })
      end
      return open ? MwTri::T : MwTri::Unknown
    end
    if expr.matches?(/\A[A-Za-z_]\w*\s*\(/) && refusing_helper_call?(klass.path, "return #{expr}")
      return MwTri::F
    end
    MwTri::Unknown
  end

  SUPER_HAS_PERMISSION = /\bsuper\s*\(\s*\)\s*\.has_permission\b/

  # `hasattr(view, "x")`, `view.x`, `getattr(view, "x"[, default])`.
  VIEW_ATTRIBUTE_TEST = /\A(?:hasattr\s*\(\s*view\s*,\s*['"](\w+)['"]\s*\)|view\.(\w+)|getattr\s*\(\s*view\s*,\s*['"](\w+)['"]\s*(?:,\s*([^()]*?))?\s*\))\z/

  # A view attribute as the view class sets it: `is_private = True` read
  # on the class and its bases. Absent counts only when every base was
  # read (or is a library class); otherwise the attribute may be set on an
  # unread base.
  private def view_attribute_value(name : String, kind : Symbol, default : String?) : MwTri
    attrs, complete = @drf_view_attrs || return MwTri::Unknown
    if value = attrs[name]?
      return MwTri::T if kind == :present
      return MwTri::T if value == "True"
      return MwTri::F if value.in?("False", "None", "0", "[]", "()", "''", "\"\"")
      return MwTri::Unknown
    end
    # Absent from the project classes, a name DRF or Django defines on
    # every view (or sets on it per request) is still there.
    return MwTri::Unknown if !complete || LIBRARY_VIEW_ATTRIBUTE.matches?(name)
    return MwTri::F if kind == :present
    # `view.x` / `getattr(view, "x")` with no default raise AttributeError.
    return MwTri::Unknown if kind == :value || default.nil?
    case default.strip
    when "False", "None" then MwTri::F
    when "True"          then MwTri::T
    else                      MwTri::Unknown
    end
  end

  # ponytail: DRF's APIView / GenericAPIView / ViewSetMixin and Django's
  # View attributes and handler methods, since the library source is not
  # scanned; extend it when a project tests another one.
  LIBRARY_VIEW_ATTRIBUTE = /\A(?:get_\w+|perform_\w+|check_\w+|initial\w*|(?:renderer|parser|authentication|throttle|permission)_classes|content_negotiation_class|metadata_class|versioning_class|settings|schema|allowed_methods|default_response_headers|headers|request|response|args|kwargs|format_kwarg|queryset|serializer_class|lookup_field|lookup_url_kwarg|filter_backends|pagination_class|paginator|action|action_map|basename|detail|suffix|name|description|http_method_names|dispatch|setup|options|list|create|retrieve|update|partial_update|destroy|get|post|put|patch|delete|head)\z/

  # `NAME = value` statements directly in the class body at `class_idx`;
  # a method or a `self.NAME =` assignment in it sets NAME to an unknown
  # value (`@property def is_private`, `self.is_private = True`).
  private def class_attributes(lines : Array(String), class_idx : Int32) : Hash(String, String)
    attrs = Hash(String, String).new
    body = class_body(lines, class_idx).lines
    level = body.compact_map { |line| line.blank? || line.lstrip.starts_with?('#') ? nil : line.size - line.lstrip.size }.min?
    return attrs unless level
    body.each do |line|
      if m = line.match(/\A\s*([A-Za-z_]\w*)\s*(?::[^=\n]+)?=(?!=)\s*(.+?)\s*(?:#.*)?\z/)
        # Deeper than the class body (`if X: is_private = True`): set to
        # a value not read.
        value = line.size - line.lstrip.size == level ? m[2] : ""
        attrs[m[1]] = value unless attrs.has_key?(m[1])
        next
      end
      line.scan(/\A\s*(?:async\s+)?def\s+(\w+)|\bself\.(\w+)\s*=(?!=)/) do |found|
        name = found[1]? || found[2]
        attrs[name] = "" unless attrs.has_key?(name)
      end
    end
    attrs
  end

  # Whether something outside the class body can set its attributes: a
  # class decorator (`@make_public` doing `cls.public = True`) or a
  # `ClassName.attr = ...` assignment in the file.
  private def attributes_set_outside?(lines : Array(String), class_idx : Int32, header : String) : Bool
    return true if class_idx > 0 && lines[class_idx - 1].lstrip.starts_with?('@')
    name = header.match(/\bclass\s+(\w+)/).try(&.[1]) || return true
    assignment = /\A\s*#{name}\.\w+\s*=(?!=)|\bsetattr\s*\(\s*#{name}\s*,/
    lines.any? { |line| line.includes?(name) && line.matches?(assignment) }
  end

  private def class_base_names(header : String) : Array(String)
    open = header.index('(') || return [] of String
    header[(open + 1)..].sub(/\)\s*:[\s\S]*\z/, "").split(',').compact_map do |base|
      base = base.strip.sub(/\[[\s\S]*\z/, "")
      base.empty? || base.includes?('=') ? nil : base
    end
  end

  # How many of `header`'s bases are `object` or classes imported from
  # DRF / Django, which set no project attribute on the view.
  private def library_base_count(lines : Array(String), header : String) : Int32
    class_base_names(header).count do |base|
      next true if base == "object"
      import_re = /\A\s*from\s+(?:rest_framework|django)\b[\w.]*\s+import\b.*\b#{Regex.escape(base.split('.').first)}\b/
      lines.any? { |line| line.lstrip.starts_with?("from ") && line.matches?(import_re) }
    end
  end

  # `has_permission` read statement by statement for an anonymous caller
  # of `method`: each top-level `if C: return X` (or `raise`) is an exit
  # taken when C holds, then the closing `return Y`. A statement that
  # cannot answer (an assignment, a call, a block holding no `return`) is
  # passed over; any other block holding a `return` leaves the rest
  # undecided. Nil when the body has no such exit to read.
  private def branch_verdict(klass : PermissionClass, body : String, method : String, depth : Int32) : MwTri?
    statements = permission_statements(body)
    top = statements.min_of?(&.[0]) || return
    exits = [] of {String, String}
    rest = MwTri::F # falling off the end returns None
    idx = 0
    while idx < statements.size
      indent, code = statements[idx]
      block_end = idx + 1
      while block_end < statements.size && statements[block_end][0] > indent
        block_end += 1
      end
      block = statements[(idx + 1)...block_end].map(&.[1])
      head, inline = mw_split_inline(code)
      block.unshift(inline) if inline
      if code.matches?(/\Areturn\b/)
        rest = perm_bool(code.lchop("return").strip, klass, method, depth)
        break
      elsif code.matches?(/\Araise\b/)
        rest = MwTri::F
        break
      elsif (cond = head.match(/\Aif\s+(.+):\z/)) && !statements[block_end]?.try { |s| s[0] == top && s[1].matches?(/\A(?:elif|else)\b/) }
        if block.size == 1 && (exit = block[0].match(/\A(?:return\s+(.+)|raise\b.*)\z/))
          exits << {cond[1], exit[1]? || "False"}
        elsif !block.all? { |statement| plain_assignment?(statement) }
          rest = MwTri::Unknown
          break
        end
      elsif !plain_assignment?(code) && !(head.matches?(/\A(?:if|elif|else)\b.*:\z/) && block.all? { |statement| plain_assignment?(statement) })
        # A call (`ensure(...)`, `view.permission_denied(...)`), an
        # `assert`, a loop or `try` may refuse on its own: not read.
        rest = MwTri::Unknown
        break
      end
      idx = block_end
    end
    return if exits.empty?
    exits.reverse_each do |test, returned|
      taken = perm_bool(test, klass, method, depth)
      value = perm_bool(returned, klass, method, depth)
      rest = taken.t? ? value : taken.f? ? rest : (value == rest ? value : MwTri::Unknown)
    end
    rest
  end

  SAFE_CALLS = %w[getattr hasattr isinstance bool len str int list tuple set dict]

  # `x = expr` / `x: T = expr` calling nothing that could raise a refusal
  # (only builtins such as `getattr`): a statement that cannot answer.
  private def plain_assignment?(statement : String) : Bool
    return false unless statement.matches?(/\A[A-Za-z_][\w.]*\s*(?::[^=]+)?=(?!=)/)
    # `required = getattr(view, 'x')(request)` / `CHECKS["login"](...)`
    # call something not named.
    return false if statement.matches?(/[)\]]\s*\(/)
    statement.scan(/([\w.]+)\s*\(/).all?(&.[1].in?(SAFE_CALLS))
  end

  # The logical statements of a method body, `{indent, code}`, with
  # comments and docstrings dropped and bracketed continuations joined.
  private def permission_statements(body : String) : Array({Int32, String})
    statements = [] of {Int32, String}
    pending = ""
    indent = 0
    body.gsub(DOCSTRING, "").each_line do |raw|
      line = Analyzer::Python::Helper.strip_python_comment(raw).rstrip
      next if line.strip.empty?
      if pending.empty?
        indent = line.size - line.lstrip.size
        pending = line.strip
      else
        pending = "#{pending} #{line.strip}"
      end
      next if mw_mask(pending)[1] > 0
      statements << {indent, pending}
      pending = ""
    end
    statements
  end

  # Whether `body` (a `has_permission` in `file`) is nothing but `return
  # helper(...)` of a project function that refuses an anonymous caller
  # first: `return has_group_permission(request, ["user"])`. A call that
  # is one alternative (`helper(...) or view.action == "list"`) or sits
  # under a verb branch decides nothing on its own.
  private def refusing_helper_call?(file : String, body : String) : Bool
    code = body.lines.map { |line| Analyzer::Python::Helper.strip_python_comment(line).strip }.reject(&.empty?).join(' ')
    call = code.match(/\Areturn\s+([A-Za-z_][\w.]*)\s*\(/) || return false
    depth = 0
    code.each_char_with_index do |char, idx|
      next if idx < call.end - 1
      depth += 1 if char == '('
      depth -= 1 if char == ')'
      return false if depth == 0 && idx != code.size - 1
    end
    target = resolve_def(file, call[1]) || return false
    helper = python_defs(target[0])[target[1]]
    !!(match = helper.match(ANONYMOUS_EARLY_REFUSAL)) && !helper[0, match.begin].matches?(/\breturn[ \t]+True\b/)
  end

  private def login_not_required?(lines : Array(String), endpoint_line : Int32) : Bool
    return true if decorator_text(lines, endpoint_line).matches?(LOGIN_NOT_REQUIRED)
    if klass = enclosing_class(lines, endpoint_line)
      class_idx = klass[0]
      return true if class_header(lines, class_idx).matches?(LOGIN_NOT_REQUIRED_BASE)
      return true if decorator_text(lines, class_idx + 1).matches?(LOGIN_NOT_REQUIRED)
    end
    false
  end
end
