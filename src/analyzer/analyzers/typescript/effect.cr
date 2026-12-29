require "../../engines/ts_contract_engine"

module Analyzer::Typescript
  # Effect HttpApi (`@effect/platform`, `effect/http-api`, `effect/unstable/httpapi`):
  #
  #   HttpApiGroup.make("users")
  #     .add(HttpApiEndpoint.get("findById", "/users/:id"))
  #     .add(HttpApiEndpoint.del("remove")`/users/${idParam}`)
  #     .prefix("/v1")
  #
  # `setPayload` / `setUrlParams` / `setHeaders` schemas and v4 request options become params.
  class Effect < TSContractEngine
    analyzer_for "ts_effect"

    # A parent API may contain only imports and .add calls. Link the
    # file summaries before finalizing endpoint paths and request fields.
    def analyze
      paths = get_files_by_extensions(DEFAULT_EXTENSIONS)
      files = ordered_scan_files(paths) do |path|
        content = read_file_content(path)
        next unless candidate?(content) || (content.includes?("HttpApi") && content.includes?("add") && content.includes?("./"))
        next if Noir::JSRouteExtractor.test_stub_only?(path, content)
        {path, Noir::TSContractExtractor.effect_file(content, path)}
      end.to_h
      manifests = if files.any? { |_, file| file.imports.any? { |local, (from, _)| from.starts_with?('@') && file.pending.has_key?(local) } }
                    get_files_by_basename("package.json")
                  else
                    [] of String
                  end
      project = Noir::TSContractExtractor::EffectProject.new(manifests, files, ->effect_source(String),
        ->(path : String, ex : Exception) { isolating_file_errors(path) { raise ex } },
        registered: ->walked_path?(String))
      ordered_scan_files(project.requested.keys) do |path|
        content = read_file_content(path)
        next unless content.includes?("Schema")
        next if Noir::JSRouteExtractor.test_stub_only?(path, content)
        {path, Noir::TSContractExtractor.effect_schema_exports(content, path, project.requested[path])}
      end.each { |path, schemas| project.register(path, schemas) }

      files.each do |path, file|
        file.finish.each { |route| @result << contract_endpoint(path, route) }
      end
      @result
    end

    private def effect_source(path : String) : String
      content = read_file_content(path)
      return content if path.ends_with?(".json")
      Noir::JSRouteExtractor.test_stub_only?(path, content) ? "" : content
    end

    # The module name is the marker; it is imported from the package root,
    # a subpath (`@effect/platform/HttpApiEndpoint`) or a local re-export.
    def candidate?(content : String) : Bool
      content.includes?("HttpApiEndpoint")
    end

    def routes(content : String, path : String) : Array(Noir::TSContractExtractor::Route)
      Noir::TSContractExtractor.effect(content, path)
    end
  end
end
