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
    INCLUDE_RE = /<!--\s*#include\s+(file|virtual)\s*=\s*["']([^"']+)["']\s*-->/i

    # Server code lives in `<% %>` / `<%= %>` or a `runat="server"`
    # script block; `<%@ %>` is a page directive, not code.
    SERVER_SCRIPT_RE = /(<script\b[^>]*\brunat\s*=\s*["']?server["']?[^>]*>)([\s\S]*?)(<\/script>)/i

    # Intrinsic collection reads. The key must be a double-quoted literal;
    # `Request("prefix" & id)` is runtime-built, so capturing `prefix`
    # would be wrong. Classic ASP collections also expose the same indexed
    # read through `.Item("x")`. Whitespace before `(` is common in real
    # form reads (`Request.Form ("x")`).
    REQUEST_RE = /\brequest\s*(?:\.\s*(form|querystring|cookies|servervariables)\s*)?(?:\.\s*item\s*)?\(\s*"([^"]*)"\s*\)/i

    # Framework wrappers that merge the collections. Without these a real
    # CMS loses most of its surface: QuickerSite routes nearly every
    # dynamic param through aspLite's `getRequest`.
    WRAPPER_RE = /\b(?:getRequest|Easp\s*\.\s*[GPR])\s*\(\s*"([^"]*)"\s*\)/i

    # `Request.TotalBytes` is only the length, but it is enough to know the
    # page handles a body. `Request.BinaryRead` is the body itself.
    BINARY_READ_RE   = /\brequest\s*\.\s*(?:binaryread|totalbytes)\b/i
    BINARY_READ_CALL = /\brequest\s*\.\s*binaryread\b/i

    # `Set data = JSON.parse(jsonText)`. The argument is read separately so
    # a chained `.customer` is not mistaken for the parsed object.
    JSON_PARSE_RE = /\bjson\s*\.\s*parse\s*\(/i
    # `Set data = ...` or `jsonText = ...`. `==` is not an assignment.
    ASSIGN_RE = /(?:\bset\s+)?([A-Za-z_]\w*)\s*=(?!=)\s*(.*)\z/i

    # json2.asp (the parser the Classic ASP webhook samples ship) writes a
    # property with `.set`. That call is not a key the page reads back.
    JSON_WRITE_MEMBER = "set"

    # `bytes -> BytesToStr(bytes) -> JSON.parse`. Real pages need two hops.
    JSON_BODY_TAINT_ROUNDS = 4

    # A form only makes *this* page a POST target when it submits back to
    # itself. Treating any `<form>` as a self-post gave every page hosting
    # a search or login box that posts to a dedicated handler a phantom
    # POST endpoint.
    FORM_TAG_RE    = /<form\b([^>]*)>/i
    FORM_ACTION_RE = /\baction\s*=\s*["']?([^"'\s>]*)/i

    # Only an equality test is evidence the page handles POST; `<>` is the
    # opposite guard.
    POST_METHOD_RE  = /request\s*\.\s*servervariables\s*(?:\.\s*item\s*)?\(\s*"request_method"\s*\)\s*=\s*"post"/i
    CONTINUATION_RE = /_[ \t]*\r?\n/

    # Fragments that are included rather than requested. The include
    # graph below is the real filter; these catch the conventional cases
    # it can miss (a fragment nobody includes statically).
    INCLUDE_DIR_RE  = /\/(?:includes?|inc)\//i
    INCLUDE_NAME_RE = /\A(?:lib|partial)\./i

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

      files.each do |path|
        content = read_file_content(path)
        next unless content.includes?("#include")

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

          targets << Noir::PathScope.expand(resolved)
        end
      rescue e
        logger.debug "Error collecting includes from #{path}: #{e}"
      end

      targets
    end

    private def fragment?(path : String, included : Set(String)) : Bool
      # An IIS default document is served whether or not something also
      # includes it — QuickerSite's `index.asp` is a one-line include of
      # `default.asp`, and both answer requests.
      return false if DIRECTORY_INDEXES.includes?(File.basename(path).downcase)

      return true if included.includes?(Noir::PathScope.expand(path))

      # Scan-base-relative, never absolute: the directory the checkout
      # happens to live in must not decide whether its pages are
      # fragments.
      return true if base_relative_path(path).matches?(INCLUDE_DIR_RE)

      File.basename(path).matches?(INCLUDE_NAME_RE)
    end

    private def analyze_page(path : String)
      raw = read_file_content(path)
      code = strip_vbscript_comments(server_code(raw)).gsub(CONTINUATION_RE, " ")

      query = [] of Param
      body = [] of Param
      cookies = [] of Param
      headers = [] of Param
      ambiguous = [] of String
      saw_form_read = false

      code.scan(REQUEST_RE) do |match|
        name = match[2]
        next if name.empty?

        case match[1]?.try(&.downcase)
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

      code.scan(WRAPPER_RE) do |match|
        ambiguous << match[1] unless match[1].empty?
      end

      saw_form_read ||= code.matches?(BINARY_READ_RE)

      # `Request.BinaryRead` + `JSON.parse` (json2.asp). The form collection
      # stays `form`; these keys are the JSON body. A page can read both,
      # which is how a webhook also accepts a form field.
      json_body_params(code).each do |param|
        body << param
        saw_form_read = true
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
      posts = saw_form_read || ambiguous.present? || code.matches?(POST_METHOD_RE) || self_posting_form?(raw, path)
      return unless posts

      # QueryString remains available on POST requests too. Keep query
      # params on both methods when this page handles form submissions.
      post_params = unique_params(body + query + cookies + headers)
      urls.each { |url| @result << Endpoint.new(url, "POST", post_params, details) }
    end

    # First-level keys read off a JSON body, in first-seen order.
    #
    #   jsonText = BytesToStr(Request.BinaryRead(Request.TotalBytes))
    #   Set data = JSON.parse(jsonText)
    #   orderId = data.orderId
    #   email = data.customer.email   ' only `customer`
    #
    # The body is followed through assignments to the variable `JSON.parse`
    # receives. Keys are the properties of *that* variable: a nested member,
    # `.set` (json2's writer) and `.keys()` are not body fields. `JSON.parse`
    # of anything else — an outbound `responseText`, a `"{}"` literal — is
    # not the request.
    private def json_body_params(code : String) : Array(Param)
      return [] of Param unless code.matches?(BINARY_READ_CALL)

      blanked = blank_vbscript_strings(code)
      raw = Set(String).new
      parsed = [] of String
      parsed_seen = Set(String).new

      JSON_BODY_TAINT_ROUNDS.times do
        changed = false
        each_vbscript_statement(blanked) do |statement|
          changed = true if note_json_assignment(statement, raw, parsed, parsed_seen)
        end
        break unless changed
      end

      keys = [] of String
      seen = Set(String).new
      parsed.each { |var| collect_json_keys(code, blanked, var, keys, seen) }
      keys.map { |name| Param.new(name, "", "json") }
    end

    # One assignment. `raw` holds downcased names of variables that carry
    # the body bytes or the decoded text. `parsed` is the variable that
    # received `JSON.parse` of that text, in source order.
    private def note_json_assignment(statement : String, raw : Set(String), parsed : Array(String), parsed_seen : Set(String)) : Bool
      match = statement.match(ASSIGN_RE)
      return false unless match

      lhs = match[1]
      rhs = match[2]
      if argument = json_parse_argument(rhs)
        return false unless body_expression?(argument, raw)
        return false unless parsed_seen.add?(lhs.downcase)

        parsed << lhs
        true
      elsif body_expression?(rhs, raw)
        raw.add?(lhs.downcase) != nil
      else
        false
      end
    end

    # The argument of a `JSON.parse(...)` that is the whole right-hand
    # side, or nil when the call is chained (`.customer`) or unclosed.
    private def json_parse_argument(rhs : String) : String?
      match = rhs.match(JSON_PARSE_RE)
      return unless match

      depth = 1
      index = match.end(0)
      while index < rhs.size
        case rhs[index]
        when '('
          depth += 1
        when ')'
          depth -= 1
          if depth == 0
            return unless rhs[index + 1..].strip.empty?

            return rhs[match.end(0)...index]
          end
        end
        index += 1
      end
    end

    # True when `expr` reads the request body: the `BinaryRead` call itself,
    # or a variable that holds it, and not a member of that variable
    # (`bytes.Read`).
    private def body_expression?(expr : String, raw : Set(String)) : Bool
      return true if expr.matches?(BINARY_READ_CALL)
      return false if raw.empty?

      names = raw.join('|') { |name| Regex.escape(name) }
      expr.matches?(Regex.new("\\b(?:#{names})\\b(?!\\s*\\.)", Regex::Options::IGNORE_CASE))
    end

    # `:` separates statements (`dim user : user = ...`). Strings are already
    # blanked, so a colon inside `"https://..."` is gone and does not split.
    private def each_vbscript_statement(code : String, &)
      code.each_line do |line|
        line.split(':').each do |statement|
          text = statement.strip
          yield text unless text.empty?
        end
      end
    end

    # `data.orderId`, `data.get("orderId")`, `data("orderId")`, `data["orderId"]`.
    # A call (`data.keys()`) is not a key. Scanning the original text keeps
    # the key's spelling; `blanked` is the same text with string literals
    # replaced by spaces, so a key mentioned only inside a string is skipped.
    private def collect_json_keys(code : String, blanked : String, var : String, keys : Array(String), seen : Set(String))
      pattern = Regex.new(
        "\\b#{Regex.escape(var)}\\s*(?:\\.\\s*get\\s*\\(\\s*[\"']([^\"']+)[\"']|\\.\\s*([A-Za-z_]\\w*)\\b(?!\\s*\\()|(?:\\(\\s*|\\[\\s*)[\"']([^\"']+)[\"']\\s*[\\)\\]])",
        Regex::Options::IGNORE_CASE,
      )
      code.scan(pattern) do |match|
        start = match.begin(0)
        next if code[start] != blanked[start]

        name = match[1]? || match[2]? || match[3]?
        next if name.nil? || name.empty?
        next if match[2]? && name.downcase == JSON_WRITE_MEMBER
        next unless seen.add?(name)

        keys << name
      end
    end

    # Replace VBScript string literals with spaces, keeping every index in
    # place. `""` inside a string is one escaped quote, not a closer. The
    # comment stripper has already blanked `'...'` comments, so a `"` is a
    # string and never an apostrophe.
    private def blank_vbscript_strings(code : String) : String
      return code unless code.includes?('"')

      chars = code.chars
      in_string = false
      index = 0
      while index < chars.size
        if chars[index] == '"'
          if in_string && chars[index + 1]? == '"'
            chars[index] = ' '
            chars[index + 1] = ' '
            index += 2
            next
          end
          in_string = !in_string
          chars[index] = ' '
        elsif in_string && chars[index] != '\n'
          chars[index] = ' '
        end
        index += 1
      end
      chars.join
    end

    # `default.asp` / `index.asp` answer the bare directory URL too.
    private def request_paths(path : String) : Array(String)
      url = web_root_path(path, WEBROOT_MARKERS)
      return [url] unless DIRECTORY_INDEXES.includes?(File.basename(path).downcase)

      directory = url.rpartition('/').first
      directory = "" if directory.empty?
      [url, "#{directory}/"]
    end

    # True when a `<form>` on the page submits back to the page itself,
    # the dominant Classic ASP shape where one URL renders on GET and
    # handles the submission on POST.
    private def self_posting_form?(raw : String, path : String) : Bool
      basename = File.basename(path).downcase

      raw.scan(FORM_TAG_RE) do |match|
        action = match[1].match(FORM_ACTION_RE)
        # No action attribute at all posts to the current URL.
        return true unless action

        target = action[1].strip
        return true if target.empty? || target == "#"

        target = target.split('?').first.split('#').first.split('/').last.downcase
        return true if target.empty? || target == basename
      end

      false
    end

    # Blank everything that is not server-side code, keeping newlines.
    #
    # ASP interleaves code and HTML freely — a single physical line can
    # close a VBScript block, emit markup, open a loop and end with two
    # includes — so this cannot be line-oriented, and scanning the raw
    # file would let client-side JavaScript register as request reads.
    private def server_code(content : String) : String
      # A plain `.asp` page without server blocks is markup. Scanning that
      # markup as VBScript mistakes client-side examples for request reads.
      return "" unless content.includes?("<%") || content.matches?(SERVER_SCRIPT_RE)

      chars = content.chars
      size = chars.size
      code_ranges = [] of Tuple(Int32, Int32)

      index = 0
      while index < size - 1
        unless chars[index] == '<' && chars[index + 1] == '%'
          index += 1
          next
        end

        body_start = index + 2
        # `<%@ ... %>` is a page directive (language, codepage), not code.
        directive = body_start < size && chars[body_start] == '@'
        # `<%=` is Response.Write shorthand; its body is still VBScript.
        body_start += 1 if body_start < size && chars[body_start] == '='

        close = body_start
        while close < size - 1 && !(chars[close] == '%' && chars[close + 1] == '>')
          close += 1
        end
        terminated = close < size - 1
        stop = terminated ? close : size

        code_ranges << {body_start, stop} unless directive
        index = terminated ? close + 2 : size
      end

      content.scan(SERVER_SCRIPT_RE) do |match|
        start = match.begin(2)
        stop = match.end(2)
        code_ranges << {start, stop} if start && stop
      end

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

      String.build do |io|
        range_index = 0
        chars.each_with_index do |char, position|
          while range_index < merged_ranges.size && position >= merged_ranges[range_index][1]
            range_index += 1
          end

          in_server_code =
            range_index < merged_ranges.size && position >= merged_ranges[range_index][0]

          io << (char == '\n' || in_server_code ? char : ' ')
        end
      end
    end

    # Blank `'` comments. VBScript escapes a quote by doubling it and has
    # no backslash escape, so an apostrophe inside a string literal (very
    # common in emitted JavaScript) is not a comment — the scan has to be
    # string-aware or it truncates live code.
    private def strip_vbscript_comments(content : String) : String
      return content unless content.includes?('\'')

      chars = content.chars
      in_string = false
      in_comment = false

      String.build do |io|
        chars.each do |char|
          if char == '\n'
            in_comment = false
            in_string = false
            io << char
            next
          end

          if in_comment
            io << ' '
            next
          end

          if in_string
            in_string = false if char == '"'
            io << char
            next
          end

          case char
          when '"'
            in_string = true
            io << char
          when '\''
            in_comment = true
            io << ' '
          else
            io << char
          end
        end
      end
    end
  end
end
