require "../../engines/php_engine"

module Analyzer::Php
  class Hyperf < PhpEngine
    analyzer_for "php_hyperf"

    private record ClassRoutePrefix, path : String, body_start : Int32, body_end : Int32

    HTTP_MAPPING_ATTRIBUTES = {
      "GetMapping"     => "GET",
      "PostMapping"    => "POST",
      "PutMapping"     => "PUT",
      "PatchMapping"   => "PATCH",
      "DeleteMapping"  => "DELETE",
      "OptionsMapping" => "OPTIONS",
      "HeadMapping"    => "HEAD",
    }

    def analyze_file(path : String) : Array(Endpoint)
      endpoints = [] of Endpoint
      return endpoints unless path.ends_with?(".php")
      include_callee = callees_needed?

      content = read_file_content(path)
      if hyperf_relevant?(content)
        content = php_code(content)
        endpoints.concat(analyze_annotation_routes(content, path, include_callee))
        endpoints.concat(analyze_procedural_routes(content, "", path, include_callee))
      end

      endpoints
    end

    # Cheap pre-filter: avoids heavy regex work on PHP files that clearly
    # aren't part of a Hyperf project. Project-wide scans still feed unrelated
    # PHP through this analyzer.
    private def hyperf_relevant?(content : String) : Bool
      # `content.includes?("Hyperf\\HttpServer")` used to be ORed in here
      # too, but any string containing that substring necessarily contains
      # "Hyperf\\" — the check was dead weight, always scanning the whole
      # buffer a second time for a condition the first check already covers.
      content.includes?("Hyperf\\") ||
        !!content.match(/\bRouter::(?:get|post|put|patch|delete|options|head|addRoute|addGroup)\s*\(/i) ||
        !!content.match(/#\[\s*(?:AutoController|Controller|Get|Post|Put|Patch|Delete|Options|Head|RequestMapping)/)
    end

    # --- Annotation-based routes (PHP 8 attributes) ---------------------------

    private def analyze_annotation_routes(content : String, path : String, include_callee : Bool) : Array(Endpoint)
      endpoints = [] of Endpoint
      class_prefixes = extract_class_route_prefixes(content)

      offset = 0
      attribute_regex = /#\[\s*(GetMapping|PostMapping|PutMapping|PatchMapping|DeleteMapping|OptionsMapping|HeadMapping|RequestMapping)\s*\(([^)]*)\)\s*\]/m
      lexer = Noir::PhpLexer.new(content)

      while m = content.match(attribute_regex, offset)
        attr_text = m[0]
        attr_name = m[1]
        attr_args = m[2]

        attr_start = content.index(attr_text, offset)
        break unless attr_start
        offset = attr_start + attr_text.size
        next unless lexer.in_code?(attr_start)

        next if attribute_applies_to_class?(content, offset)

        route_path = extract_attribute_path(attr_args)
        next unless route_path

        methods =
          if attr_name == "RequestMapping"
            methods_from_request_mapping(attr_args)
          else
            [HTTP_MAPPING_ATTRIBUTES[attr_name]]
          end
        methods = ["GET"] if methods.empty?

        method_body = extract_php_method_body_after(content, attr_start)

        full_path = build_full_path(class_prefix_for_position(class_prefixes, attr_start), route_path)
        params = extract_brace_path_params(full_path)
        if method_body
          params.concat(extract_method_param_attributes(content, attr_start))
          params.concat(extract_method_params(method_body[0]))
        end
        params = dedup_params(params)

        details = Details.new(PathInfo.new(path))
        methods.each do |method|
          endpoint = Endpoint.new(full_path, method.upcase, params, details)
          attach_method_callees(endpoint, method_body, path) if include_callee
          endpoints << endpoint
        end
      end

      endpoints
    end

    private def extract_class_route_prefixes(content : String) : Array(ClassRoutePrefix)
      prefixes = [] of ClassRoutePrefix
      class_regex = /\bclass\s+\w+[^{]*\{/m
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content)
      offset = 0

      while class_match = offsets.match(class_regex, offset)
        class_start = offsets.begin(class_match)
        match_end = offsets.end(class_match)
        unless lexer.in_code?(class_start)
          offset = match_end
          next
        end

        brace_pos = match_end - 1
        class_end = lexer.matching_delimiter(brace_pos)
        if class_end
          prefix = controller_prefix_before_class(content, class_start)
          prefixes << ClassRoutePrefix.new(prefix, brace_pos + 1, class_end) if prefix
          offset = class_end + 1
        else
          offset = match_end
        end
      end

      prefixes
    end

    private def controller_prefix_before_class(content : String, class_start : Int32) : String?
      lookbehind_start = Math.max(0, class_start - 800)
      prelude = content[lookbehind_start...class_start]

      # php_code keeps docblocks, which may separate the attribute and class.
      if attr_match = prelude.match(/#\[\s*(?:AutoController|Controller)(?:\s*\(([^)]*)\))?\s*\]\s*(?:\/\*\*[\s\S]*?\*\/\s*)*(?:(?:final|abstract|readonly)\s+)*\z/m)
        return attr_match[1]?.try { |args| extract_attribute_path(args) } || ""
      end

      nil
    end

    private def attribute_applies_to_class?(content : String, attr_end : Int32) : Bool
      next_target = content.match(/\b(class|function|public\s+function|private\s+function|protected\s+function)\b/m, attr_end)
      return false unless next_target

      next_target[1] == "class"
    end

    private def class_prefix_for_position(prefixes : Array(ClassRoutePrefix), pos : Int32) : String
      prefix = prefixes.find { |class_prefix| pos >= class_prefix.body_start && pos < class_prefix.body_end }
      prefix ? prefix.path : ""
    end

    private def extract_attribute_path(args : String) : String?
      if m = args.match(/(?:^|[,(]\s*)path\s*[:=]\s*['"]([^'"]+)['"]/i)
        return m[1]
      end

      if m = args.match(/(?:^|[,(]\s*)prefix\s*[:=]\s*['"]([^'"]+)['"]/i)
        return m[1]
      end

      if m = args.match(/^\s*['"]([^'"]+)['"]/)
        return m[1]
      end

      nil
    end

    private def methods_from_request_mapping(args : String) : Array(String)
      methods = [] of String

      # methods: "GET,POST" or methods="GET, DELETE"
      if m = args.match(/methods\s*[:=]\s*['"]([^'"]+)['"]/i)
        m[1].split(",").each do |verb|
          v = verb.strip.upcase
          methods << v unless v.empty?
        end
        return methods
      end

      # methods: ["GET","POST"] / methods={"GET", "POST"}
      if m = args.match(/methods\s*[:=]\s*[\[\{]([^\]\}]+)[\]\}]/i)
        m[1].scan(/['"]([^'"]+)['"]/).each do |sub|
          methods << sub[1].upcase
        end
      end

      methods
    end

    # Parameters declared via #[RequestParam], #[RequestBody], #[Header],
    # #[Cookie] attributes attached to method arguments. Walk forward from
    # the mapping attribute to the next method body and pick up any param
    # attributes that appear in between.
    private def extract_method_param_attributes(content : String, attr_start : Int32) : Array(Param)
      params = [] of Param
      search_end = content.index('{', attr_start)
      return params unless search_end

      region = content[attr_start...search_end]

      param_attr_regex = /#\[\s*(RequestParam|RequestBody|Param|Header|Cookie)(?:\s*\(([^)]*)\))?\s*\]\s*[^,)]*?(?:\$(\w+))?/m
      region.scan(param_attr_regex) do |m|
        attr_name = m[1]
        attr_args = m[2]?
        var_name = m[3]?

        explicit_name = attr_args ? extract_attribute_name_value(attr_args) : nil
        name = explicit_name || var_name
        next unless name

        param_type =
          case attr_name
          when "RequestBody" then "form"
          when "Header"      then "header"
          when "Cookie"      then "cookie"
          else                    "query"
          end

        params << Param.new(name, "", param_type)
      end

      params
    end

    private def extract_attribute_name_value(args : String) : String?
      if m = args.match(/(?:^|[,(]\s*)name\s*[:=]\s*['"]([^'"]+)['"]/i)
        return m[1]
      end

      if m = args.match(/(?:^|[,(]\s*)key\s*[:=]\s*['"]([^'"]+)['"]/i)
        return m[1]
      end

      if m = args.match(/^\s*['"]([^'"]+)['"]/)
        return m[1]
      end

      nil
    end

    # --- Procedural routes (Router::get / Router::addGroup) -------------------

    private def analyze_procedural_routes(content : String,
                                          prefix : String,
                                          file_path : String,
                                          include_callee : Bool,
                                          php_mode : Bool = false) : Array(Endpoint)
      endpoints = [] of Endpoint
      details = Details.new(PathInfo.new(file_path))

      working_content = content

      # 1. Expand Router::addGroup('/prefix', function () { ... }) recursively.
      loop do
        info = find_group_call(working_content, php_mode)
        break unless info

        match_start, after_open_brace, body_end, close_end, group_prefix = info
        group_body = working_content[after_open_brace...body_end]
        new_prefix = build_full_path(prefix, group_prefix)
        endpoints.concat(analyze_procedural_routes(group_body, new_prefix, file_path, include_callee, true))

        replacement = "\n" * working_content[match_start...close_end].count('\n')
        working_content = working_content[0...match_start] + replacement + working_content[close_end..]
      end

      # 2. Router::get/post/...('/path', handler)
      verb_regex = /\bRouter::(get|post|put|patch|delete|options|head)\s*\(\s*['"]([^'"]+)['"]\s*,/i
      lexer = Noir::PhpLexer.new(working_content, php_mode: php_mode)
      offsets = Noir::CharOffsets.new(working_content)
      working_content.scan(verb_regex) do |m|
        next unless lexer.in_code?(offsets.char(m.byte_begin(0)))

        method = m[1].upcase
        route_path = m[2]
        full_path = build_full_path(prefix, route_path)
        params = extract_brace_path_params(full_path)
        endpoints << Endpoint.new(full_path, method, dedup_params(params), details.dup)
      end

      # 3. Router::addRoute(['GET','POST'], '/path', handler) — also matches
      #    Router::addRoute('GET', ...). The methods spec is captured up to
      #    the closing `]` / `}` or first comma for the string form.
      add_route_regex = /\bRouter::addRoute\s*\(\s*((?:\[[^\]]*\]|\{[^}]*\}|['"][^'"]*['"]))\s*,\s*['"]([^'"]+)['"]\s*,/i
      working_content.scan(add_route_regex) do |m|
        next unless lexer.in_code?(offsets.char(m.byte_begin(0)))

        methods = extract_add_route_methods(m[1])
        next if methods.empty?

        route_path = m[2]
        full_path = build_full_path(prefix, route_path)
        params = extract_brace_path_params(full_path)
        methods.each do |verb|
          endpoints << Endpoint.new(full_path, verb.upcase, dedup_params(params), details.dup)
        end
      end

      endpoints
    end

    private def extract_add_route_methods(spec : String) : Array(String)
      methods = [] of String
      stripped = spec.strip

      # Array form: ['GET','POST'] or ["GET","POST"]
      if stripped.starts_with?('[') || stripped.starts_with?('{')
        stripped.scan(/['"]([^'"]+)['"]/) do |m|
          methods << m[1].upcase
        end
        return methods
      end

      # Single string form: 'GET'
      if m = stripped.match(/['"]([^'"]+)['"]/)
        methods << m[1].upcase
      end

      methods
    end

    # Locate the first `Router::addGroup("/prefix", function() { ... })` call.
    private def find_group_call(content : String, php_mode : Bool = false) : Tuple(Int32, Int32, Int32, Int32, String)?
      regex = /\bRouter::addGroup\s*\(\s*['"]([^'"]+)['"]\s*,\s*(?:static\s+)?function\s*\([^)]*\)\s*(?:use\s*\([^)]*\)\s*)?(?::\s*[^{=]+)?\{/i
      offsets = Noir::CharOffsets.new(content)
      lexer = Noir::PhpLexer.new(content, php_mode: php_mode)
      pos = 0
      loop do
        m = offsets.match(regex, pos)
        return unless m
        match_start = offsets.begin(m)
        unless lexer.in_code?(match_start)
          pos = offsets.end(m)
          next
        end

        brace_pos = offsets.end(m) - 1
        body_end = find_matching_php_close_brace(content, brace_pos)
        unless body_end
          pos = offsets.end(m)
          next
        end

        close_end = body_end + 1
        while close_end < content.size && content[close_end].ascii_whitespace?
          close_end += 1
        end
        if close_end < content.size && content[close_end] == ')'
          close_end += 1
          close_end += 1 if close_end < content.size && content[close_end] == ';'
        end

        return {match_start, brace_pos + 1, body_end, close_end, m[1]}
      end
    end

    # --- Callees + method body param extraction -------------------------------

    private def extract_method_params(method_body : String) : Array(Param)
      params = [] of Param
      seen = Set(String).new

      patterns = [
        {/\$request->input\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "query"},
        {/\$request->query\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "query"},
        {/\$request->post\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "form"},
        {/\$request->json\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "json"},
        {/\$request->header\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "header"},
        {/\$request->cookie\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "cookie"},
        {/\$request->file\s*\(\s*['"]([^'"]+)['"]\s*(?:,\s*[^)]+)?\)/, "file"},
      ]

      patterns.each do |entry|
        pattern, type = entry
        method_body.scan(pattern) do |m|
          name = m[1]
          key = "#{type}:#{name}"
          next if seen.includes?(key)
          params << Param.new(name, "", type)
          seen.add(key)
        end
      end

      params
    end
  end
end
