require "../../engines/specification_engine"
require "uri"

module Analyzer::Specification
  class Postman < SpecificationEngine
    analyzer_for "postman"

    PATH_SLOTS = {Noir::URLPath::COLON_DOTTED, Noir::URLPath::BRACE_DOTTED}

    # `{{var}}`, plus the `{{$guid}}` dynamic variables Postman generates.
    POSTMAN_VAR = /\{\{\s*\$?[A-Za-z0-9_.-]+\s*\}\}/

    private alias EnvironmentCandidates = Hash(String, Array(Tuple(String, String, String)))
    @environment_files_by_dir : Hash(String, Array(String))? = nil
    @environment_values_by_dir = {} of String => EnvironmentCandidates

    def analyze
      @environment_files_by_dir = nil
      @environment_values_by_dir.clear
      each_spec_file(Noir::LocatorKeys::POSTMAN_JSON) do |postman_file|
        content = read_file_content(postman_file)
        json_obj = parse_json_lenient(content)
        # The Postman API wraps a collection as `{"collection": {...}}`.
        json_obj = json_obj["collection"] if json_obj["collection"]?.try(&.as_h?)

        # Process items (requests) in the collection. Collection variables
        # override a sibling environment: the collection is the more specific
        # scope, which is what a collection `variable` already did on its own.
        if json_obj["item"]?
          variables = merge_variables(environment_variables(postman_file, collection_name(json_obj)), json_obj["variable"]?)
          process_items(json_obj["item"], postman_file, variables, "", json_obj["auth"]?)
        end
      end

      @result
    end

    private def process_items(items, source_path : String, variables : Hash(String, String), folder_path = "", inherited_auth : JSON::Any? = nil)
      item_array = items.as_a?
      return unless item_array

      item_array.each do |item|
        item_variables = merge_variables(variables, item["variable"]?)

        # Check if it's a folder (has nested items) or a request
        if item["item"]?
          # It's a folder, recurse into it. A folder may declare its own auth,
          # which overrides the collection/parent auth for everything beneath it.
          folder_name = item["name"]?.try(&.to_s) || ""
          new_path = folder_path.empty? ? folder_name : "#{folder_path}/#{folder_name}"
          folder_auth = item["auth"]? || inherited_auth
          process_items(item["item"], source_path, item_variables, new_path, folder_auth)
        elsif item["request"]?
          # It's a request, process it
          process_request(item, source_path, item_variables, inherited_auth)
        end
      rescue e
        @logger.debug "Exception processing item"
        @logger.debug_sub e
      end
    end

    private def process_request(item, source_path : String, variables : Hash(String, String), inherited_auth : JSON::Any? = nil)
      request = item["request"]

      if request_url = request.as_s?
        params = [] of Param
        resolved_url = resolve_vars(request_url, variables)
        url_path = extract_path_from_url(resolved_url)
        extract_query_params(resolved_url).each { |param| push_param_once(params, param) }
        Noir::URLPath.names(url_path, *PATH_SLOTS).uniq!.each { |name| push_param_once(params, Param.new(name, "", "path")) }
        apply_auth(inherited_auth, params)
        @result << Endpoint.new(url_path, "GET", params, Details.new(PathInfo.new(source_path))) unless url_path.empty?
        return
      end

      return unless request.as_h?

      # Get HTTP method
      method = request["method"]?.try(&.as_s?) || "GET"
      method = method.upcase
      method = "GET" if method.empty?

      # Get URL
      url_path = ""
      params = [] of Param

      if request["url"]?
        url_path = process_url(request["url"], variables, params)
      end

      # Extract headers
      if request["header"]?
        request["header"].as_a?.try &.each do |header|
          next if disabled?(header)

          if param_name = header["key"]?.try(&.as_s?)
            param_value = scalar_to_s(header["value"]?) || ""
            # Skip common headers that are not user-controllable
            unless param_name.downcase == "content-type"
              push_param_once(params, Param.new(param_name, param_value, "header"))
              extract_cookie_params(param_value).each { |param| push_param_once(params, param) } if param_name.downcase == "cookie"
            end
          end
        end
      end

      # Extract body parameters
      if request["body"]?
        body = request["body"]
        mode = body["mode"]?.try(&.to_s) || ""

        case mode
        when "raw"
          # Try to parse as JSON
          if body["raw"]?
            raw_content = scalar_to_s(body["raw"]?) || ""
            json_body_pairs(raw_content, POSTMAN_VAR).each do |key, value|
              push_param_once(params, Param.new(key, value, "json"))
            end
          end
        when "urlencoded"
          if body["urlencoded"]?
            body["urlencoded"].as_a?.try &.each do |form_param|
              next if disabled?(form_param)

              if param_name = form_param["key"]?.try(&.as_s?)
                param_value = scalar_to_s(form_param["value"]?) || ""
                push_param_once(params, Param.new(param_name, param_value, "form"))
              end
            end
          end
        when "formdata"
          if body["formdata"]?
            body["formdata"].as_a?.try &.each do |form_param|
              next if disabled?(form_param)

              if param_name = form_param["key"]?.try(&.as_s?)
                param_value = scalar_to_s(form_param["value"]?) || scalar_to_s(form_param["src"]?) || ""
                push_param_once(params, Param.new(param_name, param_value, "form"))
              end
            end
          end
        when "graphql"
          if graphql = body["graphql"]?
            if query = scalar_to_s(graphql["query"]?)
              push_param_once(params, Param.new("query", query, "json"))
            end

            if variables_raw = scalar_to_s(graphql["variables"]?)
              begin
                parsed_variables = parse_json_lenient(variables_raw)
                if variables_hash = parsed_variables.as_h?
                  variables_hash.each do |key, value|
                    push_param_once(params, Param.new(key, json_value_text(value), "json"))
                  end
                end
              rescue
                push_param_once(params, Param.new("variables", variables_raw, "json"))
              end
            end
          end
        end
      end

      # Authentication. A request-level `auth` block overrides any auth
      # inherited from the enclosing folder/collection.
      apply_auth(request["auth"]? || inherited_auth, params)

      # Create endpoint
      if !url_path.empty?
        @result << Endpoint.new(url_path, method, params, Details.new(PathInfo.new(source_path)))
      end
    rescue e
      @logger.debug "Exception processing request"
      @logger.debug_sub e
    end

    private def process_url(url : JSON::Any, variables : Hash(String, String), params : Array(Param)) : String
      if url_string = url.as_s?
        resolved_url = resolve_vars(url_string, variables)
        extract_query_params(resolved_url).each { |param| push_param_once(params, param) }
        url_path = extract_path_from_url(resolved_url)
        Noir::URLPath.names(url_path, *PATH_SLOTS).uniq!.each { |name| push_param_once(params, Param.new(name, "", "path")) }
        return url_path
      end

      return "" unless url.as_h?

      raw = resolve_vars(url["raw"]?.try(&.as_s?) || "", variables)
      url_path = ""

      if path_node = url["path"]?
        url_path = extract_path_from_path_node(path_node, variables)
        # `host: ["{{baseUrl}}"]` with baseUrl `http://h/v1` carries a base
        # path the `path` array leaves out; the raw/string form keeps it.
        unless url_path.empty?
          base = host_base_path(url["host"]?, variables)
          url_path = join_base_path(base, url_path) unless base.empty?
        end
      end
      url_path = extract_path_from_url(raw) if url_path.empty? && !raw.empty?

      if query_array = url["query"]?.try(&.as_a?)
        query_array.each do |query_param|
          next if disabled?(query_param)

          if param_name = query_param["key"]?.try(&.as_s?)
            param_value = scalar_to_s(query_param["value"]?) || ""
            push_param_once(params, Param.new(param_name, param_value, "query"))
          end
        end
      elsif !raw.empty?
        extract_query_params(raw).each { |param| push_param_once(params, param) }
      end

      if variable_array = url["variable"]?.try(&.as_a?)
        variable_array.each do |path_var|
          next if disabled?(path_var)

          if param_name = path_var["key"]?.try(&.as_s?)
            param_value = scalar_to_s(path_var["value"]?) || ""
            push_param_once(params, Param.new(param_name, param_value, "path"))
          end
        end
      end

      Noir::URLPath.names(url_path, *PATH_SLOTS).uniq!.each { |name| push_param_once(params, Param.new(name, "", "path")) }
      url_path
    end

    private def extract_path_from_url(url_string : String) : String
      stripped = url_string.strip
      return "" if stripped.empty?

      if stripped.matches?(ABSOLUTE_SERVER_URL)
        uri = parse_absolute_url(stripped)
        return "" unless uri
        return normalize_path(uri.path) unless uri.path.empty?
        return "/"
      end

      begin
        uri = URI.parse(stripped)
        # Only a rooted path is settled here. `URI.parse` hands a scheme-less
        # `{{baseUrl}}/health` or `host.com/get` back whole as its path, which
        # would keep the host as a segment and skip the host-aware code below.
        if (path = uri.path) && path.starts_with?('/')
          return normalize_path(path)
        end
      rescue e
        logger.debug "Failed to parse Postman URL '#{stripped}': #{e}"
      end

      if scheme_idx = stripped.index("://")
        rest = stripped[(scheme_idx + 3)..]
        slash_idx = rest.index("/")
        return "/" unless slash_idx

        return normalize_path(rest[slash_idx..])
      end

      pathish = Noir::URLPath.before_query_or_fragment(stripped)
      return normalize_path(pathish) if pathish.starts_with?("/")

      parts = pathish.split("/", 2)
      first = parts[0]
      if parts.size == 2
        return normalize_path("/#{parts[1]}") if host_like_segment?(first)
        return normalize_path(pathish)
      end

      return "" if unresolved_variable_segment?(first)
      host_like_segment?(first) ? "/" : normalize_path(pathish)
    end

    private def extract_path_from_path_node(path_node : JSON::Any, variables : Hash(String, String)) : String
      if path = path_node.as_s?
        return normalize_path(resolve_vars(path, variables))
      end

      segments = [] of String
      if path_array = path_node.as_a?
        path_array.each do |segment|
          value = scalar_to_s(segment) || segment.to_s
          resolve_vars(value, variables).split("/").each do |part|
            stripped = part.strip
            segments << stripped unless stripped.empty?
          end
        end
      end

      segments.empty? ? "" : normalize_path("/#{segments.join("/")}")
    end

    # The path part of a URL object's resolved `host`, "" when it has none.
    private def host_base_path(host_node : JSON::Any?, variables : Hash(String, String)) : String
      return "" unless host_node
      host = host_node.as_s? || host_node.as_a?.try(&.map { |s| scalar_to_s(s) || "" }.join(".")) || ""
      host = resolve_vars(host, variables)
      return "" unless host.includes?('/')
      path = extract_path_from_url(host)
      path == "/" ? "" : path.rstrip('/')
    end

    private def extract_query_params(url_string : String) : Array(Param)
      params = [] of Param
      query_idx = url_string.index("?")
      return params unless query_idx

      fragment_idx = url_string.index("#")
      return params if fragment_idx && fragment_idx < query_idx
      query = fragment_idx ? url_string[(query_idx + 1)...fragment_idx] : url_string[(query_idx + 1)..]
      return params if query.empty?

      begin
        URI::Params.parse(query).each do |key, value|
          params << Param.new(key, value, "query") unless key.empty?
        end
      rescue e
        logger.debug "Failed to parse Postman query params from '#{url_string}': #{e}"
      end
      params
    end

    private def extract_cookie_params(header_value : String) : Array(Param)
      params = [] of Param
      header_value.split(";").each do |part|
        key_value = part.split("=", 2)
        name = key_value[0].strip
        next if name.empty?

        value = key_value.size == 2 ? key_value[1].strip : ""
        params << Param.new(name, value, "cookie")
      end
      params
    end

    private def normalize_path(path : String) : String
      stripped = Noir::URLPath.before_query_or_fragment(path.strip)
      return "" if stripped.empty?

      # The optional `$` covers Postman dynamic variables such as `{{$guid}}`
      # or `{{$randomInt}}`, which are runtime-generated path segments and
      # should be treated as path parameters rather than left literal.
      normalized = stripped.gsub(/\{\{\s*\$?([A-Za-z0-9_.-]+)\s*\}\}/) do
        ":#{$1.split(".").last}"
      end
      Noir::URLPath.normalize(normalized, Noir::URLPath::BRACE_DOTTED, replacement: ":\\1")
    end

    private def host_like_segment?(segment : String) : Bool
      return true if unresolved_variable_segment?(segment)
      downcased = segment.downcase
      downcased == "localhost" || segment.includes?(".") || segment.includes?(":")
    end

    private def unresolved_variable_segment?(segment : String) : Bool
      segment.matches?(/\A\{\{\s*[^}]+\s*\}\}\z/)
    end

    # Surfaces authentication as request parameters so that auth-bearing
    # endpoints are not under-reported. Mirrors the Insomnia analyzer:
    # api keys become header/query params, token-based schemes become an
    # `Authorization` header. `noauth` explicitly clears inherited auth.
    private def apply_auth(auth : JSON::Any?, params : Array(Param))
      return unless auth
      return unless auth.as_h?

      type = (auth["type"]?.try(&.as_s?) || "").downcase
      return if type.empty? || type == "noauth"

      fields = postman_auth_fields(auth, type)
      case type
      when "apikey"
        name = fields["key"]? || ""
        value = fields["value"]? || ""
        location = (fields["in"]? || "header").downcase == "query" ? "query" : "header"
        push_param_once(params, Param.new(name, value, location))
      when "bearer"
        token = fields["token"]? || ""
        auth_value = token.empty? ? "" : "Bearer #{token}"
        push_param_once(params, Param.new("Authorization", auth_value, "header"))
      when "basic", "digest", "oauth1", "oauth2", "hawk", "ntlm", "awsv4", "edgegrid", "jwt", "akamai"
        push_param_once(params, Param.new("Authorization", "", "header"))
      end
    end

    # Postman serializes the auth parameters either as an array of
    # `{key, value}` entries (v2.1) or as a plain object (v2.0). Normalize
    # both into a flat string map.
    private def postman_auth_fields(auth : JSON::Any, type : String) : Hash(String, String)
      fields = {} of String => String
      node = auth[type]?
      return fields unless node

      if entries = node.as_a?
        entries.each do |entry|
          next unless key = entry["key"]?.try(&.as_s?)
          if value = scalar_to_s(entry["value"]?)
            fields[key] = value
          end
        end
      elsif hash = node.as_h?
        hash.each do |key, value|
          if str = scalar_to_s(value)
            fields[key] = str
          end
        end
      end

      fields
    end

    private def collection_name(json_obj : JSON::Any) : String
      json_obj["info"]?.try(&.as_h?).try(&.["name"]?).try(&.as_s?) || ""
    end

    # Sibling `*.postman_environment.json` files. The detector does not
    # register them as collections (`info.schema` / `info._postman_id`).
    # The scan's file index is the directory listing: `Dir.glob` here would
    # walk past `--exclude-path`.
    private def environment_variables(collection_path : String, collection_name : String) : Hash(String, String)
      dir = File.expand_path(File.dirname(collection_path))
      chosen = {} of String => String
      values_for = @environment_values_by_dir[dir] ||= begin
        values = EnvironmentCandidates.new
        if files = environment_files_by_dir[dir]?
          files.each do |path|
            env = read_environment(path)
            next unless env
            env_name, env_values = env
            env_values.each do |key, value|
              (values[key] ||= [] of Tuple(String, String, String)) << {File.basename(path), env_name, value}
            end
          end
        end
        values
      end

      values_for.each do |key, entries|
        distinct = entries.map { |entry| entry[2] }.uniq!
        if distinct.size == 1
          chosen[key] = distinct[0]
        else
          named = entries.select { |entry| !collection_name.empty? && entry[1] == collection_name }
          pool = named.empty? ? entries : named
          chosen[key] = pool.min_by { |entry| entry[0] }[2]
        end
      end
      chosen
    end

    private def environment_files_by_dir : Hash(String, Array(String))
      @environment_files_by_dir ||= begin
        index = {} of String => Array(String)
        get_files_by_extension(".json").each do |path|
          next unless File.basename(path).ends_with?(".postman_environment.json")
          dir = File.expand_path(File.dirname(path))
          (index[dir] ||= [] of String) << path
        end
        index.each_value { |files| files.sort_by! { |path| File.basename(path) } }
        index
      end
    end

    # Nil when the file is not an environment document, so one bad sibling
    # does not drop the collection.
    private def read_environment(path : String) : Tuple(String, Hash(String, String))?
      json = parse_json_lenient(read_file_content(path))
      return unless json.as_h?
      name = json["name"]?.try(&.as_s?) || ""
      values = {} of String => String
      if list = json["values"]?.try(&.as_a?)
        list.each do |entry|
          next unless entry.as_h?
          next unless environment_value_enabled?(entry)
          key = entry["key"]?.try(&.as_s?)
          next unless key
          if value = scalar_to_s(entry["value"]?)
            values[key] = value
          end
        end
      end
      {name, values}
    rescue
      nil
    end

    private def environment_value_enabled?(entry : JSON::Any) : Bool
      return false if disabled?(entry)
      enabled = entry["enabled"]?
      return true unless enabled
      enabled.as_bool? != false && enabled.as_s? != "false"
    end

    private def collect_variables(node : JSON::Any?) : Hash(String, String)
      variables = {} of String => String
      return variables unless node
      variable_array = node.as_a?
      return variables unless variable_array

      variable_array.each do |variable|
        next if disabled?(variable)

        key = variable["key"]?.try(&.as_s?) || variable["name"]?.try(&.as_s?)
        next unless key

        value = scalar_to_s(variable["value"]?) || scalar_to_s(variable["initialValue"]?)
        # An empty value (`ownerId: ""`) is a placeholder the user fills in per
        # run, not a substitution: resolving it would delete the path segment.
        variables[key] = value if value && !value.empty?
      end

      variables
    end

    private def merge_variables(parent : Hash(String, String), node : JSON::Any?) : Hash(String, String)
      merged = parent.dup
      collect_variables(node).each do |key, value|
        merged[key] = value
      end
      merged
    end

    private def resolve_vars(input : String, variables : Hash(String, String)) : String
      return input if input.empty? || variables.empty?

      resolved = input
      3.times do
        previous = resolved
        resolved = resolved.gsub(/\{\{\s*([A-Za-z0-9_.-]+)\s*\}\}/) do |match|
          name = $1
          variables.fetch(name, variables.fetch(name.split(".").last, match))
        end
        break if resolved == previous
      end
      resolved
    end

    private def scalar_to_s(value : JSON::Any?) : String?
      return unless value
      return value.as_s if value.as_s?
      return value.to_s if value.as_i64? || value.as_f? || value.as_bool?
      nil
    end

    private def disabled?(node : JSON::Any) : Bool
      disabled = node["disabled"]?
      return false unless disabled
      disabled.as_bool? == true || disabled.as_s? == "true"
    end
  end
end
