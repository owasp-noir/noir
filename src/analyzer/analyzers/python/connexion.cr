require "./flask"
require "../../engines/spec_server_paths"
require "../../engines/specification_engine"
require "json"
require "yaml"

module Analyzer::Python
  # Connexion registers its routes from an OpenAPI document: each operation's
  # `operationId` names the Python function that serves it. The OAS analyzers
  # already report those routes with the fields the document declares, so this
  # one reads the function behind each operation and reports the request
  # fields it accepts at the same URL. The two rows then merge, and a field
  # the handler reads but the schema leaves out is no longer missed.
  #
  # Only a document an `add_api("openapi.yml")` call loads is read. Handlers
  # read the request the way Flask ones do (`connexion.request` is Flask's
  # request object under `FlaskApp`), plus the argument Connexion passes the
  # parsed request body in.
  class Connexion < Flask
    include Analyzer::Specification::ServerPaths
    analyzer_for "python_connexion"

    OAS3_KEYS       = [Noir::LocatorKeys::OAS3_JSON, Noir::LocatorKeys::OAS3_YAML]
    SWAGGER_KEYS    = [Noir::LocatorKeys::SWAGGER_JSON, Noir::LocatorKeys::SWAGGER_YAML]
    SPEC_METHODS    = %w[get post put delete patch options head]
    CONTROLLER_KEYS = %w[x-openapi-router-controller x-swagger-router-controller]
    FORM_CONTENT    = %w[application/x-www-form-urlencoded multipart/form-data]
    ADD_API_RE      = /\.add_api\(\s*[^)]*?["']([^"']+\.(?:ya?ml|json))["']/
    SPEC_DIR_RE     = /\bspecification_dir\s*=\s*(?:["']([^"']*)["'])?/
    HANDLER_RE      = /\A[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)+\z/
    SIGNATURE_END   = /\)\s*(?:->[^:]*)?:\s*(?:#.*)?\z/

    # The request-body argument of a handler and the param type of its keys.
    alias BodyArgument = Tuple(::String, ::String)

    # An `add_api` call: the directory of the file making it, the app's
    # `specification_dir` (nil when it is not a relative string literal) and
    # the document name.
    alias LoadedDocument = Tuple(::String, ::String?, ::String)

    @module_files = Hash(Tuple(::String, ::String), ::String?).new

    def analyze
      apps = loaded_documents
      return result if apps.empty?

      {OAS3_KEYS => false, SWAGGER_KEYS => true}.each do |keys, swagger|
        keys.each do |key|
          CodeLocator.instance.all(key).sort.each do |spec_path|
            next if Analyzer::Specification::SpecificationEngine.test_tree?(key, base_relative_path(spec_path))
            next unless app_dir = loading_app_dir(apps, spec_path)
            analyze_spec(spec_path, app_dir, swagger)
          rescue e
            # The OAS analyzer reports a document it cannot read.
            logger.debug { "Skipped #{spec_path} for Connexion handlers: #{e.message}" }
          end
        end
      end
      result
    end

    # Every `app.add_api("openapi.yml")` in a file that imports Connexion.
    private def loaded_documents : Array(LoadedDocument)
      documents = [] of LoadedDocument
      python_source_files.each do |path|
        source = fetch_file_content(path)
        next unless source.includes?("connexion") && source.includes?(".add_api(")
        lines = source.split("\n")
        docstrings = Helper.docstring_line_flags(lines)
        code = lines.map_with_index do |line, index|
          docstrings[index] ? "" : strip_python_comment(line)
        end.join("\n")
        next unless code.includes?("connexion") && code.includes?(".add_api(")
        spec_dir = ""
        if m = code.match(SPEC_DIR_RE)
          spec_dir = m[1]?.try { |dir| dir unless dir.starts_with?('/') }
        end
        code.scan(ADD_API_RE) { |call| documents << {File.dirname(path), spec_dir, call[1]} }
      end
      documents
    end

    # The directory of the app that loads `spec_path`. Connexion looks a
    # document up under the app's `specification_dir`, itself relative to the
    # app's file; when that directory is computed, a document of that name
    # anywhere below the app is taken, nearest app first.
    private def loading_app_dir(apps : Array(LoadedDocument), spec_path : ::String) : ::String?
      spec = Path.new(spec_path).normalize.to_s
      apps.select do |app_dir, spec_dir, name|
        if spec_dir
          Path.new(app_dir, spec_dir, name).normalize.to_s == spec
        else
          spec.starts_with?("#{Path.new(app_dir).normalize}/") && "/#{spec}".ends_with?("/#{name.lchop("./")}")
        end
      end.max_by? { |app_dir, _, _| shared_prefix_size(app_dir, spec_path) }.try(&.[0])
    end

    private def analyze_spec(spec_path : ::String, app_dir : ::String, swagger : Bool) : Nil
      root = parse_spec_document(spec_path)
      return unless paths = root["paths"]?.try(&.as_h?)
      base = swagger ? (root["basePath"]?.try(&.as_s?) || "") : document_base_path(root)

      paths.each do |path, path_item|
        next unless (route = path.as_s?) && (operations = path_item.as_h?)
        path_base = swagger ? base : scoped_base_path(operations[YAML::Any.new("servers")]?, base)
        operations.each do |method, operation|
          next unless (verb = method.as_s?) && SPEC_METHODS.includes?(verb.downcase)
          next unless (op = operation.as_h?) && (target = operation_target(op))
          # The same joins the OAS analyzers make, so the rows share a URL.
          url = swagger ? base + route : join_base_path(scoped_base_path(op[YAML::Any.new("servers")]?, path_base), route)
          body = swagger ? swagger_body_argument(op, operations) : body_argument(op)
          emit_operation(url, verb.upcase, app_dir, target, body)
        end
      end
    end

    # JSON is read as JSON so a document YAML would reject (tabs, duplicate
    # keys) still parses; both come back as `YAML::Any` for one walk.
    private def parse_spec_document(spec_path : ::String) : YAML::Any
      content = read_file_content(spec_path)
      return YAML.parse(content) unless spec_path.downcase.ends_with?(".json")
      YAML.parse(JSON.parse(content).to_yaml)
    end

    private def document_base_path(root : YAML::Any) : ::String
      return @url unless servers = root["servers"]?.try(&.as_a?)
      server_base_path(servers.compact_map { |server| server_url_yaml(server) if server.as_h? })
    end

    # `operationId: pkg.views.create`, or a bare `operationId: create` under
    # `x-openapi-router-controller: pkg.views`.
    private def operation_target(operation : Hash(YAML::Any, YAML::Any)) : ::String?
      operation_id = operation[YAML::Any.new("operationId")]?.try(&.as_s?)
      return if operation_id.nil? || operation_id.empty?
      controller = CONTROLLER_KEYS.each do |key|
        if value = operation[YAML::Any.new(key)]?.try(&.as_s?)
          break value
        end
      end
      target = controller ? "#{controller}.#{operation_id}" : operation_id
      target if target.matches?(HANDLER_RE)
    end

    # OpenAPI 3: the body arrives as `body` unless `x-body-name` renames it,
    # and its keys are JSON unless the operation only takes a form.
    private def body_argument(operation : Hash(YAML::Any, YAML::Any)) : BodyArgument?
      return unless request_body = operation[YAML::Any.new("requestBody")]?.try(&.as_h?)
      content = request_body[YAML::Any.new("content")]?.try(&.as_h?)
      name = request_body[YAML::Any.new("x-body-name")]?.try(&.as_s?)
      name ||= content.try(&.each_value.compact_map do |media|
        media.as_h?.try(&.[YAML::Any.new("schema")]?).try(&.as_h?).try(&.[YAML::Any.new("x-body-name")]?).try(&.as_s?)
      end.first?)
      types = content.try(&.keys.compact_map(&.as_s?)) || [] of ::String
      form_only = !types.empty? && types.all? { |type| FORM_CONTENT.includes?(type.split(';', 2).first.strip.downcase) }
      {name || "body", form_only ? "form" : "json"}
    end

    # Swagger 2: the body arrives under the name of the `in: body` parameter.
    # Form fields are separate arguments the document already lists.
    private def swagger_body_argument(operation : Hash(YAML::Any, YAML::Any),
                                      path_item : Hash(YAML::Any, YAML::Any)) : BodyArgument?
      [operation, path_item].each do |owner|
        owner[YAML::Any.new("parameters")]?.try(&.as_a?).try(&.each do |parameter|
          next unless parameter.as_h?.try(&.[YAML::Any.new("in")]?).try(&.as_s?) == "body"
          name = parameter[YAML::Any.new("name")]?.try(&.as_s?)
          return {name, "json"} if name && !name.empty?
        end)
      end
      nil
    end

    private def emit_operation(url : ::String, method : ::String, app_dir : ::String, target : ::String,
                               body : BodyArgument?) : Nil
      return unless handler = resolve_handler(app_dir, target)
      lines, def_index, handler_path = handler
      return unless codeblock = parse_code_block(lines[def_index..])
      codeblock_lines = codeblock.split("\n")

      params = handler_request_params(codeblock_lines, method, handler_path)
      params.concat(body_argument_params(codeblock_lines, body)) if body
      params.uniq! { |param| {param.name, param.param_type} }

      endpoint = Endpoint.new(url, method, params)
      endpoint.details = Details.new(PathInfo.new(handler_path, def_index + 1))
      endpoint.handler = handler_at(lines, def_index, handler_path)
      push_callees_from(endpoint, codeblock, def_index, handler_path,
        definition_base_path: python_base_path_for(handler_path),
        source: fetch_file_content(handler_path))
      result << endpoint
    end

    # Keys read off the body argument: `body["email"]`, `body.get("admin")`.
    private def body_argument_params(codeblock_lines : Array(::String), body : BodyArgument) : Array(Param)
      name, param_type = body
      params = [] of Param
      return params unless handler_signature(codeblock_lines).matches?(/[(,]\s*#{Regex.escape(name)}\s*[,):=]/)
      bracket_re, get_re = json_param_regexes(name)
      fold_python_continuations(codeblock_lines).each do |line|
        line.scan(bracket_re) { |m| params << Param.new(m[1], "", param_type) }
        line.scan(get_re) { |m| params << Param.new(m[1], "", param_type) }
      end
      params
    end

    # The `def` header, which a formatter may spread over several lines.
    private def handler_signature(codeblock_lines : Array(::String)) : ::String
      last = codeblock_lines.first(40).index(&.rstrip.matches?(SIGNATURE_END)) || 0
      codeblock_lines[0..last].join(" ")
    end

    # `pkg.views.create` is `create` in `pkg/views.py`; `pkg.views.Users.post`
    # is the `post` attribute of `Users` there. Returns the file's lines, the
    # 0-based `def` line and the file.
    private def resolve_handler(app_dir : ::String, target : ::String) : Tuple(Array(::String), Int32, ::String)?
      parts = target.split('.')
      name = parts.pop
      if file = module_file(app_dir, parts)
        lines = fetch_file_lines(file)
        # Not `find_function_def`: a method of that name earlier in the file
        # is not the module's function.
        if idx = lines.index(&.matches?(/\A(?:async\s+)?def\s+#{Regex.escape(name)}\s*\(/))
          return {lines, idx, file}
        end
      end
      return if parts.size < 2
      class_name = parts.pop
      return unless file = module_file(app_dir, parts)
      lines = fetch_file_lines(file)
      class_index = find_python_class_def(lines, class_name)
      return if class_index < 0 || lines[class_index][0]?.try(&.ascii_whitespace?)
      idx = find_class_method_def(lines, class_index, 0, name)
      {lines, idx, file} if idx >= 0
    end

    private def module_file(app_dir : ::String, parts : Array(::String)) : ::String?
      return if parts.empty?
      key = {app_dir, parts.join('.')}
      return @module_files[key] if @module_files.has_key?(key)
      @module_files[key] = find_module_file(app_dir, parts)
    end

    # The scanned source for dotted module `parts`. Connexion imports it from
    # wherever the app is started, which the sources don't say, so of several
    # files spelling the same module the one nearest the app wins, and none
    # does when two are equally near.
    private def find_module_file(app_dir : ::String, parts : Array(::String)) : ::String?
      suffixes = {"/#{parts.join('/')}.py", "/#{parts.join('/')}/__init__.py"}
      basenames = {"#{parts.last}.py", "__init__.py"}
      candidates = suffixes.zip(basenames).flat_map do |suffix, basename|
        get_files_by_basename(basename).select do |file|
          "/#{file}".ends_with?(suffix) && !base_relative_path(file).includes?("/site-packages/") && !python_test_path?(file)
        end
      end
      ranked = candidates.map { |file| {shared_prefix_size(app_dir, file), file} }.sort_by! { |shared, file| {-shared, file} }
      return if ranked.size > 1 && ranked[0][0] == ranked[1][0]
      ranked.first?.try(&.[1])
    end

    private def shared_prefix_size(left : ::String, right : ::String) : Int32
      left.split('/').zip?(right.split('/')).take_while { |a, b| a == b }.size
    end
  end
end
