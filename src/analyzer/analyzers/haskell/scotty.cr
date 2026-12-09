require "../../../models/analyzer"
require "../../../miniparsers/haskell_callee_extractor"
require "set"

module Analyzer::Haskell
  class Scotty < Analyzer
    analyzer_for "haskell_scotty"

    HTTP_VERBS = {
      "get"     => "GET",
      "post"    => "POST",
      "put"     => "PUT",
      "patch"   => "PATCH",
      "delete"  => "DELETE",
      "options" => "OPTIONS",
      "head"    => "HEAD",
    }

    ROUTE_LINE_REGEX    = /^([ \t]*)(?:([A-Z][A-Za-z0-9_']*)\.)?(get|post|put|patch|delete|options|head)\s+(?:\(\s*(?:[A-Z][A-Za-z0-9_']*\.)?(?:capture|literal|regex)\s+)?"((?:[^"\\]|\\.)*)"\s*\)?(.*)$/
    ADDROUTE_LINE_REGEX = /^([ \t]*)(?:([A-Z][A-Za-z0-9_']*)\.)?addroute\s+([A-Z]+)\s+(?:\(\s*(?:[A-Z][A-Za-z0-9_']*\.)?(?:capture|literal|regex)\s+)?"((?:[^"\\]|\\.)*)"\s*\)?(.*)$/

    SCOTTY_CONTEXT_RE          = /^[ \t]*import\s+(?:qualified\s+)?Web\.Scotty(?:\.|\s|$)|\b(?:scotty|scottyApp|scottyOpts|scottyT|scottyAppT|scottyOptsT|ScottyM|ScottyT)\b/m
    SCOTTY_QUALIFIED_IMPORT_RE = /^[ \t]*import\s+qualified\s+Web\.Scotty(?:\.[A-Za-z0-9_']+)*\s+as\s+([A-Z][A-Za-z0-9_']*)\b/m
    SCOTTY_POST_QUAL_IMPORT_RE = /^[ \t]*import\s+Web\.Scotty(?:\.[A-Za-z0-9_']+)*\s+qualified\s+as\s+([A-Z][A-Za-z0-9_']*)\b/m

    QUERY_PARAM_REGEX = /(?<![A-Za-z0-9_'])(?:queryParam|queryParamMaybe|param)\s+"((?:[^"\\]|\\.)*)"/
    FORM_PARAM_REGEX  = /(?<![A-Za-z0-9_'])(?:formParam|formParamMaybe|formParams)\s+"((?:[^"\\]|\\.)*)"/
    PATH_PARAM_REGEX  = /(?<![A-Za-z0-9_'])(?:pathParam|pathParamMaybe|captureParam|captureParamMaybe)\s+"((?:[^"\\]|\\.)*)"/
    HEADER_REGEX      = /(?<![A-Za-z0-9_'])header\s+"((?:[^"\\]|\\.)*)"/

    FILES_ACTION_RE = /(?:<-|=<<)\s*(?:[A-Z][A-Za-z0-9_']*\.)?files(?![A-Za-z0-9_'])|(?<![A-Za-z0-9_'])(?:files\s*>>=|filesOpts(?![A-Za-z0-9_']))/

    alias HandlerBody = Noir::HaskellCalleeExtractor::FunctionBody
    alias HandlerKey = Tuple(String, String)
    alias HandlerBodies = Hash(HandlerKey, Array(HandlerBody))

    def analyze
      include_callee = callees_needed?
      prod_files = collect_production_files
      content_by_path = prod_files.to_h
      handler_bodies : HandlerBodies? = include_callee ? build_handler_bodies(prod_files) : nil

      prod_files.each do |path, content|
        next unless content.matches?(SCOTTY_CONTEXT_RE)

        qualifiers = scotty_import_qualifiers(content)
        handler_bodies = process_content(path, content, qualifiers, include_callee, handler_bodies, prod_files, content_by_path)
      end

      @result
    end

    private def haskell_files : Array(String)
      files = get_files_by_extension(".hs")
      lhs = get_files_by_extension(".lhs")
      return files if lhs.empty?
      files + lhs
    end

    private def collect_production_files : Array(Tuple(String, String))
      files = [] of Tuple(String, String)
      haskell_files.each do |path|
        next if file_role(path, Noir::FileRole::HASKELL_TEST_DIR).test?

        content = read_file_content(path)
        next if file_role(path, Noir::FileRole::HASKELL_TEST_FILE, Noir::FileRole::HASKELL_HSPEC_WAI, content: content).test?

        files << {path, content}
      end
      files
    end

    private def scotty_import_qualifiers(content : String) : Set(String)
      qualifiers = Set(String).new
      content.scan(SCOTTY_QUALIFIED_IMPORT_RE) { |m| qualifiers << m[1] }
      content.scan(SCOTTY_POST_QUAL_IMPORT_RE) { |m| qualifiers << m[1] }
      qualifiers
    end

    private def build_handler_bodies(prod_files : Array(Tuple(String, String))) : HandlerBodies
      handlers = HandlerBodies.new

      prod_files.each do |path, content|
        base_path = configured_base_for(path)
        Noir::HaskellCalleeExtractor.function_bodies(content, path).each do |body|
          key = handler_key(base_path, body[:name])
          (handlers[key] ||= [] of HandlerBody) << body
        end
      end

      handlers
    end

    private def handler_key(base_path : String, name : String) : HandlerKey
      {base_path, name}
    end

    private def process_content(source : String,
                                content : String,
                                qualifiers : Set(String),
                                include_callee : Bool,
                                handler_bodies : HandlerBodies?,
                                prod_files : Array(Tuple(String, String)),
                                content_by_path : Hash(String, String)) : HandlerBodies?
      cleaned = Helper.strip_haskell_comments(content)
      lines = cleaned.lines
      idx = 0

      while idx < lines.size
        line = lines[idx]
        route = match_route(line, qualifiers)
        if route
          method = route[:method]
          path_template = route[:path]
          indent = route[:indent]
          body_start_line = idx + 1
          body_first_line_rest = route[:rest]

          body_end_idx = find_block_end(lines, idx, indent)
          body_text = collect_body(body_first_line_rest, lines, idx + 1, body_end_idx)

          named_handler : HandlerBody? = nil
          if named = inline_handler_name(body_first_line_rest)
            handler_bodies ||= build_handler_bodies(prod_files)
            bodies = handler_bodies[handler_key(configured_base_for(source), named)]?
            named_handler = bodies.first if bodies && bodies.size == 1
          end

          url, path_params = build_url_and_params(path_template)
          param_source = if named_handler
                           "#{body_text}\n#{raw_handler_body(named_handler, content_by_path)}"
                         else
                           body_text
                         end
          handler_params = extract_handler_params(param_source, path_params, method)

          all_params = path_params + handler_params

          details = Details.new(PathInfo.new(source, body_start_line))
          endpoint = Endpoint.new(url, method, all_params, details)

          if include_callee
            attach_callees(endpoint, body_text, source, body_start_line, named_handler)
          end

          @result << endpoint

          idx = body_end_idx + 1
        else
          idx += 1
        end
      end

      handler_bodies
    end

    private def raw_handler_body(handler : HandlerBody, content_by_path : Hash(String, String)) : String
      raw = content_by_path[handler[:path]]?
      return "" unless raw

      cleaned_lines = Helper.strip_haskell_comments(raw).lines
      start_idx = handler[:start_line] - 1
      return "" if start_idx < 0 || start_idx >= cleaned_lines.size

      line_count = handler[:body].lines.size
      line_count = 1 if line_count < 1
      end_idx = Math.min(cleaned_lines.size - 1, start_idx + line_count - 1)
      cleaned_lines[start_idx..end_idx].join("\n")
    end

    private def match_route(line : String, qualifiers : Set(String)) : NamedTuple(indent: Int32, method: String, path: String, rest: String)?
      if m = line.match(ROUTE_LINE_REGEX)
        qualifier = m[2]?
        return if qualifier && !qualifiers.includes?(qualifier)

        verb = m[3].downcase
        method = HTTP_VERBS[verb]?
        return unless method
        return {
          indent: m[1].size,
          method: method,
          path:   m[4],
          rest:   m[5],
        }
      end

      if m = line.match(ADDROUTE_LINE_REGEX)
        qualifier = m[2]?
        return if qualifier && !qualifiers.includes?(qualifier)

        method = m[3].upcase
        return {
          indent: m[1].size,
          method: method,
          path:   m[4],
          rest:   m[5],
        }
      end

      nil
    end

    private def find_block_end(lines : Array(String), start_idx : Int32, indent : Int32) : Int32
      i = start_idx + 1
      while i < lines.size
        line = lines[i]
        stripped = line.strip
        unless stripped.empty?
          line_indent = leading_indent(line)
          break if line_indent <= indent
        end
        i += 1
      end
      i - 1
    end

    private def collect_body(first_rest : String, lines : Array(String), from : Int32, to_inclusive : Int32) : String
      parts = [] of String
      parts << first_rest
      i = from
      while i <= to_inclusive && i < lines.size
        parts << lines[i]
        i += 1
      end
      parts.join("\n")
    end

    private def leading_indent(line : String) : Int32
      count = 0
      line.each_byte do |b|
        break unless b == ' '.ord || b == '\t'.ord
        count += 1
      end
      count
    end

    private def build_url_and_params(path_template : String) : Tuple(String, Array(Param))
      params = [] of Param
      segments = path_template.split('/')
      rendered = [] of String

      segments.each do |segment|
        next if segment.empty?

        if segment.starts_with?(":")
          name = segment[1..]
          next if name.empty?
          rendered << ":#{name}"
          params << Param.new(name, "", "path")
        else
          rendered << segment
        end
      end

      url = rendered.empty? ? "/" : "/#{rendered.join("/")}"
      url = "/" + url unless url.starts_with?("/")
      {url, params}
    end

    private def extract_handler_params(body : String, path_params : Array(Param), method : String) : Array(Param)
      params = [] of Param
      seen = Set(Tuple(String, String)).new
      path_names = path_params.map(&.name).to_set

      body.scan(PATH_PARAM_REGEX) do |m|
        name = m[1]
        next if name.empty?
        next if path_names.includes?(name)
        next unless seen.add?({name, "path"})
        params << Param.new(name, "", "path")
      end

      body.scan(QUERY_PARAM_REGEX) do |m|
        name = m[1]
        next if name.empty?
        next if path_names.includes?(name)
        next unless seen.add?({name, "query"})
        params << Param.new(name, "", "query")
      end

      body.scan(FORM_PARAM_REGEX) do |m|
        name = m[1]
        next if name.empty?
        next unless seen.add?({name, "body"})
        params << Param.new(name, "", "body")
      end

      body.scan(HEADER_REGEX) do |m|
        name = m[1]
        next if name.empty?
        next unless seen.add?({name, "header"})
        params << Param.new(name, "", "header")
      end

      if mentions_token?(body, "jsonData")
        params << Param.new("body", "JSON", "body") if seen.add?({"body", "body"})
      end

      if !{"GET", "HEAD", "OPTIONS", "DELETE"}.includes?(method) && body.matches?(FILES_ACTION_RE)
        params << Param.new("files", "Multipart", "body") if seen.add?({"files", "body"})
      end

      params
    end

    # Crystal recompiles an interpolated regex literal on every evaluation
    # (a full PCRE2 JIT compile). The probed token set is fixed, so
    # precompile the matchers once at load time.
    TOKEN_PATTERNS = {
      "jsonData" => /(?<![A-Za-z0-9_'])jsonData(?![A-Za-z0-9_'])/,
    }

    private def mentions_token?(body : String, token : String) : Bool
      token_regex = TOKEN_PATTERNS[token]? || /(?<![A-Za-z0-9_'])#{Regex.escape(token)}(?![A-Za-z0-9_'])/
      !!body.match(token_regex)
    end

    private def attach_callees(endpoint : Endpoint,
                               body_text : String,
                               source : String,
                               body_start_line : Int32,
                               named_handler : HandlerBody?)
      callees = Noir::HaskellCalleeExtractor.callees_for_body(body_text, source, body_start_line)

      if named_handler
        callees.concat(Noir::HaskellCalleeExtractor.callees_for_body(named_handler[:body], named_handler[:path], named_handler[:start_line]))
      end

      Noir::HaskellCalleeExtractor.attach_to(endpoint, callees)
    end

    private def inline_handler_name(rest : String) : String?
      trimmed = rest.strip
      trimmed = trimmed[1..].strip if trimmed.starts_with?("$")
      return if trimmed.empty?
      return if trimmed.starts_with?("do")
      return if trimmed.starts_with?("(")

      m = trimmed.match(/\A([a-z_][A-Za-z0-9_']*)\s*$/)
      m ? m[1] : nil
    end
  end
end
