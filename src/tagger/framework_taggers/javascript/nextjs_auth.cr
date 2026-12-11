require "../../../models/framework_tagger"
require "../../../models/endpoint"
require "../../../miniparsers/js_handler_resolver"
require "../../../miniparsers/js_route_extractor"
require "../../../utils/top_level_split"
require "./js_read_shape"
require "./js_option_gate"

@[Noir::TaggerFor(key: "nextjs_auth", name: "Next.js Auth Tagger", desc: "Identifies Next.js route handlers that reply 401 without a session or shared secret", order: 270)]
class NextjsAuthTagger < FrameworkTagger
  # Next.js has no route-level guard syntax: an API route checks the caller
  # in its own body (`if (!session) return NextResponse.json(.., { status:
  # 401 })`). A 401 reply under a condition on the session, or on a value
  # compared with a `process.env` secret, is that check. A 401 under any
  # other condition (`if (!user)` after a password lookup) is a login
  # failure anonymous callers are meant to reach, so it does not count.
  # 401, or 403 (`{ status: 403 }` for a wrong cron key): both refuse the
  # caller, and SESSION_DENIED decides whether the condition is about them.
  UNAUTHORIZED = /\bstatus(?:Code)?\s*(?::|\()\s*(40[13])\b/
  # A server-side secret: not one the browser is given (`NEXT_PUBLIC_*`,
  # Stripe's `*_PUBLISHABLE_KEY`).
  ENV_SECRET     = /process\.env\.(?!NEXT_PUBLIC_)(?!\w*PUBLISHABLE)\w*(?:KEY|SECRET|TOKEN)\w*/
  SESSION_DENIED = /\bif\s*\(.*(?:!\s*session\b|\bsession\s*(?:\?\.\w+\s*)*(?:===?|!==?)\s*(?:null|undefined)\b|#{ENV_SECRET}\s*!==?|!==?\s*#{ENV_SECRET})/
  # `if (![process.env.CRON_API_KEY, `Bearer ${process.env.CRON_SECRET}`]
  # .includes(apiKey))`: the key is none of the accepted secrets. Read on
  # the line as written, since the template literal holds a secret.
  NEGATED_LIST = /\bif\s*\(.*!\s*\[/
  # `` if (authHeader !== `Bearer ${process.env.CRON_SECRET}`) ``: also read
  # as written, the secret being inside a template literal.
  SECRET_TEMPLATE = /!==?\s*`[^`]*\$\{\s*#{ENV_SECRET}\s*\}[^`]*`|`[^`]*\$\{\s*#{ENV_SECRET}\s*\}[^`]*`\s*!==?/
  # `export const GET = defaultResponderForAppDir(handler)`: group 1 the
  # handler the wrapper is handed.
  WRAPPED_HANDLER = /\b(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s*=\s*[A-Za-z_$][\w$]*\s*\(\s*([A-Za-z_$][\w$]*)\s*\)/
  SECRET_LIST     = /!\s*\[([^\]]*)\]\s*\.\s*includes\s*\(/
  # A statement of the handler that starts with a call:
  # `const user = await authMiddleware();`, `validateRequest(request);`,
  # `return await handler(request);`. Group 1 is the callee.
  HELPER_STATEMENT = /^\s*(?:return\s+|(?:const|let|var)\s+[^=]+=\s*)?(?:await\s+)?([A-Za-z_$][\w$]*)\s*\(/
  CONTROL_WORDS    = Set{"if", "for", "while", "switch", "catch", "function"}
  # `const denied = await checkAuth(); if (denied) return denied;`
  RESULT_NAME = /^\s*(?:const|let|var)\s+([A-Za-z_$][\w$]*)\s*=/
  # `const { auth, error } = await parseRequest(request);`
  DESTRUCTURED_RESULT = /^\s*(?:const|let|var)\s+\{([^}]*)\}\s*=/
  # How many helper hops to follow (`GET` → `handler` → `checkCronKey`).
  MAX_HELPER_DEPTH = 2
  # A pages-router handler serves every verb from one body; a 401 after a
  # branch on `req.method` that answers some verbs guards only the others.
  # A branch that just refuses other verbs with 405 leaves one verb, and one
  # that answers nothing (`else if (isGet) { query = … }`) splits no verbs.
  VERB_READ = /\breq(?:uest)?\.method\b/
  # `const method = req.method`, `const isGet = request.method === 'GET'`,
  # `const { method } = req`: names the verb is read into.
  METHOD_ALIAS  = /\b(?:const|let|var)\s+(?:([A-Za-z_$][\w$]*)\s*=\s*req(?:uest)?\.method\b|\{[^}]*\bmethod\b[^}]*\}\s*=\s*req(?:uest)?\s*;?\s*\z)/
  BRANCH_HEAD   = /\b(?:if|switch)\s*\(/
  BRANCH_ANSWER = /\breturn\b|\bres\s*\.\s*(?:status|json|send|end|redirect)\b/
  # How far above the 401 its `if` may sit (a Prettier-wrapped reply).
  CONDITION_LOOKBACK = 6
  # `} else if (…) {`, `else {`: a sibling branch of the `if` above it.
  ELSE_BRANCH = /\A\}?\s*else\b/
  # `export const GET = withSession(async ...)`. The wrapper is the guard.
  VERB_WRAPPER = /\b(?:GET|POST|PUT|PATCH|DELETE|HEAD|OPTIONS)\s*=\s*([A-Za-z_$][\w$]*)\s*\(/
  # The pages router serves the default export: `export default
  # withAuth(handler)` wraps the handler declared above it.
  DEFAULT_EXPORT_WRAPPER = /\A\s*export\s+default\s+([A-Za-z_$][\w$]*)\s*\(/
  PAGES_API_PATH         = %r{(?:\A|/)pages/api/}
  # `return withMiddleware(`: group 1 the callee a wrapper returns.
  RETURNED_CALL = /^\s*return\s+(?:await\s+)?([A-Za-z_$][\w$]*)\s*\(/
  # `throw new DubApiError({ code: "unauthorized" })`: the word lives in a
  # string, so this is matched on text that still has strings. The `{` sits
  # between `throw` and the word, and the object may wrap a line or two.
  THROWN_UNAUTHORIZED = /\bthrow\b[\s\S]{0,240}unauthori[sz]ed/i
  # `"Unauthorized"`, `"unauthorized:chat"` in a string, or `new
  # UnauthorizedError(`: not a substring of a name (`showUnauthorizedBanner`).
  UNAUTHORIZED_TOKEN = /["'`][^"'`\n]*\bunauthori[sz]ed\b[^"'`\n]*["'`]|\bnew\s+[\w$]*Unauthori[sz]ed[\w$]*\s*\(/i
  REFUSAL_KEYWORD    = /\b(throw|return)\b/
  IF_OPEN            = /\bif\s*\(/

  # A refusal found in a body: the `if` it sits under, the status, whether
  # it throws (stopping its caller too) or returns a response (which its
  # caller must hand on), the `if`s still open around it, and the name the
  # refusal is stored in (`error = () => unauthorized()`: `error`).
  record Refusal, condition : String, status : String, throws : Bool, enclosing : Array(String), carrier : String?

  # How a helper's definition refuses: `gates` say which calls it refuses
  # (`Noir::JSOptionGate`), `path`/`line` locate the definition.
  record HelperDef, how : String, throws : Bool, gates : Array(Noir::JSOptionGate::Gate), path : String, line : Int32, carrier : String?, note : String?

  # A helper call that refuses the handler's anonymous callers. `note` says
  # what can still open it (an option the call passes, a deployment switch).
  record HelperHit, name : String, how : String, throws : Bool, path : String, line : Int32, note : String?

  # `return unauthorized()`, `throw unauthorized()`, `error = () =>
  # forbidden()`: a call whose own definition replies 401/403 is that reply.
  # Group 1 the callee.
  REPLY_CALL = /(?:\breturn\s+|\bthrow\s+|=>\s*)(?:await\s+)?([A-Za-z_$][\w$]*)\s*\(/
  # `error = () => unauthorized();`: group 1 the name a refusal is stored in.
  CARRIER = /\A\s*(?:(?:let|const|var)\s+)?([A-Za-z_$][\w$]*)\s*=(?![=>])/
  # `if (!auth)`: group 1 the value whose absence is refused.
  NEGATED_VALUE = /\bif\s*\(\s*!\s*([A-Za-z_$][\w$]*)(?:\s*\??\.\s*[A-Za-z_$][\w$]*)*\s*\)/
  # `if (typeof token === "string")`: a check that answers an error message
  # in place of the token (linkwarden's `verifyToken`) is refused the same
  # way. Only `"string"`: `typeof null` is `"object"`, so other type tests
  # let a check that answers null through. Matched on `typed_code`.
  TYPEOF_DENIED = /\bif\s*\(\s*typeof\s+([A-Za-z_$][\w$]*)\s*===?\s*"string"\s*\)/
  # `auth = await checkAuth(request)`, `const session = await getSession()`:
  # group 1 the value, group 2 the callee. Whether the callee checks the
  # caller is judged by its definition (`caller_check_callee?`).
  CALLER_CHECK = /\b([A-Za-z_$][\w$]*)\s*=\s*(?:await\s+)?([\w$.]*(?:[Aa]uth|[Ss]ession)\w*)\s*\(\s*(?:\{\s*)?(?:\)|req(?:uest)?\b|headers\(\)|cookies\(\))/
  # `const token = await verifyToken({ req })`, `getBearerToken(request)`: a
  # token read off the request object itself. A token taken from a field
  # (`findResetToken(req.body.token)`) is one being redeemed, not the caller's.
  TOKEN_CHECK = /\b([A-Za-z_$][\w$]*)\s*=\s*(?:await\s+)?([\w$.]*Token\w*)\s*\(\s*(?:\{\s*)?req(?:uest)?\s*[,})]/
  # Token callees that mint or redeem one rather than check the caller's.
  TOKEN_MINT = /(?:\A|\.)(?:generate|create|issue|sign|consume|find|reset|new|make|send|revoke)[A-Z]/
  # A read of the submitted body. With a password in it, the helper is a login.
  BODY_READ  = /\.\s*(?:json|formData|text)\s*\(|\breq(?:uest)?\s*\.\s*body\b/
  CREDENTIAL = /password|credential/i
  # Starting a session (`cookies().set(...)`, a `Set-Cookie` header) is a login too.
  COOKIE_WRITE = /\bcookies\s*\(\s*\)\s*\.\s*set\s*\(|\.\s*cookies\s*\.\s*set\s*\(|set-cookie/i

  # `if (process.env.CLOUD_MODE) {` / `if (process.env.X !== '1') return notFound();`:
  # a deployment switch. One that refuses everyone may come before the
  # check; any other runs for a caller the check would refuse, when set.
  ENV_GATE            = /\Aif\s*\(\s*!?\s*process\.env\.\w+(?:\s*[!=]==?\s*['"`][^'"`]*['"`])?\s*\)\s*(?:\{\z|return\b)/
  ENV_REFUSAL         = /\b(?:return|throw)\b[\s\S]*(?:\bstatus(?:Code)?\s*(?::|\()\s*4\d\d\b|\b(?:notFound|forbidden|unauthorized|badRequest|methodNotAllowed)\s*\()/
  SCHEMA_FACTORY_CALL = /\A\s*(?:const|let|var)\s+[A-Za-z_$][\w$]*\s*=\s*([A-Za-z_$][\w$]*)\s*\(/
  SCHEMA_RETURN       = /\breturn\s+(?:z|yup|Joi)\b/
  OPTION_NOTE         = "an option can make it public"
  SETTING_NOTE        = "a setting can open it"

  def self.target_techs : Array(String)
    ["js_nextjs"]
  end

  private def check_endpoint(endpoint : Endpoint)
    # A page renders a component, and a config rewrite or redirect points
    # at its rule: neither is a handler body that replies 401.
    return if endpoint.kind.in?("page", "rewrite", "redirect")
    target = endpoint.handler || endpoint.details.code_paths.first?
    return unless target && (path = target.path) && (line = target.line)
    return unless (lines = read_file_lines(path)) && line >= 1 && line <= lines.size

    code = function_body(lines, line - 1)
    raw = lines[line - 1, code.size]
    if refusal = session_refusal(code, raw, UNAUTHORIZED, path)
      endpoint.add_tag(Tag.new("auth", "Protected by Next.js handler check `#{refusal.condition}` (replies #{refusal.status})", "nextjs_auth"))
      return
    end
    # A server action has no response to put a status on: it throws, or
    # returns an error type that maps its code to one.
    if denial = handler_denial(code, raw)
      endpoint.add_tag(Tag.new("auth", "Protected by Next.js handler check `#{denial[0]}` (#{denial[1]} unauthorized)", "nextjs_auth"))
      return
    end
    if found = helper_refusal(code, raw, path, 0)
      # Located at the helper's definition, so `noir reach` on its file finds the route.
      how = found.note ? "#{found.how}; #{found.note}" : found.how
      endpoint.add_tag(Tag.new("auth", "Protected by Next.js helper `#{found.name}()` (#{how})", "nextjs_auth", found.path, found.line))
      return
    end

    wrapper = code_only(lines[line - 1]).match(VERB_WRAPPER).try(&.[1])
    if wrapper.nil? && path.matches?(PAGES_API_PATH)
      wrapper = lines.each.compact_map { |text| code_only(text).match(DEFAULT_EXPORT_WRAPPER).try(&.[1]) }.first?
    end
    if wrapper && (detail = wrapper_refusal(path, wrapper))
      endpoint.add_tag(Tag.new("auth", "Protected by Next.js #{wrapper} wrapper (#{detail})", "nextjs_auth"))
      return
    end

    # The handler the wrapper is handed, defined elsewhere (calcom's
    # `import { GET as handler } from "@calcom/features/tasker/api/cron"`).
    if (inner = code_only(lines[line - 1]).match(WRAPPED_HANDLER).try(&.[1])) && (found = wrapped_refusal(path, inner))
      endpoint.add_tag(Tag.new("auth", "Protected by Next.js handler `#{inner}` (#{found})", "nextjs_auth"))
    end
  end

  # How the handler `name`, as named in `path`, refuses an anonymous caller.
  private def wrapped_refusal(path : String, name : String) : String?
    content = read_file(path) || return
    handler = Noir::JSHandlerResolver.resolve(name, content, path) || return
    def_path = handler.path || return
    def_line = handler.line || return
    lines = read_file_lines(def_path) || return
    return unless def_line <= lines.size
    body = function_body(lines, def_line - 1)
    if refusal = session_refusal(body, lines[def_line - 1, body.size], UNAUTHORIZED, def_path)
      "replies #{refusal.status}"
    elsif found = helper_refusal(body, lines[def_line - 1, body.size], def_path, 0)
      "through `#{found.name}()`, #{found.how}"
    end
  end

  # The session denial sitting above a `mark` hit, or nil. `raw` is `code`
  # as written, line for line. The condition is found before a reply
  # helper's definition is looked up, so only a reply under one costs a
  # lookup.
  private def session_refusal(code : Array(String), raw : Array(String), mark : Regex, path : String? = nil) : Refusal?
    verb = verb_matcher(code)
    callers = caller_assignments(code, path)
    heads = nil.as(Array(Int32?)?)
    code.each_with_index do |text, i|
      break if method_branch?(code, i, verb)
      hit = text.match(mark).try { |m| m[1]? || "401" }
      next unless hit || text.matches?(REPLY_CALL)
      i.downto({i - CONDITION_LOOKBACK, 0}.max) do |j|
        stripped = code[j].strip
        # A block closed between the `if` and the refusal is not the refusal's.
        break if j < i && stripped == "}"
        if refusal_condition?(code, raw, j, callers)
          # `if (!auth) { log(); }` / `if (!auth) skip();`: closed on its own line.
          break if j < i && (stripped.ends_with?(';') || (stripped.ends_with?('}') && stripped.count('{') <= stripped.count('}')))
          status = hit || reply_helper_status(text, path)
          break unless status
          return refusal_at(code, raw, j, i, status)
        end
        # Nor is an `else` branch of one above it.
        break if j < i && stripped.matches?(ELSE_BRANCH)
      end
      # Past the lookback, a multi-line log call ahead of the reply: the
      # block the reply sits in must open on the condition.
      head = (heads ||= block_heads(code))[i] || next
      next unless head < i - CONDITION_LOOKBACK && refusal_condition?(code, raw, head, callers)
      status = hit || reply_helper_status(text, path) || next
      return refusal_at(code, raw, head, i, status)
    end
    nil
  end

  # The refusal at line `i` under the condition at line `j`.
  private def refusal_at(code : Array(String), raw : Array(String), j : Int32, i : Int32, status : String) : Refusal
    throws = code[j..i].any?(&.matches?(/\bthrow\b/))
    carrier = code[(j + 1)..i].compact_map(&.match(CARRIER).try(&.[1])).first?
    condition = code[j].includes?("typeof") ? typed_code(raw[j]? || code[j]) : code[j]
    Refusal.new(condition.strip.rchop('{').strip, status, throws, enclosing_conditions(code, j), carrier)
  end

  # For each line, the line opening the innermost block still open where it starts.
  private def block_heads(code : Array(String)) : Array(Int32?)
    open = [] of Int32
    code.map_with_index do |text, j|
      head = open.last?
      text.each_char do |char|
        if char == '{'
          open << j
        elsif char == '}'
          open.pop?
        end
      end
      head
    end
  end

  private def refusal_condition?(code : Array(String), raw : Array(String), j : Int32, callers : Hash(String, Int32)) : Bool
    text = code[j]
    return true if text.matches?(SESSION_DENIED) || secret_list_denied?(text, raw[j]? || "")
    return true if text.matches?(/\bif\s*\(/) && (raw[j]? || "").matches?(SECRET_TEMPLATE)
    # `if (!auth)` where `auth` was set, above it, from a check of the request.
    typeof_hit = text.includes?("typeof") ? typed_code(raw[j]? || "").match(TYPEOF_DENIED) : nil
    name = (text.match(NEGATED_VALUE) || typeof_hit).try(&.[1]) || return false
    (at = callers[name]?) ? at < j : false
  end

  # The values set from a check of the caller, each at the first line it is set.
  private def caller_assignments(code : Array(String), path : String?) : Hash(String, Int32)
    found = {} of String => Int32
    code.each_with_index do |text, i|
      next unless text.includes?('=')
      m = text.match(CALLER_CHECK) || text.match(TOKEN_CHECK).try { |t| t unless t[2].matches?(TOKEN_MINT) }
      found[m[1]] ||= i if m && caller_check_callee?(m[2], path)
    end
    found
  end

  # `line` as code, like `code_only`, but keeping a `"string"` literal so a
  # `typeof` test still names its type. A literal holding one (a template
  # quoting `typeof x === "string"`) is emptied whole.
  private def typed_code(line : String) : String
    Noir::CComments.strip(line, quotes: %("'`)).gsub(STRING_LITERAL) { |lit| lit[1...-1] == "string" ? %("string") : %("") }
  end

  @caller_checks = Hash(Tuple(String, String), Bool).new

  # Whether `callee`, named like a caller check, is one: its definition is
  # not a login, reading a password from the body (`authenticateUser(request)`)
  # or starting a session (`createSession(request)`). What a check reads
  # varies (polar's reads a header its middleware sets), so it is not
  # required to name a cookie or token. A callee defined outside the scan
  # (`getServerSession`, `auth.api.getSession`) is a library's.
  private def caller_check_callee?(callee : String, path : String?) : Bool
    return true if path.nil? || callee.includes?('.')
    key = {path, callee}
    return @caller_checks[key] if @caller_checks.has_key?(key)
    @caller_checks[key] = true
    content = read_file(path) || return true
    handler = Noir::JSHandlerResolver.resolve(callee, content, path) || return true
    def_path = handler.path || return true
    def_line = handler.line || return true
    lines = read_file_lines(def_path) || return true
    return true unless def_line <= lines.size
    body = lines[def_line - 1, function_body(lines, def_line - 1).size].join('\n')
    @caller_checks[key] = !((body.matches?(BODY_READ) && body.matches?(CREDENTIAL)) || body.matches?(COOKIE_WRITE))
  end

  # The `if` lines still open at line `j`.
  private def enclosing_conditions(code : Array(String), j : Int32) : Array(String)
    open = [] of {String, Int32}
    depth = 0
    code[0...j].each do |text|
      opens = text.count('{')
      closes = text.count('}')
      open << {text, depth} if opens > closes && text.matches?(/\bif\s*\(/)
      depth += opens - closes
      open.reject! { |entry| entry[1] >= depth }
    end
    open.map(&.[0])
  end

  # What reads the verb in `code`: `req.method`, and the names it is read into.
  private def verb_matcher(code : Array(String)) : Regex
    aliases = code.compact_map { |text| text.match(METHOD_ALIAS).try { |m| m[1]? || "method" } }.uniq!
    return VERB_READ if aliases.empty?
    Regex.new("#{VERB_READ.source}|\\b(?:#{aliases.map { |name| Regex.escape(name) }.join('|')})\\b")
  end

  # An `if`/`switch` at line `i` that branches on the verb and answers some
  # verbs in its block (not with a 405).
  private def method_branch?(code : Array(String), i : Int32, verb : Regex) : Bool
    at = code[i].index(BRANCH_HEAD) || return false
    return false unless code[i, 4].join(' ').matches?(verb)
    block = branch_block(code, i, at)
    condition = block[0, block.index('{') || block.size]
    condition.matches?(verb) && !block.includes?("405") && block.matches?(BRANCH_ANSWER)
  end

  # The text of the statement starting at column `at` of line `i`: to the
  # brace closing the block it opens, or to its `;` when it opens none.
  private def branch_block(code : Array(String), i : Int32, at : Int32) : String
    String.build do |io|
      depth = 0
      opened = false
      code[i, 400].each_with_index do |line, k|
        segment = k == 0 ? line[at..] : line
        io << segment << '\n'
        segment.each_char do |char|
          if char == '{'
            depth += 1
            opened = true
          elsif char == '}'
            depth -= 1
          end
        end
        break if opened ? depth <= 0 : segment.rstrip.ends_with?(';')
      end
    end
  end

  @reply_helpers = Hash(Tuple(String, String), String?).new

  # The status a reply helper called on `text` answers (`return
  # unauthorized()` over `return Response.json(.., { status: 401 })`).
  private def reply_helper_status(text : String, path : String?) : String?
    return unless path && (name = text.match(REPLY_CALL).try(&.[1]))
    key = {path, name}
    return @reply_helpers[key] if @reply_helpers.has_key?(key)
    @reply_helpers[key] = nil
    content = read_file(path) || return
    handler = Noir::JSHandlerResolver.resolve(name, content, path) || return
    def_path = handler.path || return
    def_line = handler.line || return
    lines = read_file_lines(def_path) || return
    return unless def_line <= lines.size
    # A helper that answers whatever it is handed (`json(data, status)`)
    # names no status of its own.
    @reply_helpers[key] = function_body(lines, def_line - 1).join('\n').match(UNAUTHORIZED).try(&.[1])
  end

  # `![a, b].includes(x)` where every element is a server-side secret: a
  # public literal in the list (`"free"`) makes it a value check, not a key
  # check.
  private def secret_list_denied?(code : String, raw : String) : Bool
    return false unless code.matches?(NEGATED_LIST)
    list = raw.match(SECRET_LIST) || return false
    elements = Noir::TopLevelSplit.split(list[1], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS).map(&.strip).reject(&.empty?)
    !elements.empty? && elements.all?(&.matches?(ENV_SECRET))
  end

  # A function the handler calls first thing whose body refuses a caller
  # without a session or secret: `const user = await authMiddleware();`
  # over `if (!session?.user?.id) throw new HttpError({ statusCode: 401 })`.
  # Only the handler's leading statements count: once it has done anything
  # but read (a write, a branch), that already ran for a refused caller. A
  # helper that returns its refusal guards only when the handler hands the
  # result on (`return await f()`, `if (error) return error()`); one that
  # throws stops the handler wherever its result goes.
  private def helper_refusal(code : Array(String), raw : Array(String), path : String, depth : Int32) : HelperHit?
    return if depth >= MAX_HELPER_DEPTH
    content = read_file(path) || return
    verb = verb_matcher(code)
    notes = [] of String
    level = 0
    code.each_with_index do |text, i|
      # As in `session_refusal`: past a verb branch the call guards only some verbs.
      break if method_branch?(code, i, verb)
      statement = text.strip
      if i > 0 && level == 1 && !statement.empty? && !statement.matches?(/\A[)}\]]/)
        m = text.match(HELPER_STATEMENT)
        if m && !CONTROL_WORDS.includes?(m[1]) && (found = helper_definition_refusal(m[1], content, path, depth))
          args, last = call_args(code, i, m.end(0) - 1)
          # `parseRequest(request, null, { skipAuth: true })` turns it off.
          outcome = Noir::JSOptionGate.outcome(found.gates, args, ->(name : String) { const_value(code, i, name) })
          if outcome != :skipped && (found.throws || propagated?(code, i, last, found.carrier))
            notes << OPTION_NOTE if outcome == :unknown
            found.note.try { |note| notes << note }
            return HelperHit.new(m[1], found.how, found.throws, found.path, found.line, notes.empty? ? nil : notes.uniq.join("; "))
          end
        end
        if statement.matches?(ENV_GATE)
          notes << SETTING_NOTE unless env_refusal?(branch_block(code, i, text.index("if") || 0))
        elsif !lead_read?(Noir::CComments.strip(raw[i]? || text, quotes: %("'`)), content, path)
          # Judged as written: `code` has its template literals blanked, and
          # `` sql`DELETE …` `` is a call.
          break
        end
      end
      level += text.count('{') - text.count('}')
    end
    nil
  end

  # A deployment switch's block that only refuses (`return notFound()`).
  private def env_refusal?(block : String) : Bool
    body = block.sub(/\A[^)]*\)/, "")
    body.matches?(ENV_REFUSAL) && !body.includes?("await")
  end

  # The arguments of the call whose `(` is at column `open` of line `i`, and
  # the line the call ends on.
  private def call_args(code : Array(String), i : Int32, open : Int32) : Tuple(Array(String), Int32)
    joined = code[i, 20].join('\n')
    close = Noir::JSRouteExtractor.find_matching_paren(joined, open) || return {[] of String, i}
    args = Noir::TopLevelSplit.split(joined[(open + 1)...close], ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
    {args.reject(&.strip.empty?), i + joined[0...close].count('\n')}
  end

  # The initializer of `const name = …` above line `i`.
  private def const_value(code : Array(String), i : Int32, name : String) : String?
    code[0...i].join('\n').match(/\bconst\s+#{Regex.escape(name)}\s*(?::[^=]+)?=\s*([^;]*)/).try(&.[1])
  end

  # A leading statement that only reads or logs (`Noir::JSReadShape`):
  # anything else before the check runs for a caller it would refuse.
  private def lead_read?(text : String, content : String, path : String) : Bool
    return true if Noir::JSReadShape.read_only?(text)
    # `const schema = withDateRange({`: a project helper that only builds a
    # validator.
    factory = text.match(SCHEMA_FACTORY_CALL).try(&.[1]) || return false
    schema_factory?(factory, content, path)
  end

  @schema_factories = Hash(Tuple(String, String), Bool).new

  private def schema_factory?(name : String, content : String, path : String) : Bool
    key = {path, name}
    return @schema_factories[key] if @schema_factories.has_key?(key)
    @schema_factories[key] = false
    handler = Noir::JSHandlerResolver.resolve(name, content, path) || return false
    def_path = handler.path || return false
    def_line = handler.line || return false
    lines = read_file_lines(def_path) || return false
    return false unless def_line <= lines.size
    body = function_body(lines, def_line - 1).join('\n')
    @schema_factories[key] = body.matches?(SCHEMA_RETURN) && !body.includes?("await")
  end

  # Whether the handler hands on what the call at line `i` (ending at line
  # `last`) returns. A destructured result must hand on the name the helper
  # stores its refusal in: `return error()` after `if (error)`, not a
  # validation `error` when the 401 travels in `authError`.
  private def propagated?(code : Array(String), i : Int32, last : Int32, carrier : String?) : Bool
    return true if code[i].matches?(/^\s*return\b/)
    rest = code[(last + 1)..].reject(&.strip.empty?)
    following = rest.first? || return false
    # `if (error) {` with `return error();` on the next line.
    following = "#{following} #{rest[1]? || ""}" if following.rstrip.ends_with?('{')
    if m = code[i].match(RESULT_NAME)
      escaped = Regex.escape(m[1])
      return following.matches?(/^\s*if\s*\(\s*!?\s*\(?\s*#{escaped}\b[^)]*\)+\s*\{?\s*return\b/)
    end
    m = code[i].match(DESTRUCTURED_RESULT) || return false
    m[1].split(',').any? do |entry|
      key = entry.split(':').first.strip.lchop("...").split('=').first.strip
      local = entry.split(':').last.split('=').first.strip
      next false if local.empty? || (carrier && key != carrier)
      escaped = Regex.escape(local)
      following.matches?(/^\s*if\s*\(\s*!?\s*\(?\s*#{escaped}\b[^)]*\)+\s*\{?\s*return\s+(?:await\s+)?#{escaped}\b/)
    end
  end

  @helper_refusals = Hash(Tuple(String, String, Int32), HelperDef?).new

  # How the function `name`, as called in `path`, refuses ("replies 401",
  # "throws unauthorized", or through a helper of its own). Nil when it does
  # not, or its definition is not in the scan. Keyed by hop: a deeper hop
  # has less depth left to look.
  private def helper_definition_refusal(name : String, content : String, path : String, depth : Int32) : HelperDef?
    key = {path, name, depth}
    return @helper_refusals[key] if @helper_refusals.has_key?(key)
    @helper_refusals[key] = nil # a helper that reaches itself
    handler = Noir::JSHandlerResolver.resolve(name, content, path) || return
    def_path = handler.path || return
    def_line = handler.line || return
    lines = read_file_lines(def_path) || return
    return unless def_line <= lines.size
    body = function_body(lines, def_line - 1)
    raw = lines[def_line - 1, body.size]
    none = [] of Noir::JSOptionGate::Gate
    @helper_refusals[key] = if refusal = session_refusal(body, raw, UNAUTHORIZED, def_path)
                              gates = Noir::JSOptionGate.gates(refusal.enclosing, Noir::JSOptionGate.params(parameter_list(body)))
                              HelperDef.new("replies #{refusal.status}", refusal.throws, gates, def_path, def_line, refusal.carrier, nil)
                            elsif thrown_unauthorized?(raw, body)
                              HelperDef.new("throws unauthorized", true, none, def_path, def_line, nil, nil)
                            elsif found = helper_refusal(body, raw, def_path, depth + 1)
                              HelperDef.new("through `#{found.name}()`, #{found.how}", found.throws, none, def_path, def_line, nil, found.note)
                            end
  end

  # The text between a definition's parameter parentheses.
  private def parameter_list(body : Array(String)) : String
    joined = body.first(20).join('\n')
    open = joined.index('(') || return ""
    close = Noir::JSRouteExtractor.find_matching_paren(joined, open) || return ""
    joined[(open + 1)...close]
  end

  # How the wrapper's body refuses: it replies 401 under a missing session,
  # throws an error whose code or name says unauthorized, or hands a
  # function that refuses to the runner it returns (`withMiddleware(handler,
  # authMiddleware)`). Nil when it does not refuse (`withPassthrough`).
  private def wrapper_refusal(path : String, name : String) : String?
    content = read_file(path) || return
    handler = Noir::JSHandlerResolver.resolve(name, content, path) || return
    def_path = handler.path || return
    def_line = handler.line || return
    source = read_file(def_path) || return
    stripped = Noir::JSRouteExtractor.strip_js_comments(source)
    # TypeScript overloads: the body is the last declaration's. Named as
    # declared, not as imported (`import { withLogging as withAuth }`).
    if declared = stripped.lines[def_line - 1]?.try(&.match(/\bfunction\s*\*?\s*([A-Za-z_$][\w$]*)/).try(&.[1]))
      decls = stripped.scan(/^[ \t]*(?:export\s+)?(?:async\s+)?function\s*\*?\s*#{Regex.escape(declared)}\s*[(<]/m)
      def_line = stripped[0, decls.last.begin(0)].count('\n') + 1 if decls.size > 1
    end
    raw = Noir::JSRouteExtractor.definition_body(stripped, def_line).lines
    code = raw.map { |line| code_only(line) }
    return "replies 401" if session_refusal(code, raw, UNAUTHORIZED, def_path)
    return "throws unauthorized" if thrown_unauthorized?(raw, code)
    runner_refusal(code, source, def_path)
  end

  # `return withMiddleware(handler, authMiddleware)`: every call the wrapper
  # returns hands a refusing function to a runner that hands the refusal
  # on. An early `return withMiddleware(handler)` (under `if
  # (options.public)`) opens the route, so then none counts.
  private def runner_refusal(code : Array(String), source : String, def_path : String) : String?
    found_desc = nil
    code.each_with_index do |text, i|
      m = text.match(RETURNED_CALL) || next
      args, _ = call_args(code, i, m.end(0) - 1)
      hit = args.each_with_index.compact_map do |arg, k|
        name = arg.strip
        next unless name.matches?(/\A[A-Za-z_$][\w$]*\z/)
        found = helper_definition_refusal(name, source, def_path, 0) || next
        "runs `#{name}()`, #{found.how}" if runner_propagates?(m[1], k, source, def_path, found)
      end.first?
      return unless hit
      found_desc ||= hit
    end
    found_desc
  end

  # Whether `runner`, as named in `path`, hands on what the function in its
  # parameter `index` returns (`if (result instanceof Response) return
  # result`), or that function throws, which stops the runner too.
  private def runner_propagates?(runner : String, index : Int32, source : String, path : String, found : HelperDef) : Bool
    return true if found.throws
    handler = Noir::JSHandlerResolver.resolve(runner, source, path) || return false
    def_path = handler.path || return false
    def_line = handler.line || return false
    lines = read_file_lines(def_path) || return false
    return false unless def_line <= lines.size
    body = function_body(lines, def_line - 1)
    params = Noir::TopLevelSplit.split(parameter_list(body), ',', Noir::TopLevelSplit::Rules::JS_POSITIONAL_ARGS)
    param = params[index]?.try(&.strip.match(/\A(?:\.\.\.)?([A-Za-z_$][\w$]*)/).try(&.[1])) || return false
    body.each_with_index do |text, i|
      m = text.match(HELPER_STATEMENT) || next
      next unless m[1] == param
      return true if text.matches?(/^\s*return\b/)
      result = text.match(RESULT_NAME).try(&.[1]) || next
      rest = body[(i + 1)..].reject(&.strip.empty?)
      check = rest.first? || next
      next unless check.matches?(/^\s*if\s*\(.*\b#{Regex.escape(result)}\b/)
      block = check.rstrip.ends_with?('{') ? [check] + rest[1..].take_while { |line| !line.strip.starts_with?('}') } : [check]
      return true if block.join(' ').matches?(/\breturn\s+(?:await\s+)?#{Regex.escape(result)}\b/)
    end
    false
  end

  # A throw that says unauthorized (in `raw`, strings kept) under a session
  # denial (in `code`).
  private def thrown_unauthorized?(raw : Array(String), code : Array(String)) : Bool
    raw.each_with_index do |_, i|
      next unless raw[i, 4].join('\n').matches?(THROWN_UNAUTHORIZED)
      i.downto({i - CONDITION_LOOKBACK, 0}.max) do |j|
        stripped = code[j].strip
        break if j < i && stripped == "}"
        return true if code[j].matches?(SESSION_DENIED) || secret_list_denied?(code[j], raw[j])
        break if j < i && stripped.matches?(ELSE_BRANCH)
      end
    end
    false
  end

  # The handler's own `if (!session) { throw new Error("Unauthorized") }`
  # (or `return new AppError("unauthorized:chat").toResponse()`): the
  # condition and "throws" or "returns". The throw or return must sit in the
  # body the `if` opens, and say unauthorized in a string or an error type
  # within its own statement.
  private def handler_denial(code : Array(String), raw : Array(String)) : {String, String}?
    verb = verb_matcher(code)
    text = raw.join('\n')
    masked = Noir::JSLiteralScanner.blank_literals(text)
    bytes = masked.to_slice
    line_start = 0
    code.each_with_index do |line, j|
      from = line_start
      line_start += (raw[j]? || "").bytesize + 1
      # As in `session_refusal`: past a verb branch the check guards only some verbs.
      break if method_branch?(code, j, verb)
      next unless line.matches?(SESSION_DENIED) || secret_list_denied?(line, raw[j]? || "")
      row = masked.byte_slice(from, Math.min((raw[j]? || "").bytesize, masked.bytesize - from))
      head = row.match(IF_OPEN) || next
      open = from + (row.char_index_to_byte_index(head.end(0) - 1) || next)
      close = Noir::JSLiteralScanner.find_matching_paren_at_byte(masked, open) || next
      start = close + 1
      while start < bytes.size && bytes[start].unsafe_chr.ascii_whitespace?
        start += 1
      end
      next if start >= bytes.size
      body_from, body_to = if bytes[start] == '{'.ord
                             {start + 1, Noir::JSLiteralScanner.find_matching_brace_at_byte(masked, start) || next}
                           else
                             {start, statement_end(bytes, start, bytes.size)}
                           end
      body = masked.byte_slice(body_from, body_to - body_from)
      body.scan(REFUSAL_KEYWORD) do |m|
        at = body_from + (body.char_index_to_byte_index(m.begin(0)) || next)
        statement = text.byte_slice(at, statement_end(bytes, at, body_to) - at)
        next unless statement.matches?(UNAUTHORIZED_TOKEN)
        return {line.strip.rchop('{').strip, m[1] == "throw" ? "throws" : "returns"}
      end
    end
  end

  # The byte offset where the statement starting at `from` ends: its `;`, or
  # the end of its line once every bracket it opened is closed, or `limit`.
  private def statement_end(bytes : Bytes, from : Int32, limit : Int32) : Int32
    depth = 0
    (from...limit).each do |i|
      case bytes[i]
      when '('.ord, '['.ord, '{'.ord then depth += 1
      when ')'.ord, ']'.ord, '}'.ord
        depth -= 1
        return i if depth < 0
      when ';'.ord  then return i if depth == 0
      when '\n'.ord then return i if depth == 0
      end
    end
    limit
  end

  # The comment-stripped lines from `start` to the brace that closes the
  # first one opened from there, or to the first `;` when a statement (an
  # `import` at a line-1 fallback) ends before any brace opens.
  private def function_body(lines : Array(String), start : Int32) : Array(String)
    body = [] of String
    depth = 0
    parens = 0
    opened = false
    previous = ' '
    lines[start..].each do |raw|
      body << code_only(raw)
      # Brackets are counted with regex literals blanked too: `/^\(/`
      # opens no parenthesis.
      text = Noir::JSLiteralScanner.blank_literals(raw)
      # Until the body opens, a brace inside the parameter list is a type
      # or a default (`options?: { skipAuth: boolean },` on its own line);
      # one after `=>` or `)` opens a body even inside a wrapper's call
      # (`withSentry(async function handler(req, res) {`).
      text.each_char_with_index do |char, idx|
        case char
        when '(' then parens += 1
        when ')' then parens -= 1 if parens > 0
        when '{'
          arrow = previous == '>' && text[0, idx].rstrip.ends_with?("=>")
          if opened || parens == 0 || arrow || previous == ')'
            depth += 1
            opened = true
          end
        when '}'
          depth -= 1 if opened || parens == 0
        end
        previous = char unless char.whitespace?
      end
      # A `;` inside the parameter list ends a member of its type
      # (`{ id: string; name: string }` across lines), not the statement.
      break if opened ? depth <= 0 : parens == 0 && text.rstrip.ends_with?(';')
    end
    body
  end
end
