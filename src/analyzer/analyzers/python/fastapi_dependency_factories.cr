require "../../../miniparsers/python_dependency_factory"
require "../../../miniparsers/python_sqlalchemy_column"

module Analyzer::Python
  class FastAPI < PythonEngine
    private DEPENDENCY_FACTORY_RE = /\b(?:Depends|Security)\s*\(\s*(?:dependency\s*=\s*)?[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)?\s*\(/
    private alias FactoryIndex = Noir::PythonSourceIndex

    # One module can provide many dependencies to unrelated endpoints.
    # Reuse lines across signatures without retaining every project file.
    @factory_markers = Noir::PythonDependencyFactory::MarkerCache.new
    @dependency_sources = Hash(::String, Array(::String)).new

    private def dependency_lines(path : ::String, source : ::String) : Array(::String)
      @dependency_sources[path]? || Noir::ExtractionResultCache.store_capped(@dependency_sources, path, source.split('\n'), 8)
    end

    private def dependency_factory_params(expression, row, route_path, source, path, base_path, depth, *, side_effect : Bool = false, handler_name : ::String? = nil) : Array(Param)
      invocation = Noir::PythonDependencyFactory.invocation(expression) || return [] of Param
      caller = python_syntax(dependency_lines(path, source))
      return [] of Param unless caller.import_target(invocation.marker, nil, row).in?(
                                  "fastapi.Depends", "fastapi.Security", "fastapi.params.Depends", "fastapi.params.Security")

      caller_path, caller_source = path, source
      head, _, member = invocation.target.partition('.')
      binding = caller.visible_binding(head, nil, row)
      index = caller
      if binding.is_a?(FactoryIndex::Import) && binding.branch.always?
        file, kind = fastapi_import(head, path, source, base_path) || return [] of Param
        path = file
        source = read_file_content(file)
        index = python_syntax(dependency_lines(path, source))
        # A module exposes top-level functions. An imported class exposes
        # its own methods, even if a same-named function exists in its file.
        if kind == Noir::ImportGraph::Python::PackageType::FILE
          return [] of Param if member.empty?
          name = member
          member = ""
        else
          name = binding.target.rpartition('.').last
        end
        binding = index.visible_binding(name, nil, Int32::MAX)
      end
      return [] of Param unless binding.is_a?(FactoryIndex::Declaration)
      return [] of Param if invocation.method && !member.empty?
      if method = invocation.method || member.presence
        return [] of Param unless index.class_rows.has_key?(binding.row)
        owner = binding.row
        binding = index.visible_binding(method, owner, Int32::MAX)
        return [] of Param unless binding.is_a?(FactoryIndex::Declaration) && binding.scope == owner
      end
      return [] of Param unless index.function_rows.has_key?(binding.row)

      factory = binding
      lines = dependency_lines(path, source)
      resolver = Noir::PythonSQLAlchemyColumn::Resolver.new do |origin, code, symbol|
        route_definition(base_path, origin, code, symbol)
      end
      inferred = false
      column = Noir::PythonDependencyFactory::ColumnLookup.new do |reference, formal|
        missing = ->(field : ::String) do
          if formal && handler_name == field && invocation.marker.rpartition('.').last == "Depends" &&
             Noir::PythonSQLAlchemyColumn.typed_column?(index, factory, formal, lines)
            inferred = true
            field
          end
        end
        Noir::PythonSQLAlchemyColumn.resolve(reference, caller, row, caller_path, caller_source, resolver, missing)
      end
      bound = Noir::PythonDependencyFactory.bind(index, factory, invocation, caller, row, column, @factory_markers) || return [] of Param
      params = bound.params.map { |p| FunctionParameter.new(p.name, p.type, p.default) }
      imports = find_fastapi_imported_modules(base_path, path, source)
      fields = extract_fastapi_handler_params(lines, bound.row, route_path, source, imports, path,
        base_path, depth + 1, signature: params, wire_names: bound.aliases, side_effect: side_effect)
      if inferred
        evidence = Tag.new("conditional", "Query name inferred from matching handler and SQLAlchemy attribute without model source", "python_fastapi")
        fields.each { |field| field.add_tag(evidence) if field.param_type == "query" && field.name == handler_name }
      end
      fields
    end
  end
end
