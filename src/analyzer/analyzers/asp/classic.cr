require "../../../models/analyzer"
require "../../../utils/utils.cr"

module Analyzer::Asp
  # Classic ASP (VBScript) attack surface.
  #
  # Classic ASP has no route table: an `.asp` file's path under the web
  # root *is* its URL, the same shape as plain PHP or JSP. The work is
  # therefore (a) deciding which `.asp` files are actually requestable
  # and (b) recovering the request keys the page reads.
  #
  # `global.asa` and `.inc` are never served (IIS refuses the former and
  # does not map the latter to the ASP engine), so only `.asp` is walked.
  class Classic < Analyzer
    analyzer_for "asp_classic"

    # IIS-specific roots only. Generic names like `public/` are
    # deliberately absent — they collide with build output, the false
    # positive `FileHelper` documents.
    WEBROOT_MARKERS = ["wwwroot/", "inetpub/"]

    # IIS default documents: also reachable as the bare directory URL.
    DIRECTORY_INDEXES = Set{"default.asp", "index.asp"}

    # `<!-- #include file="..." -->`. Most real code puts a space after
    # `<!--`, and `virtual=` is web-root-absolute while `file=` is
    # relative to the including file.
    INCLUDE_RE           = /<!--\s*#include\s+(file|virtual)\s*=\s*["']([^"']+)["']\s*-->/i
    INCLUDE_CANDIDATE_RE = /#include/i

    # Server code lives in `<% %>` / `<%= %>` or a `runat="server"`
    # script block; `<%@ %>` is a page directive, not code.
    SERVER_SCRIPT_TAG_RE   = /<script\b((?:[^"'<>]|"[^"]*"|'[^']*')*)>/i
    SERVER_SCRIPT_CLOSE_RE = /<\/script\s*>/i

    # Intrinsic collection reads. The key must be a double-quoted literal;
    # `Request("prefix" & id)` is runtime-built, so capturing `prefix`
    # would be wrong. Classic ASP collections also expose the same indexed
    # read through `.Item("x")`. Whitespace before `(` is common in real
    # form reads (`Request.Form ("x")`).
    REQUEST_CALL_RE = /\brequest\s*(?:\.\s*(form|querystring|cookies|servervariables)\s*)?(?:\.\s*item\s*)?\(\s*(?:"((?:""|[^"])*)"|([A-Za-z_]\w*\$?))\s*\)/i

    # Framework wrappers that merge the collections. Without these a real
    # CMS loses most of its surface: QuickerSite routes nearly every
    # dynamic param through aspLite's `getRequest`.
    WRAPPER_CALL_RE       = /\b(?:getRequest|Easp\s*\.\s*[GPR])\s*\(\s*(?:"((?:""|[^"])*)"|([A-Za-z_]\w*\$?))\s*\)/i
    REQUEST_KEY_ASSIGN_RE = /\A\s*(?:(?:set|let|const)\s+)?([A-Za-z_]\w*\$?)\s*=(?!=)\s*(.*)\z/i
    REQUEST_KEY_STRING_RE = /\A"((?:""|[^"])*)"\z/

    # `Request.TotalBytes` is only the length, but it is enough to know the
    # page handles a body. `Request.BinaryRead` is the body itself.
    BINARY_READ_RE           = /\brequest\s*\.\s*(?:binaryread|totalbytes)\b/i
    FORM_COLLECTION_RE       = /\brequest\s*\.\s*form\b/i
    BINARY_READ_CALL         = /\Arequest\s*\.\s*binaryread\s*\(/i
    JSON_PARSE_RE            = /\Ajson\s*\.\s*parse\s*\(/i
    BYTE_DECODER_RE          = /\A(?:bytestostr|bytestostring|cstr)\s*\(/i
    ASSIGN_RE                = /\A\s*(?:(?:set|let)\s+)?([A-Za-z_]\w*)\s*=(?!=)\s*(.*)\z/i
    PROCEDURE_START          = /\A\s*(?:(?:public|private|default)\s+)*(?:sub|function|property\s+(?:get|let|set))\s+/i
    PROCEDURE_END            = /\A\s*end\s+(?:sub|function|property)\s*\z/i
    REM_COMMENT_CANDIDATE_RE = /(?:\A|[:\r\n])\s*rem(?:\s|\z)/i
    JSON_KEY_RE              = /\b([A-Za-z_]\w*)\s*(?:\.\s*get\s*\(\s*"((?:""|[^"])*)"\s*\)|\.\s*([A-Za-z_]\w*)\b(?!\s*\()|\(\s*"((?:""|[^"])*)"\s*\)|\[\s*"((?:""|[^"])*)"\s*\])/i
    MEMBER_WRITE_RE          = /\A\s*(?:(?:set|let)\s+)?\z/i
    WRITE_SUFFIX_RE          = /\A\s*(?:\.\s*[A-Za-z_]\w*\s*)*=(?!=)/

    private enum BodyValue
      Raw
      Parsed
    end

    # A form only makes *this* page a POST target when it submits back to
    # itself. Treating any `<form>` as a self-post gave every page hosting
    # a search or login box that posts to a dedicated handler a phantom
    # POST endpoint.
    FORM_TAG_RE             = /<form\b((?:[^"'<>]|"[^"]*"|'[^']*')*)>/i
    HTML_ATTRIBUTE_RE       = /(?:\A|\s)([A-Za-z_:][A-Za-z0-9_.:-]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+)))?/
    EXTERNAL_FORM_ACTION_RE = /\A(?:[A-Za-z][A-Za-z0-9+.-]*:|\/\/)/

    # Only an equality test is evidence the page handles POST; `<>` is the
    # opposite guard.
    POST_METHOD_RE  = /request\s*\.\s*servervariables\s*(?:\.\s*item\s*)?\(\s*"request_method"\s*\)\s*=\s*"post"/i
    CONTINUATION_RE = /_[ \t]*\r?\n/
    HTML_COMMENT_RE = /<!--[\s\S]*?-->/

    # Fragments that are included rather than requested. The include
    # graph below is the real filter; these catch the conventional cases
    # it can miss (a fragment nobody includes statically).
    INCLUDE_DIR_RE  = /\/(?:includes?|inc)\//i
    INCLUDE_NAME_RE = /\A(?:lib|partial)\./i

    @includes = {} of String => Array(String)
    @form_fields = {} of String => Array(String)
    FORM_CONTROL = /<(?:input|textarea|select)\b((?:[^"'<>]|"[^"]*"|'[^']*')*)>/i

    def analyze
      asp_files = get_files_by_extension(".asp")
      return @result if asp_files.empty?

      # Pass 1: every file reachable only via `#include` is a fragment,
      # not a route. QuickerSite alone would otherwise contribute 116
      # phantom endpoints, and the most-included fragments sit beside
      # genuine pages rather than in an `includes/` directory, so a
      # name-based rule cannot substitute for the graph.
      included = collect_include_targets(asp_files + get_files_by_extension(".inc") + get_files_by_extension(".asa"))

      routable = asp_files.reject { |path| fragment?(path, included) }

      parallel_analyze(routable) do |path|
        analyze_page(path)
      end

      @result
    end

    private def collect_include_targets(files : Array(String)) : Set(String)
      targets = Set(String).new
      files_by_key = files.to_h { |file| {include_target_key(file), file} }

      files.each do |path|
        content = read_file_content(path)
        next unless content.matches?(INCLUDE_CANDIDATE_RE)

        directory = File.dirname(path)
        base = configured_base_for(path)

        content.scan(INCLUDE_RE) do |match|
          reference = match[2].gsub('\\', '/').strip
          next if reference.empty?

          resolved =
            if match[1].downcase == "virtual"
              File.join(base, reference.lchop('/'))
            else
              File.join(directory, reference)
            end

          key = include_target_key(resolved)
          targets << key
          if child = files_by_key[key]?
            next unless configured_base_for(child) == base
            (@includes[path] ||= [] of String) << child
          end
        end
      rescue e
        logger.debug "Error collecting includes from #{path}: #{e}"
      end

      targets.each do |key|
        if file = files_by_key[key]?
          fields = included_form_fields(read_file_content(file))
          @form_fields[file] = fields unless fields.empty?
        end
      end
      targets
    end

    private def fragment?(path : String, included : Set(String)) : Bool
      # An IIS default document is served whether or not something also
      # includes it — QuickerSite's `index.asp` is a one-line include of
      # `default.asp`, and both answer requests.
      return false if DIRECTORY_INDEXES.includes?(File.basename(path).downcase)

      return true if included.includes?(include_target_key(path))

      # Scan-base-relative, never absolute: the directory the checkout
      # happens to live in must not decide whether its pages are
      # fragments.
      return true if base_relative_path(path).matches?(INCLUDE_DIR_RE)

      File.basename(path).matches?(INCLUDE_NAME_RE)
    end

    # IIS resolves include paths without case sensitivity, including on
    # Linux checkouts used for static analysis.
    private def include_target_key(path : String) : String
      Noir::PathScope.expand(path).downcase
    end

    # Some pages delegate both rendering and handling a form to a
    # nested include. Require both the control and its literal Form read:
    # shared library functions alone are not evidence of a submission.
    private def included_form_fields(raw : String) : Array(String)
      names = [] of String
      return names unless raw.matches?(FORM_TAG_RE)
      markup = raw.gsub(HTML_COMMENT_RE, " ").gsub(/<%.*?%>/m, " ")
      controls = Set(String).new
      markup.scan(FORM_TAG_RE) do |tag|
        next unless form_method_and_action(tag[1])[0].try(&.strip.downcase) == "post"
        start = tag.end(0)
        finish = markup.index(/<\/form\s*>/i, start) || next
        markup[start...finish].scan(FORM_CONTROL) do |control|
          html_attribute(control[1], "name").try { |name| controls << name.downcase }
        end
      end
      return names if controls.empty?
      code = strip_vbscript_comments(server_code(raw)).gsub(CONTINUATION_RE, " ")
      blanked = strip_vbscript_comments(code, blank_strings: true)
      code.scan(REQUEST_CALL_RE) do |match|
        next unless match[1]?.try(&.downcase) == "form" && (name = match[2]?)
        next unless controls.includes?(name.downcase)
        names << name if code.byte_at(match.byte_begin) == blanked.byte_at(match.byte_begin)
      end
      names.uniq
    end

    private def inherited_fields(path : String) : Array(Param)
      fields = [] of Param
      seen = Set{path}
      queue = @includes[path]?.try(&.dup) || return fields
      while child = queue.pop?
        next unless seen.add?(child)
        @form_fields[child]?.try(&.each { |name| fields << Param.new(name, "", "form") })
        @includes[child]?.try { |children| queue.concat(children) }
      end
      fields
    end

    private def analyze_page(path : String)
      raw = read_file_content(path)
      code = strip_vbscript_comments(server_code(raw)).gsub(CONTINUATION_RE, " ")
      code_without_strings = strip_vbscript_comments(code, blank_strings: true)

      query = [] of Param
      body = inherited_fields(path)
      cookies = [] of Param
      headers = [] of Param
      ambiguous = [] of String
      saw_form_read = !body.empty?
      request_reads = [] of Tuple(Int32, String?, String)
      request_variables = [] of Tuple(Int32, String?, String)

      code.scan(REQUEST_CALL_RE) do |match|
        next if code.byte_at(match.byte_begin) != code_without_strings.byte_at(match.byte_begin)

        collection = match[1]?.try(&.downcase)
        if literal = match[2]?
          name = vbscript_string_content(literal)
          request_reads << {match.byte_begin(0), collection, name} unless name.empty?
        elsif variable = match[3]?
          request_variables << {match.byte_begin(0), collection, variable.downcase}
        end
      end

      code.scan(WRAPPER_CALL_RE) do |match|
        next if code.byte_at(match.byte_begin) != code_without_strings.byte_at(match.byte_begin)

        if literal = match[1]?
          name = vbscript_string_content(literal)
          request_reads << {match.byte_begin(0), nil, name} unless name.empty?
        elsif variable = match[2]?
          request_variables << {match.byte_begin(0), nil, variable.downcase}
        end
      end

      request_variables.sort_by!(&.[0])
      request_reads.concat(variable_request_reads(code, code_without_strings, request_variables))
      request_reads.sort_by!(&.[0])

      request_reads.each do |read|
        name = read[2]
        case read[1]
        when "querystring" then query << Param.new(name, "", "query")
        when "form"
          body << Param.new(name, "", "form")
          saw_form_read = true
        when "cookies" then cookies << Param.new(name, "", "cookie")
        when "servervariables"
          header = http_header_name(name)
          headers << Param.new(header, "", "header") if header
        else
          # Bare `Request("x")` searches QueryString, Form, Cookies and
          # then ServerVariables. An `HTTP_`-prefixed key can only come
          # from the last of those, so it names an inbound header; the
          # rest are genuinely both query and form, so report them as
          # both rather than guessing.
          if header = http_header_name(name)
            headers << Param.new(header, "", "header")
          else
            ambiguous << name
          end
        end
      end

      saw_form_read ||= code_without_strings.matches?(FORM_COLLECTION_RE)

      if code_without_strings.matches?(BINARY_READ_RE)
        saw_form_read = true
        body.concat(json_body_params(code, code_without_strings))
      end

      ambiguous.each do |name|
        query << Param.new(name, "", "query")
        body << Param.new(name, "", "form")
      end

      details = Details.new(PathInfo.new(path))
      urls = request_paths(path)

      get_params = unique_params(query + cookies + headers)
      urls.each { |url| @result << Endpoint.new(url, "GET", get_params, details) }

      # A page is a POST target when it reads the form collection, when
      # a bare `Request(...)` read could resolve to it, or when it posts
      # to itself — the dominant Classic ASP shape, where one URL both
      # renders the form on GET and handles it on POST.
      posts = saw_form_read || ambiguous.present? || post_method_request?(code, code_without_strings) || self_posting_form?(raw, path)
      return unless posts

      # QueryString remains available on POST requests too. Keep query
      # params on both methods when this page handles form submissions.
      post_params = unique_params(body + query + cookies + headers)
      urls.each { |url| @result << Endpoint.new(url, "POST", post_params, details) }
    end

    # Resolve request reads that use a local string key instead of repeating
    # the literal at the call site. Bindings are updated in source order and
    # reset for each procedure so reassigned or out-of-scope names stay unknown.
    private def variable_request_reads(code : String, blanked : String, variables : Array(Tuple(Int32, String?, String))) : Array(Tuple(Int32, String?, String))
      reads = [] of Tuple(Int32, String?, String)
      return reads if variables.empty?

      page_bindings = {} of String => String
      bindings = page_bindings
      variable_index = 0

      blanked.scan(/[^:\r\n]+/) do |statement_match|
        statement = statement_match[0]
        if statement.matches?(PROCEDURE_START)
          bindings = {} of String => String
          next
        end
        if statement.matches?(PROCEDURE_END)
          bindings = page_bindings
          next
        end

        original = code.byte_slice(statement_match.byte_begin(0), statement.bytesize)
        statement_start = statement_match.byte_begin(0)
        statement_end = statement_start + statement.bytesize
        while variable_index < variables.size && variables[variable_index][0] < statement_end
          position, collection, key = variables[variable_index]
          variable_index += 1
          next if position < statement_start
          next unless name = bindings[key]?

          reads << {position, collection, name}
        end

        if assignment = original.match(REQUEST_KEY_ASSIGN_RE)
          variable, rhs = assignment[1].downcase, assignment[2].strip
          if literal = rhs.match(REQUEST_KEY_STRING_RE)
            bindings[variable] = vbscript_string_content(literal[1])
          elsif value = bindings[rhs.downcase]?
            bindings[variable] = value
          else
            bindings.delete(variable)
          end
        end
      end

      reads
    end

    # The method name and value are VBScript string literals, so the match
    # must run against `code`. A match whose first token was blanked is inside
    # a string and is only an example, not a request-method check.
    private def post_method_request?(code : String, code_without_strings : String) : Bool
      code.scan(POST_METHOD_RE) do |match|
        start = match.byte_begin(0)
        return true if code.byte_at(start) == code_without_strings.byte_at(start)
      end

      false
    end

    # First-level keys read off a JSON body, in first-seen order.
    #
    #   jsonText = BytesToStr(Request.BinaryRead(Request.TotalBytes))
    #   Set data = JSON.parse(jsonText)
    #   orderId = data.orderId
    #   email = data.customer.email   ' only `customer`
    #
    # Follow bindings in source order. Unrelated assignments kill the
    # binding, and a procedure has its own local names.
    private def json_body_params(code : String, blanked : String) : Array(Param)
      keys = [] of String
      seen = Set(String).new
      page_bindings = {} of String => BodyValue
      bindings = page_bindings

      # Colons and newlines delimit statements once literals are masked.
      blanked.scan(/[^:\r\n]+/) do |match|
        statement = match[0]
        if statement.matches?(PROCEDURE_START)
          bindings = {} of String => BodyValue
          next
        end
        if statement.matches?(PROCEDURE_END)
          bindings = page_bindings
          next
        end
        next if statement.matches?(/\A\s*rem(?:\s|\z)/i)

        original = code.byte_slice(match.byte_begin, statement.bytesize)
        collect_json_keys(original, statement, bindings, keys, seen) unless bindings.empty?

        if assignment = statement.match(ASSIGN_RE)
          name, rhs = assignment[1].downcase, assignment[2].strip
          if value = json_body_value(rhs, bindings)
            bindings[name] = value
          else
            bindings.delete(name)
          end
        end
      end

      keys.map { |name| Param.new(name, "", "json") }
    end

    private def json_body_value(rhs : String, bindings : Hash(String, BodyValue)) : BodyValue?
      if argument = single_call_argument(rhs, JSON_PARSE_RE)
        BodyValue::Parsed if raw_body_expression?(argument, bindings)
      elsif raw_body_expression?(rhs, bindings)
        BodyValue::Raw
      else
        bindings[rhs.downcase]?
      end
    end

    private def vbscript_string_content(value : String) : String
      value.includes?("\"\"") ? value.gsub("\"\"", "\"") : value
    end

    # The argument must be the whole value: `outbound.bytes`,
    # `remote(JSON.parse(...))` and `JSON.parse(...).customer` are not aliases.
    private def single_call_argument(expr : String, callee : Regex) : String?
      match = expr.match(callee)
      return unless match

      start = match.end(0)
      depth = 1
      expr[start..].each_char_with_index do |char, index|
        case char
        when '('
          depth += 1
        when ')'
          depth -= 1
          if depth == 0
            return unless expr[start + index + 1..].strip.empty?

            return expr[start, index].strip
          end
        when ','
          return if depth == 1
        end
      end
      nil
    end

    private def raw_body_expression?(expr : String, bindings : Hash(String, BodyValue)) : Bool
      while argument = single_call_argument(expr, BYTE_DECODER_RE)
        expr = argument
      end
      bindings[expr.downcase]? == BodyValue::Raw || single_call_argument(expr, BINARY_READ_CALL).try { |byte_count| !byte_count.blank? } == true
    end

    private def collect_json_keys(code : String, blanked : String, bindings : Hash(String, BodyValue), keys : Array(String), seen : Set(String))
      code.scan(JSON_KEY_RE) do |match|
        start = match.byte_begin
        next if code.byte_at(start) != blanked.byte_at(start)
        next unless bindings[match[1].downcase]? == BodyValue::Parsed

        head = blanked.byte_slice(0, start)
        next if head.rstrip.ends_with?('.')
        tail = blanked.byte_slice(match.byte_end)
        next if head.matches?(MEMBER_WRITE_RE) && tail.matches?(WRITE_SUFFIX_RE)
        next if match[3]?.try(&.downcase) == "set" && tail.starts_with?(' ')

        name = (match[2]? || match[3]? || match[4]? || match[5]?).to_s.gsub(%(""), %("))
        keys << name if !name.empty? && seen.add?(name)
      end
    end

    # `default.asp` / `index.asp` answer the bare directory URL too.
    private def request_paths(path : String) : Array(String)
      url = web_root_path(path, WEBROOT_MARKERS)
      return [url] unless DIRECTORY_INDEXES.includes?(File.basename(path).downcase)

      directory = url.rpartition('/').first
      directory = "" if directory.empty?
      [url, "#{directory}/"]
    end

    # True when a POST form on the page submits back to the page itself,
    # the dominant Classic ASP shape where one URL renders on GET and
    # handles the submission on POST. Forms without a method default to GET.
    private def self_posting_form?(raw : String, path : String) : Bool
      return false unless raw.matches?(FORM_TAG_RE)

      markup = raw.gsub(HTML_COMMENT_RE, " ")
      expected_paths = nil.as(Set(String)?)

      markup.scan(FORM_TAG_RE) do |match|
        method, action = form_method_and_action(match[1])
        next unless method.try(&.strip.downcase) == "post"

        # No action attribute at all posts to the current URL.
        return true unless action

        target = action.strip
        return true if target.empty? || target.starts_with?('#')
        next if target.matches?(EXTERNAL_FORM_ACTION_RE)

        target_path = target.split('?').first.split('#').first
        return true if target_path.empty?

        current_path = web_root_path(path, WEBROOT_MARKERS)
        resolved_path = target_path.starts_with?('/') ? target_path : File.join(File.dirname(current_path), target_path)
        paths = expected_paths ||= request_paths(path).map { |url| Noir::PathScope.expand(url).downcase }.to_set
        return true if paths.includes?(Noir::PathScope.expand(resolved_path).downcase)
      end

      false
    end

    private def form_method_and_action(attributes : String) : Tuple(String?, String?)
      method = nil.as(String?)
      action = nil.as(String?)
      method_seen = false
      action_seen = false

      attributes.scan(HTML_ATTRIBUTE_RE) do |match|
        value = match[2]? || match[3]? || match[4]?
        case match[1].downcase
        when "method"
          next if method_seen
          method = value
          method_seen = true
        when "action"
          next if action_seen
          action = value
          action_seen = true
        end
        return {method, action} if method_seen && action_seen
      end

      {method, action}
    end

    # Read an actual HTML attribute name rather than matching `action` or
    # `method` inside data-* and other longer attribute names.
    private def html_attribute(attributes : String, name : String) : String?
      attributes.scan(HTML_ATTRIBUTE_RE) do |match|
        next unless match[1].downcase == name

        return match[2]? || match[3]? || match[4]?
      end

      nil
    end

    # Blank everything that is not server-side code, keeping newlines.
    #
    # ASP interleaves code and HTML freely — a single physical line can
    # close a VBScript block, emit markup, open a loop and end with two
    # includes — so this cannot be line-oriented, and scanning the raw
    # file would let client-side JavaScript register as request reads.
    private def server_code(content : String) : String
      server_scripts = server_script_ranges(content)
      # A plain `.asp` page without server blocks is markup. Scanning that
      # markup as VBScript mistakes client-side examples for request reads.
      return "" unless content.includes?("<%") || server_scripts.present?

      # Delimiters and regex matches are byte-indexed, so scan the source
      # slice directly instead of allocating a Char array for the whole page.
      bytes = content.to_slice
      size = bytes.size
      code_ranges = [] of Tuple(Int32, Int32)

      index = 0
      while index < size - 1
        unless bytes[index] == '<'.ord && bytes[index + 1] == '%'.ord
          index += 1
          next
        end

        body_start = index + 2
        # `<%@ ... %>` is a page directive (language, codepage), not code.
        directive = body_start < size && bytes[body_start] == '@'.ord
        # `<%=` is Response.Write shorthand; its body is still VBScript.
        body_start += 1 if body_start < size && bytes[body_start] == '='.ord

        close = body_start
        while close < size - 1 && !(bytes[close] == '%'.ord && bytes[close + 1] == '>'.ord)
          close += 1
        end
        terminated = close < size - 1
        stop = terminated ? close : size

        code_ranges << {body_start, stop} unless directive
        index = terminated ? close + 2 : size
      end

      code_ranges.concat(server_scripts)

      # Store only the small set of code spans instead of a Bool per source
      # character. Percent blocks and server script blocks can overlap.
      code_ranges.sort_by! { |range| range[0] }
      merged_ranges = [] of Tuple(Int32, Int32)
      code_ranges.each do |range|
        if previous = merged_ranges.last?
          if range[0] <= previous[1]
            merged_ranges[-1] = {previous[0], Math.max(previous[1], range[1])}
          else
            merged_ranges << range
          end
        else
          merged_ranges << range
        end
      end

      String.build(size) do |io|
        range_index = 0
        position = 0
        while position < size
          while range_index < merged_ranges.size && position >= merged_ranges[range_index][1]
            range_index += 1
          end

          if range_index < merged_ranges.size && position >= merged_ranges[range_index][0]
            stop = merged_ranges[range_index][1]
            io.write(bytes[position, stop - position])
            position = stop
          else
            byte = bytes[position]
            io.write_byte(byte == '\n'.ord ? byte : ' '.ord.to_u8)
            position += 1
          end
        end
      end
    end

    private def server_script_ranges(content : String) : Array(Tuple(Int32, Int32))
      ranges = [] of Tuple(Int32, Int32)
      content.scan(SERVER_SCRIPT_TAG_RE) do |match|
        runat = html_attribute(match[1], "runat")
        next unless runat.try(&.strip.downcase) == "server"

        body_start = match.byte_end(0)
        close = SERVER_SCRIPT_CLOSE_RE.match_at_byte_index(content, body_start) || next
        ranges << {body_start, close.byte_begin(0)}
      end
      ranges
    end

    # Blank `'` comments. VBScript escapes a quote by doubling it and has
    # no backslash escape, so an apostrophe inside a string literal (very
    # common in emitted JavaScript) is not a comment — the scan has to be
    # string-aware or it truncates live code.
    #
    # `blank_strings` replaces those literals with spaces too, keeping every
    # index in place, so a JSON key mentioned only inside a string is not a
    # body field. A newline ends both a comment and a string: VBScript
    # literals do not span lines.
    private def strip_vbscript_comments(content : String, blank_strings : Bool = false) : String
      return content unless content.includes?('\'') || (blank_strings && content.includes?('"')) || content.matches?(REM_COMMENT_CANDIDATE_RE)

      bytes = content.to_slice
      in_string = false
      in_comment = false
      statement_start = true
      index = 0

      String.build(content.bytesize) do |io|
        while index < bytes.size
          byte = bytes[index]
          if byte == '\n'.ord
            in_comment = false
            in_string = false
            statement_start = true
            io.write_byte(byte)
            index += 1
            next
          end

          if in_comment
            io.write_byte(' '.ord.to_u8)
            index += 1
            next
          end

          if in_string
            if byte == '"'.ord
              in_string = false
              statement_start = false
            end
            io.write_byte(blank_strings ? ' '.ord.to_u8 : byte)
            index += 1
            next
          end

          case byte
          when '"'.ord
            in_string = true
            statement_start = false
            io.write_byte(blank_strings ? ' '.ord.to_u8 : byte)
          when '\''.ord
            in_comment = true
            io.write_byte(' '.ord.to_u8)
          else
            if statement_start && !ascii_whitespace_byte?(byte) && rem_comment_at?(bytes, index)
              in_comment = true
              io.write_byte(' '.ord.to_u8)
            else
              io.write_byte(byte)
              if byte == ':'.ord
                statement_start = true
              elsif !ascii_whitespace_byte?(byte)
                statement_start = false
              end
            end
          end
          index += 1
        end
      end
    end

    private def ascii_whitespace_byte?(byte : UInt8) : Bool
      byte == ' '.ord || (byte >= 0x09_u8 && byte <= 0x0D_u8)
    end

    private def rem_comment_at?(bytes : Slice(UInt8), index : Int32) : Bool
      return false if index + 3 > bytes.size
      return false unless (bytes[index] == 'r'.ord || bytes[index] == 'R'.ord) &&
                          (bytes[index + 1] == 'e'.ord || bytes[index + 1] == 'E'.ord) &&
                          (bytes[index + 2] == 'm'.ord || bytes[index + 2] == 'M'.ord)
      return true if index + 3 == bytes.size

      ascii_whitespace_byte?(bytes[index + 3])
    end
  end
end
