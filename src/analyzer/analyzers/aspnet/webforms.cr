require "../../../models/analyzer"
require "../../../minilexers/csharp_lexer"
require "../../../utils/char_offsets"
require "../../../utils/top_level_split"
require "../../../utils/utils.cr"

module Analyzer::Aspnet
  # ASP.NET WebForms attack surface.
  #
  # WebForms is file-path routed: an `.aspx` page's location under the web
  # root *is* its URL. The parameters, however, mostly do not live in the
  # page — they live in its code-behind and, more often, in the `.ascx`
  # user controls the page registers. Across the validation corpus only
  # ~19% of literal request reads sit in page code-behind and 54% sit in
  # user controls, so a page-only scan would miss most of the surface.
  # Control reads are therefore attributed to the pages that register
  # them.
  class WebForms < Analyzer
    analyzer_for "aspnet_webforms"

    # Requestable handlers. `.ascx` (user control) and `.master` (master
    # page) are composed into pages and are blocked by the default IIS
    # handler mapping, so they are sources of params but never routes.
    PAGE_EXTENSIONS = [".aspx", ".ashx", ".asmx"]

    # `Global.asax` marks the application root, and unlike CFML's
    # `Application.cfc` there is at most one per web app (verified across
    # the corpus: 1 for kartris, 1 for DNN at `DNN Platform/Website/`,
    # 0 for the two module-style repos), which makes it a trustworthy
    # anchor rather than a guess.
    GLOBAL_ASAX      = "global.asax"
    WEBROOT_MARKERS  = ["wwwroot/"]
    DIRECTORY_INDEX  = "default.aspx"
    DESIGNER_FILE_RE = /\.designer\.(?:cs|vb)\z/i

    # Directives span multiple physical lines in real projects, so the
    # whole `<%@ ... %>` block is captured rather than the first line.
    PAGE_DIRECTIVE_RE      = /<%@\s*(?:Page|Control|Master|WebHandler|WebService)\b([\s\S]*?)%>/i
    REGISTER_DIRECTIVE_RE  = /<%@\s*Register\b([\s\S]*?)%>/i
    DIRECTIVE_ATTR_RE      = /([\w:.-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')/
    VB_STRING_RE           = /"(?:[^"]|"")*"/
    HTML_COMMENT_RE        = /<!--[\s\S]*?-->/
    INLINE_SERVER_BLOCK_RE = /<%(?!@|--)([\s\S]*?)%>/
    SERVER_SCRIPT_RE       = /<script\b[^>]*\brunat\s*=\s*["']?server["']?[^>]*>([\s\S]*?)<\/script>/i
    ANY_DIRECTIVE_RE       = /<%@[\s\S]*?%>/

    # Collection reads, in both indexer syntaxes. In every pattern below
    # the closing delimiter must follow the literal immediately:
    # `Request("laauth-" & TabModuleId)` builds its key at runtime, and
    # capturing `laauth-` from it would invent 216 bogus params.
    #
    # `QueryString` / `Form` / `ServerVariables` are accepted only through
    # `Request` or a local assigned directly from it. This covers aliases
    # like kartris's `Dim req As HttpRequest = context.Request` without
    # treating arbitrary objects' similarly named members as request input.
    ALIASED_COLLECTION_RE = /\b(\w+)\s*\.\s*(QueryString|Form|ServerVariables)\s*[\(\[]\s*"([^"]*)"\s*[\)\]]/i

    CS_REQUEST_ALIAS_RE       = /\b(?:var|[\w.<>?\[\]]+)\s+(\w+)\s*=\s*(?:[\w.]+\s*\.\s*)*Request\b[ \t]*(?=;|\r?\n|\z)/
    VB_REQUEST_ALIAS_RE       = /\b(?:Dim|Private|Public|Friend)\s+(\w+)(?:\s+As\s+[\w.]+)?\s*=\s*(?:[\w.]+\s*\.\s*)*Request\b[ \t]*(?=;|:|\r?\n|\z)/i
    QUERY_ATTRIBUTE_RE        = /\[\s*(?:System\.Web\.ModelBinding\.)?QueryString(?:Attribute)?\s*\(\s*"([^"]+)"\s*\)\s*\]/
    REQUEST_READ_CANDIDATE_RE = /\b(?:QueryString|Form|ServerVariables|Params|Cookies|Headers)\s*[\(\[]|\bRequest\s*[\(\[]/i

    # `Params` / `Cookies` / `Headers` are ordinary member names — mail
    # messages, HTTP clients and parsers all expose them — so these must
    # be anchored to `Request`. `\bRequest\.` still covers every receiver
    # chain (`this.`, `context.`, `HttpContext.Current.`).
    REQUEST_COLLECTION_RE = /\bRequest\s*\.\s*(QueryString|Form|Params|Cookies|Headers|ServerVariables)\s*[\(\[]\s*"([^"]*)"\s*[\)\]]/i

    BARE_REQUEST_RE = /\bRequest\s*[\(\[]\s*"([^"]*)"\s*[\)\]]/i

    # `[WebMethod]` / `<WebMethod()>` on an `.asmx` service maps to
    # `POST /Service.asmx/MethodName`.
    WEBMETHOD_ATTR_RE = /(?:\[WebMethod[^\]]*\]|<WebMethod[^>]*>)/i
    VB_SIGNATURE_RE   = /\b(?:Public|Friend)\s+(?:(?:Overrides|Shared|Overloads|NotOverridable)\s+)*(?:Function|Sub)\s+(\w+)\s*\(([^)]*)\)/
    CS_SIGNATURE_RE   = /\b(?:public|internal)\s+(?:(?:static|virtual|override|async)\s+)*[\w<>\[\],.\s]+?\s+(\w+)\s*\(([^)]*)\)/
    WEBMETHOD_WINDOW  = 400

    # Evidence that a page can act on a POST.
    #
    # `<form runat="server">` is the decisive one — the framework posts
    # back to the page's own URL — but the tag name has to be matched
    # loosely, because control libraries subclass `HtmlForm`: DNN's own
    # `Default.aspx` carries `<dnn:Form ID="Form" runat="server">`, and an
    # anchored `<form` missed it.
    SERVER_FORM_RE = /<[\w:.]*form\b[^>]*\brunat\s*=\s*["']?server/i

    # A content page's form belongs to its master page. The master is
    # normally resolved and scanned, so `SERVER_FORM_RE` finds it there —
    # but not always: CarrotCake's plugin pages name `~/Site1.Master` from
    # a sibling project the scan base does not contain. Declaring a master
    # is itself the evidence, since a master page without an `HtmlForm` is
    # not a usable master.
    CONTENT_PAGE_RE = /\bMasterPageFile\s*=|<asp:Content\b/i

    # Code-behind evidence, for handlers and for pages whose markup carries
    # no form at all. Reading — or merely enumerating — the form collection
    # is conclusive: DNN's PayPal IPN receiver has no markup beyond its
    # directive and does `foreach (string strName in this.Request.Form)`,
    # which yields no literal parameter name but proves the page is a POST
    # target. `Files` and `InputStream` are only ever populated by one.
    POST_HANDLING_RE = /\bIsPostBack\b|__doPostBack|\bRequest\s*\.\s*(?:Form|Files|InputStream)\b/i

    # WebForms postback plumbing, not user-facing parameters.
    FRAMEWORK_FIELDS = Set{
      "__viewstate", "__viewstategenerator", "__viewstateencrypted",
      "__eventtarget", "__eventargument", "__eventvalidation",
      "__lastfocus", "__previouspage", "__asyncpost",
      "__scrollpositionx", "__scrollpositiony",
    }

    # Class declarations, used only to resolve services whose code lives
    # away from the handler file.
    CLASS_DEFINITION_RE = /(?:^|\s)(?:(?:partial|public|friend|internal|private|protected|static|abstract|sealed|shared|mustinherit|notinheritable)\s+)*class\s+(\w+)/i
    VB_REM_LINE_RE      = /^[ \t]*rem\b[^\r\n]*/im

    SERVICE_EXTENSIONS = [".asmx", ".ashx"]

    @webroots : Array(String)? = nil
    @file_index : Hash(String, String)? = nil
    @class_index : Hash(String, String)? = nil

    def analyze
      pages = PAGE_EXTENSIONS.flat_map { |extension| get_files_by_extension(extension) }
        .uniq!
      return @result if pages.empty?

      # These lookups walk the whole file map; resolve them once up front
      # so worker fibers never race to build them.
      webroots
      file_index
      build_class_index if class_index_needed?(pages)

      parallel_analyze(pages) do |path|
        analyze_page(path)
      end

      @result
    end

    private def analyze_page(path : String)
      url = page_url(path)
      details = Details.new(PathInfo.new(path))
      sources = collect_sources(path)

      if File.extname(path).downcase == ".asmx"
        emit_web_methods(url, sources, details)
        return
      end

      buckets = ParamBuckets.new
      postable = false
      sources.each do |source|
        scan_source(source, buckets)
        postable ||= post_target?(source)
      end

      urls = [url]
      urls << directory_url(url) if File.basename(path).downcase == DIRECTORY_INDEX

      urls.each do |page_url|
        @result << Endpoint.new(page_url, "GET", unique_params(buckets.query_side), details)
      end

      # A WebForms page with a server-side form answers both verbs by
      # construction, and `IsPostBack` proves both paths share one handler
      # rather than distinguishing them. Neither is universal, though:
      # emitting POST for *every* page claimed a verb for pages that
      # cannot act on it — DNN's `KeepAlive.aspx` is four lines of markup
      # with no form, no code-behind read and nothing to post to.
      postable ||= !buckets.body.empty?
      return unless postable

      urls.each do |page_url|
        @result << Endpoint.new(page_url, "POST", unique_params(buckets.body_side), details)
      end
    end

    # Whether this source proves the page it belongs to handles a POST.
    private def post_target?(path : String) : Bool
      content = read_file_content(path)
      code_path = path
      if markup?(path)
        markup = content.gsub(HTML_COMMENT_RE, " ")
        return true if markup.matches?(SERVER_FORM_RE)
        return true if markup.matches?(CONTENT_PAGE_RE)
        code_path = vb_markup?(markup) ? "#{path}.vb" : "#{path}.cs"
        content = markup_server_code(path, markup)
      end

      return false unless content.matches?(POST_HANDLING_RE)

      code = case File.extname(code_path).downcase
             when ".cs"
               Noir::CSharpLexer.new(content).masked_source
             when ".vb"
               strip_comments(code_path, content).gsub(VB_REM_LINE_RE, " ").gsub(VB_STRING_RE, " ")
             else
               content
             end
      code.matches?(POST_HANDLING_RE)
    rescue e
      logger.debug "Error checking post handling in #{path}: #{e}"
      false
    end

    # A page's params come from its own inline code, its code-behind, its
    # master page and every user control it registers (transitively).
    private def collect_sources(path : String) : Array(String)
      sources = [] of String
      visited = Set(String).new
      queue = [path]
      index = 0

      while index < queue.size
        current = queue[index]
        index += 1
        begin
          key = Noir::PathScope.expand(current).downcase
          next unless visited.add?(key)
          next if current.matches?(DESIGNER_FILE_RE)

          sources << current

          if code_behind = code_behind_for(current)
            queue << code_behind
          end

          # Only markup carries directives; code-behind does not.
          next unless markup?(current)

          content = read_file_content(current)
          composed_references(current, content).each { |reference| queue << reference }
        rescue e
          logger.debug "Error resolving sources for #{current}: #{e}"
        end
      end

      sources
    end

    # `Src="~/Controls/Foo.ascx"` on a Register directive, plus the
    # page's `MasterPageFile`.
    private def composed_references(path : String, content : String) : Array(String)
      references = [] of String

      content.scan(REGISTER_DIRECTIVE_RE) do |match|
        source = directive_attributes(match[1])["src"]?
        next if source.nil? || source.empty?

        if resolved = resolve_reference(path, source)
          references << resolved
        end
      end

      content.scan(PAGE_DIRECTIVE_RE) do |match|
        master = directive_attributes(match[1])["masterpagefile"]?
        next if master.nil? || master.empty?

        if resolved = resolve_reference(path, master)
          references << resolved
        end
      end

      references
    end

    # Prefer the directive, fall back to a case-insensitive sibling
    # lookup. Both are advisory: 11% of pages in the corpus name their
    # code-behind with different casing than the file on disk, 2.5% carry
    # no directive at all, and one names a file that does not exist. A
    # page with no resolvable code-behind is still a route.
    private def code_behind_for(path : String) : String?
      return unless markup?(path)

      content = read_file_content(path)
      if match = content.match(PAGE_DIRECTIVE_RE)
        attributes = directive_attributes(match[1])
        reference = attributes["codebehind"]? || attributes["codefile"]?
        if reference && !reference.empty?
          if resolved = resolve_reference(path, reference)
            return resolved
          end
        end
      end

      {".cs", ".vb"}.each do |extension|
        if found = lookup_file("#{Noir::PathScope.expand(path)}#{extension}")
          return found
        end
      end

      # Services often name only the type and keep the implementation in
      # `App_Code/` under an unrelated filename — kartris ships
      # `KartrisQBService.asmx` (`Class="KartrisQBService"`, no
      # CodeBehind) whose code is `App_Code/KartrisQBService.vb`, and
      # `kartrisServices.asmx` whose CodeBehind is `~/App_Code/Services.vb`.
      # Consult the class index only when it was built up front; building
      # it here would race between worker fibers.
      if index = @class_index
        if name = directive_class_name(content)
          return index[name]?
        end
      end

      nil
    rescue
      nil
    end

    private def directive_class_name(content : String) : String?
      match = content.match(PAGE_DIRECTIVE_RE)
      return unless match

      name = directive_attributes(match[1])["class"]?
      return if name.nil? || name.empty?

      # `Class="Ns.Sub.Type"` — the index is keyed on the short name.
      name.split('.').last.downcase
    end

    private def resolve_reference(path : String, reference : String) : String?
      normalized = reference.gsub('\\', '/').strip
      return if normalized.empty?

      candidate =
        if normalized.starts_with?("~/")
          File.join(web_root_for(path), normalized[2..])
        elsif normalized.starts_with?("/")
          File.join(web_root_for(path), normalized[1..])
        else
          File.join(File.dirname(path), normalized)
        end

      lookup_file(Noir::PathScope.expand(candidate))
    end

    private def scan_source(path : String, buckets : ParamBuckets)
      raw = read_file_content(path)
      scan_path = path
      if markup?(path)
        raw = raw.gsub(HTML_COMMENT_RE, " ")
        scan_path = vb_markup?(raw) ? "#{path}.vb" : "#{path}.cs"
        raw = markup_server_code(path, raw)
      end
      return if raw.empty?

      csharp_source = File.extname(scan_path).downcase == ".cs"
      vb_source = File.extname(scan_path).downcase == ".vb"
      content = csharp_source ? raw : strip_comments(scan_path, raw)
      content = content.gsub(VB_REM_LINE_RE, " ") if vb_source
      offsets = Noir::CharOffsets.new(content) if csharp_source || vb_source
      vb_spans = vb_string_spans(content, offsets) if vb_source && offsets
      csharp_lexer = if csharp_source && (content.matches?(REQUEST_READ_CANDIDATE_RE) || content.includes?("QueryString"))
                       Noir::CSharpLexer.new(content)
                     end
      aliases = request_aliases(scan_path, content, csharp_lexer, offsets, vb_spans)

      # WebForms model binding can name a query key on a method
      # parameter without any explicit Request.QueryString access.
      if csharp_source
        content.scan(QUERY_ATTRIBUTE_RE) do |match|
          next unless source_match?(csharp_lexer, offsets, vb_spans, match)
          record_collection_read("querystring", match[1], buckets) unless skip_field?(match[1])
        end
      end

      content.scan(ALIASED_COLLECTION_RE) do |match|
        next unless source_match?(csharp_lexer, offsets, vb_spans, match)
        next unless aliases.includes?(match[1].downcase)
        name = match[3]
        next if skip_field?(name)

        record_collection_read(match[2].downcase, name, buckets)
      end

      content.scan(REQUEST_COLLECTION_RE) do |match|
        next unless source_match?(csharp_lexer, offsets, vb_spans, match)
        name = match[2]
        next if skip_field?(name)

        record_collection_read(match[1].downcase, name, buckets)
      end

      content.scan(BARE_REQUEST_RE) do |match|
        next unless source_match?(csharp_lexer, offsets, vb_spans, match)
        name = match[1]
        next if skip_field?(name)

        record_ambiguous(name, buckets)
      end
    rescue e
      logger.debug "Error scanning #{path}: #{e}"
    end

    private def request_aliases(path : String, content : String, lexer : Noir::CSharpLexer?,
                                offsets : Noir::CharOffsets?, vb_spans : Array(Tuple(Int32, Int32))?) : Set(String)
      aliases = Set{"request"}
      pattern = File.extname(path).downcase == ".vb" ? VB_REQUEST_ALIAS_RE : CS_REQUEST_ALIAS_RE
      content.scan(pattern) do |match|
        next unless source_match?(lexer, offsets, vb_spans, match)
        aliases.add(match[1].downcase)
      end
      aliases
    end

    private def source_match?(lexer : Noir::CSharpLexer?, offsets : Noir::CharOffsets?,
                              vb_spans : Array(Tuple(Int32, Int32))?, match : Regex::MatchData) : Bool
      byte_position = match.byte_begin(0)
      char_position = offsets.try(&.char(byte_position)) || byte_position

      if lexer
        char_offsets = offsets || return false
        span = csharp_span_at(lexer.spans, char_position) || return true
        return false unless span[0] == :string

        literal = char_offsets.slice(span[1], span[2])
        quote = literal.index('"') || return false
        return literal[0...quote].includes?('$')
      end

      return true unless vb_spans

      vb_spans.none? { |(start, finish)| start <= char_position && char_position < finish }
    end

    private def csharp_span_at(spans : Array(Tuple(Symbol, Int32, Int32)), position : Int32) : Tuple(Symbol, Int32, Int32)?
      low = 0
      high = spans.size
      while low < high
        middle = (low + high) // 2
        span = spans[middle]
        if position < span[1]
          high = middle
        elsif position >= span[2]
          low = middle + 1
        else
          return span
        end
      end
      nil
    end

    private def vb_string_spans(content : String, offsets : Noir::CharOffsets) : Array(Tuple(Int32, Int32))
      content.scan(VB_STRING_RE).map do |match|
        {offsets.char(match.byte_begin(0)), offsets.char(match.byte_end(0))}
      end
    end

    private def record_collection_read(collection : String, name : String, buckets : ParamBuckets)
      case collection
      when "querystring" then buckets.query << Param.new(name, "", "query")
      when "form"        then buckets.body << Param.new(name, "", "form")
      when "cookies"     then buckets.shared << Param.new(name, "", "cookie")
      when "headers"     then buckets.shared << Param.new(name, "", "header")
      when "params"      then record_ambiguous(name, buckets)
      when "servervariables"
        if header = http_header_name(name)
          buckets.shared << Param.new(header, "", "header")
        end
      end
    end

    # `Request[...]` and `Request.Params[...]` search QueryString, then
    # Form, then Cookies, then ServerVariables. An `HTTP_`-prefixed key can
    # only resolve through the last of those, so it names an inbound header
    # — reporting it as a query *and* a form parameter invents two keys no
    # client can send. DNN reads `context.Request["HTTP_ACCEPT"]` this way.
    private def record_ambiguous(name : String, buckets : ParamBuckets)
      if header = http_header_name(name)
        buckets.shared << Param.new(header, "", "header")
      else
        buckets.add_ambiguous(name)
      end
    end

    private def emit_web_methods(url : String, sources : Array(String), details : Details)
      sources.each do |source|
        raw = read_file_content(source)
        code_path = source
        if markup?(source)
          next unless handler_file?(source)
          code_path = vb_markup?(raw) ? "#{source}.vb" : "#{source}.cs"
          raw = markup_server_code(source, raw)
        end

        content = strip_comments(code_path, raw)
        content.scan(WEBMETHOD_ATTR_RE) do |match|
          start = match.end(0)
          next unless start

          window = content[start, WEBMETHOD_WINDOW]? || ""
          signature = window.match(VB_SIGNATURE_RE) || window.match(CS_SIGNATURE_RE)
          next unless signature

          params = signature_params(signature[2]).map { |name| Param.new(name, "", "form") }
          # SOAP / ScriptService methods are POST-only; HTTP GET on a
          # web service has been disabled by default since .NET 2.0.
          @result << Endpoint.new("#{url}/#{signature[1]}", "POST", params, details)
        end
      rescue e
        logger.debug "Error extracting web methods from #{source}: #{e}"
      end
    end

    # `ByVal count As Integer` (VB) and `int count` (C#) both put the
    # name last once modifiers and the type suffix are removed.
    private def signature_params(raw : String) : Array(String)
      names = [] of String

      Noir::TopLevelSplit.split(raw, ',', Noir::TopLevelSplit::Rules::CSHARP_PARAMS).each do |chunk|
        declaration = chunk.split(/\s+As\s+/i).first
        declaration = declaration.split('=').first.strip
        next if declaration.empty?

        name = declaration.split(/\s+/).last?
        next if name.nil? || !name.matches?(/\A[A-Za-z_]\w*\z/)

        names << name
      end

      names
    end

    private def skip_field?(name : String) : Bool
      name.empty? || FRAMEWORK_FIELDS.includes?(name.downcase)
    end

    private def markup?(path : String) : Bool
      extension = File.extname(path).downcase
      PAGE_EXTENSIONS.includes?(extension) || extension == ".ascx" || extension == ".master"
    end

    private def page_url(path : String) : String
      root = web_root_for(path)
      relative = get_relative_path(root, path).gsub(File::SEPARATOR, "/")
      relative.starts_with?("/") ? relative : "/#{relative}"
    end

    private def directory_url(url : String) : String
      directory = url.rpartition('/').first
      "#{directory}/"
    end

    # Deepest `Global.asax` ancestor, else a conventional root directory,
    # else the configured scan base.
    private def web_root_for(path : String) : String
      directory = File.dirname(path)
      best = nil.as(String?)

      webroots.each do |root|
        next unless directory == root || directory.starts_with?("#{root}#{File::SEPARATOR}")
        best = root if best.nil? || root.size > best.size
      end

      return best if best

      base = configured_base_for(path)
      relative = get_relative_path(base, path).gsub(File::SEPARATOR, "/")
      marker_index = -1
      WEBROOT_MARKERS.each do |marker|
        if index = relative.rindex(marker)
          candidate = index + marker.size
          marker_index = candidate if candidate > marker_index
        end
      end

      return base if marker_index < 0

      File.join(base, relative[0...marker_index])
    end

    private def webroots : Array(String)
      @webroots ||= all_files
        .select { |file| File.basename(file).downcase == GLOBAL_ASAX }
        .map { |file| File.dirname(file) }
        .uniq!
    end

    # Building the class index reads every `.vb`/`.cs` in the project, so
    # only pay for it when a service actually needs the fallback.
    private def class_index_needed?(pages : Array(String)) : Bool
      pages.any? do |path|
        next false unless handler_file?(path)
        next false unless code_behind_for(path).nil?

        !directive_class_name(read_file_content(path)).nil?
      rescue
        false
      end
    end

    private def build_class_index
      index = {} of String => String

      all_files.each do |file|
        extension = File.extname(file).downcase
        next unless extension == ".vb" || extension == ".cs"
        next if file.matches?(DESIGNER_FILE_RE)

        content = read_file_content(file)
        next unless content.matches?(CLASS_DEFINITION_RE)
        source = if extension == ".cs"
                   Noir::CSharpLexer.new(content).masked_source
                 else
                   strip_comments(file, content).gsub(VB_REM_LINE_RE, " ")
                 end
        source.scan(CLASS_DEFINITION_RE) do |match|
          index[match[1].downcase] ||= file
        end
      rescue
        next
      end

      @class_index = index
    end

    private def file_index : Hash(String, String)
      @file_index ||= begin
        index = {} of String => String
        all_files.each { |file| index[Noir::PathScope.expand(file).downcase] = file }
        index
      end
    end

    private def lookup_file(expanded : String) : String?
      file_index[expanded.downcase]?
    end

    private def directive_attributes(raw : String) : Hash(String, String)
      attributes = {} of String => String
      raw.scan(DIRECTIVE_ATTR_RE) do |match|
        value = match[2]? || match[3]?
        attributes[match[1].downcase] = value if value
      end
      attributes
    end

    # `.ashx` and `.asmx` files are not markup: everything after the
    # `<%@ WebHandler %>` / `<%@ WebService %>` directive is the class
    # itself, written without `<% %>` delimiters.
    private def markup_server_code(path : String, markup : String) : String
      return markup.gsub(ANY_DIRECTIVE_RE, " ") if handler_file?(path)

      blocks = [] of String
      markup.scan(INLINE_SERVER_BLOCK_RE) { |match| blocks << match[1] }
      markup.scan(SERVER_SCRIPT_RE) { |match| blocks << match[1] }
      blocks.join("\n")
    end

    private def handler_file?(path : String) : Bool
      SERVICE_EXTENSIONS.includes?(File.extname(path).downcase)
    end

    private def vb_markup?(content : String) : Bool
      content.matches?(/<%@\s*(?:Page|Control|Master|WebHandler|WebService)\b[^%]*\bLanguage\s*=\s*["']?VB(?:Script)?["']?/i)
    end

    # Line comments only. A real lexer buys ~1% precision here: across the
    # corpus commented-out reads are 9 of 785 VB reads and 2 of 378 C#
    # reads, and neither VB `""` escaping nor C# verbatim strings ever
    # appear inside a parameter key.
    #
    # The comment character is language-specific, and getting it wrong is
    # far more costly than the precision it buys. `'` only starts a
    # comment in VB: in C# it delimits a char literal (`sep == '/'`) and
    # in markup it quotes attributes — and single-quoted attributes are
    # the standard WebForms data-binding form (`Text='<%# Eval("x") %>'`),
    # so treating `'` as a comment there silently discarded the rest of
    # the line along with any request read on it.
    private def strip_comments(path : String, content : String) : String
      vb = File.extname(path).downcase == ".vb"

      String.build do |io|
        content.each_line(chomp: false) do |line|
          io << strip_line_comment(line, vb)
        end
      end
    end

    private def strip_line_comment(line : String, vb : Bool) : String
      in_string = false
      index = 0
      characters = line.chars

      while index < characters.size
        character = characters[index]

        if in_string && character == '\\' && !vb && index + 1 < characters.size
          index += 2
          next
        end

        if character == '"'
          in_string = !in_string
        elsif !in_string && comment_start?(character, characters[index + 1]?, vb)
          return "#{line[0...index]}\n"
        end

        index += 1
      end

      line
    end

    private def comment_start?(character : Char, following : Char?, vb : Bool) : Bool
      return character == '\'' if vb

      character == '/' && following == '/'
    end

    # Params split by the verb they can arrive on. Query and body stay
    # separate so a `Request.Form` read never surfaces as a GET param,
    # while cookies and headers apply to both.
    private struct ParamBuckets
      getter query = [] of Param
      getter body = [] of Param
      getter shared = [] of Param

      # `Request(...)` and `Request.Params[...]` search QueryString then
      # Form, so they genuinely belong to both verbs.
      def add_ambiguous(name : String)
        @query << Param.new(name, "", "query")
        @body << Param.new(name, "", "form")
      end

      def query_side : Array(Param)
        query + shared
      end

      def body_side : Array(Param)
        body + shared
      end
    end
  end
end
