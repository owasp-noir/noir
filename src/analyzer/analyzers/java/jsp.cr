require "../../../utils/utils.cr"
require "../../../models/analyzer"
require "../../engines/java_engine"
require "xml"
require "../../../utils/xml_comments"
require "../../../miniparsers/jsp_source"

module Analyzer::Java
  class Jsp < Analyzer
    analyzer_for "java_jsp"

    alias ServletClassKey = Tuple(String, String)

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile). The `doGet`/`doPost`/... probe set is
    # fixed, so precompile it once at load time.
    SERVLET_DO_METHOD_PATTERNS = {
      "Get"     => "GET",
      "Post"    => "POST",
      "Put"     => "PUT",
      "Delete"  => "DELETE",
      "Patch"   => "PATCH",
      "Head"    => "HEAD",
      "Options" => "OPTIONS",
    }.map do |suffix, method|
      {method, /\bvoid\s+do#{suffix}\s*\(([^)]*)\)\s*(?:throws[^{]+)?\{/m}
    end

    # The request-access matchers interpolate a discovered receiver name, so
    # they can't be hoisted — memoize them per receiver instead of rebuilding
    # four regexes for every handler body.
    @servlet_param_regexes = Hash(String, Tuple(Regex, Regex, Regex)).new

    def analyze
      jsp_files = get_files_by_extension(".jsp")
      java_files = get_files_by_extension(".java")
      web_xml_files = get_files_by_basename("web.xml")
      analysis_paths = (jsp_files + java_files + web_xml_files).reject do |path|
        JavaEngine.test_path?(base_relative_path(path))
      end
      jsp_files = analysis_paths.select { |path| File.extname(path) == ".jsp" }
      java_files = analysis_paths.select { |path| File.extname(path) == ".java" }
      servlet_methods = collect_servlet_methods(java_files)

      # Source Analysis — driven by the shared pool on `Analyzer`. See the
      # note in `java/armeria.cr`: the inlined pool this replaces closed the
      # channel outside an `ensure` and caught only `IO::Error`, so a
      # non-IO failure in a worker killed the worker and left the producer
      # parked on a full channel for the rest of the process's life.
      # These indexed sets cover every input this analyzer consumes;
      # walking all scanned files and statting each one was pure overhead in
      # mixed-language repositories.
      scan_files(analysis_paths) do |path|
        if File.extname(path) == ".jsp"
          relative_path = get_relative_path(configured_base_for(path), path)
          next if web_inf_jsp?(relative_path)

          content = Noir::JspSource.for_analysis(read_file_content(path))
          params_query = extract_params(content)
          details = Details.new(PathInfo.new(path))
          page_path = jsp_request_path(relative_path)
          page_endpoints = [Endpoint.new(page_path, "GET", params_query, details)]
          if body_params = extract_json_body_params(content)
            # A page that reads the request body is called with one. Headers
            # and cookies it reads (a webhook signature) come along.
            carried = params_query.select { |param| param.param_type == "header" || param.param_type == "cookie" }
            append_or_merge_endpoint(page_endpoints, Endpoint.new(page_path, "POST", carried + body_params, details))
          end
          extract_form_endpoints(content, details, page_path).each do |endpoint|
            append_or_merge_endpoint(page_endpoints, endpoint)
          end
          result.concat(page_endpoints)
        elsif File.extname(path) == ".java"
          content = read_file_content(path)
          details = Details.new(PathInfo.new(path))
          extract_web_servlet_endpoints(content, details).each do |endpoint|
            result << endpoint
          end
        elsif File.basename(path) == "web.xml"
          content = read_file_content(path)
          details = Details.new(PathInfo.new(path))
          extract_web_xml_endpoints(content, servlet_methods, details, configured_base_for(path), jsp_files).each do |endpoint|
            result << endpoint
          end
        end
      end
      Fiber.yield

      result
    end

    private def collect_servlet_methods(java_files : Array(String)) : Hash(ServletClassKey, Hash(String, Array(Param)))
      servlet_methods = Hash(ServletClassKey, Hash(String, Array(Param))).new

      java_files.each do |path|
        content = read_file_content(path)
        next unless servlet_source?(content)
        content = JavaEngine.strip_comments(content)

        base_path = configured_base_for(path)
        package_name = java_package_name(content)

        # One .java file can declare multiple HttpServlet subclasses (each
        # mapped separately via web.xml). Scope method extraction to each
        # class body so later classes are not dropped or given the first
        # class's params.
        content.scan(/\bclass\s+([A-Za-z_][A-Za-z0-9_]*)\b[^{]*\bextends\s+HttpServlet\b/) do |match|
          class_name = match[1]
          class_end = match.end(0) || 0
          brace_index = content.index('{', class_end)
          next unless brace_index

          class_body = extract_balanced_block(content, brace_index)
          methods = extract_servlet_http_methods(class_body)
          next if methods.empty?

          servlet_methods[{base_path, class_name}] = methods
          if package_name
            servlet_methods[{base_path, "#{package_name}.#{class_name}"}] = methods
          end
        end
      rescue e : IO::Error
        logger.debug "Skipping #{path}: #{e.message}"
      end

      servlet_methods
    end

    # Container- and framework-managed request attributes. These are
    # populated by the servlet engine, filters or the MVC layer — never
    # by user input — so `request.getAttribute("javax.servlet....")`
    # must not be reported as a request parameter.
    INTERNAL_ATTRIBUTE_PREFIXES = [
      "javax.servlet.", "jakarta.servlet.",
      "javax.faces.", "jakarta.faces.",
      "org.springframework.", "org.apache.",
      "org.eclipse.jetty.", "org.glassfish.",
      "com.sun.", "weblogic.", "io.undertow.",
    ]

    def internal_servlet_attribute?(name : String) : Bool
      INTERNAL_ATTRIBUTE_PREFIXES.any? { |prefix| name.starts_with?(prefix) }
    end

    def extract_params(content : String) : Array(Param)
      params = [] of Param

      content.scan(/request\s*\.\s*get(?:Parameter|ParameterValues)\s*\(\s*["']([^"']+)["']\s*\)/) do |match|
        add_param(params, match[1], "query")
      end

      content.scan(/request\s*\.\s*getAttribute\s*\(\s*["']([^"']+)["']\s*\)/) do |match|
        next if internal_servlet_attribute?(match[1])
        add_param(params, match[1], "query")
      end

      content.scan(/request\s*\.\s*getHeaders?\s*\(\s*["']([^"']+)["']\s*\)/) do |match|
        add_param(params, match[1], "header")
      end

      # No `getCookies()` param: it hands back the whole cookie jar without
      # naming anything, so there is no name to report. Emitting a param
      # with an empty name pushed that hole straight into the output —
      # `curl --cookie '='`, an empty `└──` node in plain, and a
      # `{"name": "", "in": "cookie"}` entry that makes the OAS document
      # invalid (`name` is required and must be non-empty). Named reads
      # (`${cookie.x}`, `${cookie["x"]}`) are still collected below.

      content.scan(/\$\{\s*param(?:Values)?\.([A-Za-z_][A-Za-z0-9_-]*)/) do |match|
        add_param(params, match[1], "query")
      end

      content.scan(/\$\{\s*param(?:Values)?\s*\[\s*["']([^"']+)["']\s*\]/) do |match|
        add_param(params, match[1], "query")
      end

      content.scan(/\$\{\s*cookie\.([A-Za-z_][A-Za-z0-9_-]*)/) do |match|
        add_param(params, match[1], "cookie")
      end

      content.scan(/\$\{\s*cookie\s*\[\s*["']([^"']+)["']\s*\]/) do |match|
        add_param(params, match[1], "cookie")
      end

      params
    end

    # `request.getInputStream()` / `request.getReader()`: the raw request body.
    JSP_BODY_READ_RE = /\brequest\s*\.\s*get(?:InputStream|Reader)\s*\(\s*\)/
    # How many assignment hops to follow from the body read to the parsed
    # object (`reader` -> `text` -> `json`). Real pages need two or three.
    JSP_BODY_TAINT_ROUNDS = 6

    # Keys read from a JSON request body, or nil when the page does not read
    # the body at all.
    #
    #   Reader reader = new InputStreamReader(request.getInputStream(), "UTF-8");
    #   JSONObject json = (JSONObject) new JSONParser().parse(reader);
    #   json.get("orderId")
    #
    # The body is followed through assignments (and `sb.append(line)`) to
    # the variable that holds the parsed object, and `get*("key")`,
    # `opt*("key")`, `path("key")` and `has("key")` calls on it are reported.
    # A value pulled out by key is not followed any further, so only
    # first-level keys are reported: after `data = json.getJSONObject("data")`,
    # `data.getString("id")` is not a body key of its own.
    def extract_json_body_params(content : String) : Array(Param)?
      return unless content.matches?(JSP_BODY_READ_RE)

      tainted = [] of String
      content.scan(/\b([A-Za-z_]\w*)\s*=(?!=)[^;=]*?#{JSP_BODY_READ_RE.source}/) do |match|
        tainted << match[1] unless tainted.includes?(match[1])
      end

      JSP_BODY_TAINT_ROUNDS.times do
        added = false
        tainted.dup.each do |source|
          escaped = Regex.escape(source)
          # `x = ... source ...;` but not `x = source.get("key")`.
          content.scan(/\b([A-Za-z_]\w*)\s*=(?!=)[^;=]*?\b#{escaped}\b(?!\s*\.\s*(?:get|opt|path|has)\w*\s*\(\s*")/) do |match|
            next if tainted.includes?(match[1])
            tainted << match[1]
            added = true
          end
          # `sb.append(source)`
          content.scan(/\b([A-Za-z_]\w*)\s*\.\s*append\s*\(\s*#{escaped}\b/) do |match|
            next if tainted.includes?(match[1])
            tainted << match[1]
            added = true
          end
        end
        break unless added
      end

      params = [] of Param
      tainted.each do |name|
        # `body.getBytes("UTF-8")` names a charset, not a key.
        content.scan(/\b#{Regex.escape(name)}\s*\.\s*(?!getBytes\b)(?:get|opt|path|has)\w*\s*\(\s*"([^"]+)"\s*[,)]/) do |match|
          add_param(params, match[1], "json")
        end
      end
      params
    end

    private def extract_form_endpoints(content : String, details : Details, current_path : String) : Array(Endpoint)
      endpoints = [] of Endpoint

      # A quoted JSP expression in an action can contain `>` (`<%= ... %>`),
      # so the opening-tag scan must honor quoted attribute values.
      content.scan(/<form\b((?:"[^"]*"|'[^']*'|[^>'"])*)>(.*?)<\/form>/im) do |match|
        attrs = html_attrs(match[1])
        method = (attrs["method"]? || "GET").upcase
        # A dialog form only closes its dialog; it never sends a request.
        next if method == "DIALOG"

        action = normalized_form_action(attrs["action"]?, current_path)
        next unless action

        method = "GET" unless %w[GET POST PUT DELETE PATCH].includes?(method)
        params = extract_form_params(match[2], method)

        append_or_merge_endpoint(endpoints, Endpoint.new(action, method, params, details))
      end

      endpoints
    end

    private def append_or_merge_endpoint(endpoints : Array(Endpoint), endpoint : Endpoint)
      existing = endpoints.find { |candidate| candidate.url == endpoint.url && candidate.method == endpoint.method }
      unless existing
        endpoints << endpoint
        return
      end

      endpoint.params.each do |param|
        next if existing.params.any? { |seen| seen.name == param.name && seen.param_type == param.param_type }

        existing.params << param
      end
    end

    private def extract_web_servlet_endpoints(content : String, details : Details) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless content.includes?("@WebServlet")

      # Work on comment-stripped content so match offsets align with the
      # class-body slice we feed to extract_servlet_http_methods. Multiple
      # @WebServlet classes in one file each get their own method/params set.
      cleaned = JavaEngine.strip_comments(content)
      cleaned.scan(/@WebServlet\s*(?:\((.*?)\))?\s*(?:public\s+|protected\s+|private\s+)?(?:final\s+|abstract\s+)?class\s+\w+/m) do |match|
        annotation_body = match[1]? || ""
        class_end = match.end(0) || 0
        brace_index = cleaned.index('{', class_end)
        next unless brace_index

        class_body = extract_balanced_block(cleaned, brace_index)
        methods = extract_servlet_http_methods(class_body)
        next if methods.empty?

        extract_servlet_url_patterns(annotation_body).each do |pattern|
          methods.each do |method, params|
            add_endpoint(endpoints, pattern, method, params, details)
          end
        end
      end

      endpoints
    end

    private def extract_web_xml_endpoints(content : String,
                                          servlet_methods : Hash(ServletClassKey, Hash(String, Array(Param))),
                                          details : Details,
                                          base_path : String,
                                          jsp_files : Array(String)) : Array(Endpoint)
      endpoints = [] of Endpoint
      doc = Noir::XmlComments.parse(content)
      servlet_classes = Hash(String, String).new
      jsp_servlets = Set(String).new

      doc.xpath_nodes("//*[local-name()='servlet']").each do |servlet|
        name = xml_child_text(servlet, "servlet-name")
        next if name.empty?

        jsp_file = xml_child_text(servlet, "jsp-file")
        if !jsp_file.empty?
          jsp_servlets << name
          next
        end

        servlet_class = xml_child_text(servlet, "servlet-class")
        unless servlet_class.empty?
          servlet_classes[name] = servlet_class
        end
      end

      doc.xpath_nodes("//*[local-name()='servlet-mapping']").each do |mapping|
        name = xml_child_text(mapping, "servlet-name")
        next if name.empty?

        patterns = mapping.xpath_nodes("./*[local-name()='url-pattern']").map(&.content.strip).reject(&.empty?)
        next if patterns.empty?

        if jsp_servlets.includes?(name)
          patterns.each { |pattern| add_endpoint(endpoints, normalize_servlet_pattern(pattern), "GET", [] of Param, details) }
          next
        end

        servlet_class = servlet_classes[name]?
        next unless servlet_class

        methods = methods_for_servlet_class(servlet_class, servlet_methods, base_path)
        next unless methods

        patterns.each do |pattern|
          methods.each do |method, params|
            add_endpoint(endpoints, normalize_servlet_pattern(pattern), method, params, details)
          end
        end
      end

      # Root welcome-file alias: a request to `/` is served by the first
      # matching root-level welcome JSP. Only handle simple filenames (no
      # path separators) so we do not invent per-directory `/sub/` aliases.
      welcome_files = doc.xpath_nodes("//*[local-name()='welcome-file-list']/*[local-name()='welcome-file']")
        .map(&.content.strip)
        .reject(&.empty?)

      welcome_files.each do |welcome_file|
        next if welcome_file.includes?("/") || welcome_file.includes?("\\")
        next unless welcome_file.ends_with?(".jsp")

        expected_path = "/#{welcome_file}"
        matched = false

        jsp_files.each do |jsp_path|
          next unless File.extname(jsp_path) == ".jsp"
          next unless configured_base_for(jsp_path) == base_path

          relative_path = get_relative_path(base_path, jsp_path)
          next if web_inf_jsp?(relative_path)
          next unless jsp_request_path(relative_path) == expected_path

          jsp_content = Noir::JspSource.for_analysis(read_file_content(jsp_path))
          params = extract_params(jsp_content)
          add_endpoint(endpoints, "/", "GET", params, details)
          matched = true
          break
        rescue e : IO::Error
          logger.debug "Skipping #{jsp_path}: #{e.message}"
        end

        break if matched
      end

      endpoints
    rescue XML::Error
      [] of Endpoint
    end

    private def methods_for_servlet_class(servlet_class : String,
                                          servlet_methods : Hash(ServletClassKey, Hash(String, Array(Param))),
                                          base_path : String) : Hash(String, Array(Param))?
      simple_name = servlet_class.split(".").last
      methods = servlet_methods[{base_path, servlet_class}]? || servlet_methods[{base_path, simple_name}]?
      return methods if methods

      get_files_by_basename("#{simple_name}.java").each do |path|
        # Cheap basename gate first; only resolve the configured base (which
        # expands paths) for the rare files whose name actually matches.
        next unless File.basename(path, ".java") == simple_name
        next unless configured_base_for(path) == base_path

        content = read_file_content(path)
        methods = extract_servlet_http_methods(content)
        return methods unless methods.empty?
      rescue e : IO::Error
        logger.debug "Skipping #{path}: #{e.message}"
      end
    end

    private def extract_servlet_http_methods(content : String) : Hash(String, Array(Param))
      content = JavaEngine.strip_comments(content)
      methods = Hash(String, Array(Param)).new

      SERVLET_DO_METHOD_PATTERNS.each do |method, pattern|
        if match = content.match(pattern)
          request_receivers = servlet_request_receivers(match[1])
          body = extract_balanced_block(content, (match.end(0) || 1) - 1)
          methods[method] = extract_servlet_params(body, method, request_receivers)
        end
      end

      methods
    end

    private def servlet_request_receivers(signature : String) : Array(String)
      receivers = ["request"]
      signature.scan(/(?:^|,)\s*(?:final\s+)?(?:(?:jakarta|javax)\s*\.\s*servlet\s*\.\s*http\s*\.\s*)?HttpServletRequest\s+([A-Za-z_][A-Za-z0-9_]*)/) do |match|
        receivers << match[1]
      end
      receivers.uniq
    end

    private def extract_servlet_params(content : String, method : String, request_receivers : Array(String)) : Array(Param)
      params = [] of Param
      request_param_type = method == "GET" ? "query" : "form"

      request_receivers.each do |receiver|
        # No `getCookies()` regex here for the same reason as the JSP path
        # above: the call names no cookie, so there is nothing to report.
        parameter_re, attribute_re, header_re = @servlet_param_regexes[receiver] ||= begin
          receiver_pattern = Regex.escape(receiver)
          {/#{receiver_pattern}\s*\.\s*get(?:Parameter|ParameterValues)\s*\(\s*["']([^"']+)["']\s*\)/,
           /#{receiver_pattern}\s*\.\s*getAttribute\s*\(\s*["']([^"']+)["']\s*\)/,
           /#{receiver_pattern}\s*\.\s*getHeaders?\s*\(\s*["']([^"']+)["']\s*\)/}
        end

        content.scan(parameter_re) do |match|
          add_param(params, match[1], request_param_type)
        end

        content.scan(attribute_re) do |match|
          next if internal_servlet_attribute?(match[1])
          add_param(params, match[1], request_param_type)
        end

        content.scan(header_re) do |match|
          add_param(params, match[1], "header")
        end
      end

      params
    end

    private def extract_servlet_url_patterns(annotation_body : String) : Array(String)
      patterns = [] of String
      body = annotation_body.strip

      # `initParams = {@WebInitParam(name="x", value="y"), ...}` nests its
      # own `value=` attributes that are init-param values, NOT URL
      # patterns. Strip the block before scanning so a
      # `@WebInitParam(value="Not provided")` can't surface as a
      # `/Not provided` route.
      body = body.gsub(/\binitParams\s*=\s*\{[^}]*\}/m, "")

      if body.starts_with?("\"") || body.starts_with?("'") || body.starts_with?("{")
        body.scan(/["']([^"']+)["']/) do |match|
          add_pattern(patterns, match[1])
        end
        return patterns
      end

      body.scan(/(?:value|urlPatterns)\s*=\s*(?:\{([^}]*)\}|(["'][^"']+["']))/m) do |match|
        source = match[1]? || match[2]? || ""
        source.scan(/["']([^"']+)["']/) do |string_match|
          add_pattern(patterns, string_match[1])
        end
      end

      patterns
    end

    private def extract_form_params(form_body : String, method : String) : Array(Param)
      params = [] of Param
      param_type = method == "GET" ? "query" : "form"

      form_body.scan(/<(?:input|select|textarea)\b([^>]*)>/im) do |match|
        attrs = html_attrs(match[1])
        name = attrs["name"]?
        next if name.nil? || name.empty?

        add_param(params, name, param_type)
      end

      params
    end

    private def normalized_form_action(raw_action : String?, current_path : String) : String?
      return current_path unless raw_action

      action = html_attr_decode(raw_action.strip)
      return current_path if action.empty? || action.starts_with?("?") || action.starts_with?("#")

      if encoded_url = action.match(/\A<%=\s*response\s*\.\s*encode(?:Redirect)?URL\s*\(\s*["']([^"']+)["']\s*\)\s*%>\z/i)
        action = encoded_url[1]
      end

      if c_url = action.match(/<c:url\s+[^>]*value=["']([^"']+)["'][^>]*\/?>/i)
        action = c_url[1]
      end

      # Unknown JSP expressions are not stable paths. Known wrappers above
      # are reduced to their literal target before this check.
      return if action.includes?("<%")
      return if action.starts_with?("//") || action.matches?(/\A[A-Za-z][A-Za-z0-9+.-]*:/)

      context_path = /\$\{\s*(?:pageContext\.request\.contextPath|request\.contextPath|contextPath)\s*\}/
      has_context_path = action.matches?(context_path)
      action = action.gsub(context_path, "")
      return "/" if action.empty? && has_context_path

      if separator = action.index(/[?#]/)
        action = action[0...separator]
      end
      if action.empty?
        return has_context_path ? "/" : current_path
      end

      Noir::URLPath.resolve_reference(current_path, action)
    end

    # Neither branch can hold without one of these two literals, so the
    # union is an exact pre-gate — and it replaces two `String#includes?`
    # scans of every `.java` file in the tree with one precompiled pass.
    SERVLET_MARKERS_RE = Regex.union("@WebServlet", "HttpServlet")
    AT_WEBSERVLET_RE   = Regex.union("@WebServlet")
    HTTPSERVLET_RE     = Regex.union("HttpServlet")

    private def servlet_source?(content : String) : Bool
      return false unless content_matches?(content, SERVLET_MARKERS_RE)
      content_matches?(content, AT_WEBSERVLET_RE) ||
        (content_matches?(content, HTTPSERVLET_RE) && !!content.match(/\bextends\s+HttpServlet\b/))
    end

    private def java_package_name(content : String) : String?
      if match = content.match(/\bpackage\s+([A-Za-z_][A-Za-z0-9_.]*)\s*;/)
        match[1]
      end
    end

    private def extract_balanced_block(content : String, open_index : Int32) : String
      # Scan by CHARACTER via `each_char_with_index`, not a manual
      # `while i < content.size; content[i]` loop: this walks a whole
      # servlet handler body, and Crystal's String#[] is O(n) per access on
      # non-ASCII content, making the old indexed loop O(n^2) in the worst
      # case. One forward pass here keeps it O(n) regardless of encoding.
      depth = 0

      content.each_char_with_index do |char, i|
        next if i < open_index
        case char
        when '{'
          depth += 1
        when '}'
          depth -= 1
          return content[open_index..i] if depth == 0
        end
      end

      content[open_index..]
    end

    private def web_inf_jsp?(relative_path : String) : Bool
      relative_path.split(File::SEPARATOR).includes?("WEB-INF")
    end

    # A JSP is served relative to the WEB application root, not the repo
    # root. `src/main/webapp/jsp/index.jsp` is reachable at `/jsp/index.jsp`,
    # so strip the build-layout webapp-root prefix; otherwise the whole
    # source path (`/libraries-otel/.../src/main/webapp/index.jsp`) leaked
    # into the URL.
    WEBAPP_ROOT_MARKERS = ["src/main/webapp/", "src/main/resources/META-INF/resources/", "WebContent/", "WebRoot/"]

    private def jsp_request_path(relative_path : String) : String
      normalized = relative_path.gsub(File::SEPARATOR, "/")
      WEBAPP_ROOT_MARKERS.each do |marker|
        if idx = normalized.index(marker)
          return "/#{normalized[(idx + marker.size)..]}"
        end
      end
      "/#{normalized}"
    end

    private def xml_child_text(node : XML::Node, local_name : String) : String
      child = node.xpath_node("./*[local-name()='#{local_name}']")
      child ? child.content.strip : ""
    end

    private def normalize_servlet_pattern(pattern : String) : String
      normalized = html_attr_decode(pattern.strip)
      return "/" if normalized.empty?
      normalized.starts_with?("/") ? normalized : "/#{normalized}"
    end

    private def add_pattern(patterns : Array(String), pattern : String)
      normalized = normalize_servlet_pattern(pattern)
      return unless normalized.starts_with?("/")
      return if patterns.includes?(normalized)

      patterns << normalized
    end

    private def add_endpoint(endpoints : Array(Endpoint), path : String, method : String, params : Array(Param), details : Details)
      return if endpoints.any? { |endpoint| endpoint.url == path && endpoint.method == method }

      endpoints << Endpoint.new(path, method, params, details)
    end

    private def html_attrs(source : String) : Hash(String, String)
      attrs = Hash(String, String).new

      source.scan(/([A-Za-z_:][\w:.-]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))/) do |match|
        next if match.size < 5

        key = match[1].downcase
        # HTML parsing ignores duplicate attributes after the first. JSPs with
        # malformed tags such as method="POST"method="dialog" still submit
        # as POST in browsers, so keep the same first-value behavior here.
        next if attrs.has_key?(key)

        value = match[2]? || match[3]? || match[4]? || ""
        attrs[key] = html_attr_decode(value)
      end

      attrs
    end

    private def html_attr_decode(value : String) : String
      value
        .gsub("&amp;", "&")
        .gsub("&quot;", "\"")
        .gsub("&#39;", "'")
        .gsub("&apos;", "'")
        .gsub("&lt;", "<")
        .gsub("&gt;", ">")
    end

    private def add_param(params : Array(Param), name : String, param_type : String)
      return if params.any? { |param| param.name == name && param.param_type == param_type }

      params << Param.new(name, "", param_type)
    end
  end
end
