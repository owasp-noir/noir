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

    MG_ROUTE_CALL_RE = /\bmg_(http_match_uri|register_http_endpoint|match|strn?cmp|strcasecmp|vcmp|vcasecmp|globmatch)\s*\(/
    ALL_ROUTE_RE     = /\b(?:mg_(http_match_uri|register_http_endpoint|match|strn?cmp|strcasecmp|vcmp|vcasecmp|globmatch)|(strn?(?:case)?cmp|memcmp))\s*\(/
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

        if c_kind
          # Standard C `strncmp(hm->uri.buf, "/api/", 5)` / `memcmp(hm->uri.ptr, ...)`:
          # require a member access (`->uri` / `.uri`) so unrelated `strcmp` calls are skipped.
          next unless raw_args.includes?("uri") && raw_args.matches?(URI_MEMBER_RE)
          args = Noir::TopLevelSplit.split(raw_args, ',', Noir::TopLevelSplit::Rules::CPP)
          next unless args.size >= 2 && args.first(2).any? { |arg| !arg.includes?('"') && arg.matches?(URI_MEMBER_RE) }
          literal = args.first(2).compact_map { |arg| Noir::CHttpSupport.string_value(arg, unit) }.first?
          url = Noir::CHttpSupport.route_path(literal) || next
          url += "*" if PREFIX_KINDS.includes?(c_kind) && !url.ends_with?('*')
          endpoints.concat Noir::CHttpSupport.compared_route(unit, path, url, call_start, close, include_callee)
          next
        end

        # Only comparisons against the request URI (`hm->uri`) are routes;
        # `mg_match` also matches MQTT topics and URLs.
        next unless mg_kind == "http_match_uri" || raw_args.includes?("uri")
        args = Noir::TopLevelSplit.split(raw_args, ',', Noir::TopLevelSplit::Rules::CPP)
        next unless mg_kind == "http_match_uri" || args.any? { |arg| !arg.includes?('"') && arg.matches?(/\buri\b/) }
        literal = args.compact_map { |arg| Noir::CHttpSupport.string_value(arg, unit) }.first?
        url = Noir::CHttpSupport.route_path(literal) || next
        url += "*" if mg_kind == "strncmp" && !url.ends_with?('*')
        endpoints.concat Noir::CHttpSupport.compared_route(unit, path, url, call_start, close, include_callee)
      end

      endpoints
    end
  end
end
