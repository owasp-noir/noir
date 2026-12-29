require "../../engines/c_engine"

module Analyzer::C
  # Cesanta Mongoose. One event handler serves every request and routes by
  # comparing the URI inside it:
  #
  #     if (mg_match(hm->uri, mg_str("/api/login"), NULL)) { ... }   // 7.12+
  #     else if (mg_http_match_uri(hm, "/api/#")) { ... }            // 7.x
  #     if (mg_vcmp(&hm->uri, "/api/sum") == 0) { ... }               // 6.x
  #     mg_register_http_endpoint(c, "/api/v1/sum", handle_sum);       // 6.x
  #
  # The method comes from the same `if` condition, else from the branch
  # body, else GET. Params are read from the branch body and the same-file
  # helpers it calls.
  class Mongoose < CEngine
    analyzer_for "c_mongoose"

    MG_ROUTE_CALL_RE = /\bmg_(http_match_uri|register_http_endpoint|match|strn?(?:case)?cmp|vcmp|vcasecmp|globmatch)\s*\(/
    ALL_ROUTE_RE     = /\b(?:mg_(http_match_uri|register_http_endpoint|match|strn?(?:case)?cmp|vcmp|vcasecmp|globmatch)|(strn?(?:case)?cmp|memcmp))\s*\(/
    URI_MEMBER_RE    = /(?:\.|->)\s*uri\b/
    PREFIX_KINDS     = Set{"strncmp", "strncasecmp", "memcmp"}

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("mg_")
      has_mg = content.matches?(MG_ROUTE_CALL_RE)
      has_c_uri = content.includes?("uri") && content.includes?("cmp") && content.matches?(URI_MEMBER_RE)
      return [] of Endpoint unless has_mg || has_c_uri
      include_callee = callees_needed?
      unit = Noir::CHttpSupport.unit(content)
      source = unit.source
      endpoints = [] of Endpoint
      scan_re = has_c_uri ? ALL_ROUTE_RE : MG_ROUTE_CALL_RE

      Noir::CHttpSupport.each_code_match(source, scan_re) do |match|
        call_start = match.byte_begin(0)
        open_paren = match.byte_end(0) - 1
        close = Noir::CppCalleeExtractor.find_matching_delimiter(source, open_paren, '(', ')') || next
        raw_args = source.byte_slice(open_paren + 1, close - open_paren - 1)
        mg_kind = match[1]?
        c_kind = has_c_uri ? match[2]? : nil

        if mg_kind == "register_http_endpoint"
          args = Noir::TopLevelSplit.split(raw_args, ',', Noir::TopLevelSplit::Rules::CPP)
          url = Noir::CHttpSupport.route_path(Noir::CHttpSupport.string_value(args[1]?, unit)) || next
          line = Noir::CHttpSupport.line_of(unit, call_start)
          handler = Noir::CHttpSupport.handler_body(unit, args[2]?)
          endpoints.concat Noir::CHttpSupport.handler_route(unit, path, url, line, handler, include_callee)
          next
        end

        next unless mg_kind == "http_match_uri" || raw_args.includes?("uri")
        args = Noir::TopLevelSplit.split(raw_args, ',', Noir::TopLevelSplit::Rules::CPP)
        url = case mg_kind
              when "http_match_uri"
                Noir::CHttpSupport.route_path(Noir::CHttpSupport.string_value(args[1]?, unit))
              when "globmatch"
                # The four-argument form interleaves strings and lengths.
                operands = args.size == 4 ? [args[0], args[2]] : args
                Noir::CHttpSupport.comparison_path(operands, unit, /\buri\b/, false)
              else
                # Standard C comparisons need a member access, e.g. hm->uri.buf.
                uri = c_kind ? URI_MEMBER_RE : /\buri\b/
                Noir::CHttpSupport.comparison_path(args, unit, uri, PREFIX_KINDS.includes?(c_kind || mg_kind))
              end
        next unless url
        endpoints.concat Noir::CHttpSupport.compared_route(unit, path, url, call_start, close, include_callee)
      end

      endpoints
    end
  end
end
