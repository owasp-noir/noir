module Analyzer::Python
  class FastAPI < PythonEngine
    PAGE_CUSTOMIZER = "fastapi_pagination.customization.CustomizedPage"
    OPTIONAL_PARAMS = "fastapi_pagination.customization.UseOptionalParams"
    # These options affect serialization, leaving request fields intact.
    PAGE_OUTPUT_OPTIONS = %w[
      fastapi_pagination.customization.UseQuotedCursor
      fastapi_pagination.customization.UseIncludeTotal
      fastapi_pagination.links.UseHeaderLinks
      fastapi_pagination.links.UseLimitOffsetHeaderLinks
      fastapi_pagination.links.UseLimitOffsetLinks
    ]

    # add_pagination installs a dependency per route, selected by the
    # response model. A shared handler can have several different pages.
    private def add_pagination_params(params, registration, syntax, return_type = "", wrapped_model = nil) : Nil
      scope, row = registration.scope, registration.row
      fields = [] of Param
      if wrapped_model && wrapped_model.first.in?("fastapi_pagination.add_pagination", "fastapi_pagination.api.add_pagination")
        model = wrapped_model.last
        if !model.generic || (model.generic == PAGE_CUSTOMIZER && (model.option == OPTIONAL_PARAMS || PAGE_OUTPUT_OPTIONS.includes?(model.option)))
          standard_page_fields(fields, model.name, "50", model.option == OPTIONAL_PARAMS)
        end
      end
      if dependencies = registration.args.find(&.keyword.==("dependencies"))
        syntax.calls.each do |call|
          next unless dependencies.start_byte <= call.start_byte < dependencies.start_byte + dependencies.value.bytesize
          next unless syntax.import_target(call.callee, scope, row).in?("fastapi_pagination.pagination_ctx", "fastapi_pagination.api.pagination_ctx")
          wrapper = call.parent.try { |i| syntax.calls[i]? } || next
          next unless syntax.import_target(wrapper.callee, scope, row) == "fastapi.Depends"
          next unless wrapper.argument(0, "dependency").try(&.start_byte) == call.start_byte
          next if call.argument(1, "params") || call.args.any?(&.kind.==("dictionary_splat"))
          page = call.argument(0, "page") || next
          pagination_fields(fields, page.value, syntax, scope, row)
        end
      end

      model = registration.keyword("response_model") || return_type
      if !model.empty? && model != "None" && pagination_enabled?(syntax, registration)
        pagination_fields(fields, model, syntax, scope, row)
      end
      fields.each do |field|
        params << field unless params.any? { |p| p.name == field.name && p.param_type == field.param_type }
      end
    end

    # An app also installs pagination on included routers. Follow a
    # single unconditional chain, stopping at rebinding or multiple owners.
    private def pagination_enabled?(syntax, registration) : Bool
      scope = registration.scope
      receiver, row = registration.receiver, registration.row
      8.times do
        binding = syntax.visible_binding(receiver, scope, row)
        return false unless binding.is_a?(Noir::PythonSourceIndex::Assignment)
        parent = nil
        syntax.calls.each do |call|
          next unless call.scope == scope && call.branch.always?
          next unless call.argument(0, "router").try(&.value) == receiver
          next unless syntax.visible_binding(receiver, scope, call.row) == binding
          if syntax.import_target(call.callee, scope, call.row).in?("fastapi_pagination.add_pagination", "fastapi_pagination.api.add_pagination")
            return true
          end
          next unless call.name == "include_router"
          return false if parent
          parent = call
        end
        return false unless parent
        receiver, row = parent.receiver, parent.row
      end
      false
    end

    private def pagination_fields(fields, model, syntax, scope, row) : Nil
      name = model.partition('[').first.strip
      size = "50"
      optional = false
      if binding = syntax.visible_binding(name, scope, row).as?(Noir::PythonSourceIndex::Assignment)
        return if binding.conditional
        scope, row = binding.scope, binding.row
        if binding.kind == "subscript"
          ctor, _, args = binding.value.partition('[')
          return unless syntax.import_target(ctor, scope, row) == PAGE_CUSTOMIZER
          options = split_python_top_level(args.rchop(']'), ',').map(&.strip).reject(&.empty?)
          name = options.shift?.try(&.partition('[').first.strip) || return
          options.each do |option|
            targets = syntax.imported_callees(option, scope, row) || return
            next if targets.all? { |target| PAGE_OUTPUT_OPTIONS.includes?(target) }
            if targets == [OPTIONAL_PARAMS]
              optional = true
            elsif targets == ["fastapi_pagination.customization.UseParamsFields"] && !optional
              match = option.match(/\A\w+\(\s*size\s*=\s*(\d+)\s*\)\z/) || return
              size = match[1]
            else
              return
            end
          end
        elsif binding.kind == "call"
          call = syntax.calls.find(&.start_byte.==(binding.start_byte)) || return
          return unless call.name == "with_custom_options" && call.args.size == 1 && call.keyword("str_cursor").in?("True", "False")
          name = call.receiver
        else
          return
        end
      end
      if target = syntax.import_target(name, scope, row)
        standard_page_fields(fields, target, size, optional)
      else
        custom_pagination_fields(fields, syntax, name, scope, row)
      end
    end

    private def standard_page_fields(fields, target, size, optional) : Nil
      case target
      when "fastapi_pagination.Page", "fastapi_pagination.default.Page", "fastapi_pagination.links.Page"
        fields << pagination_query("page", "1", optional) << pagination_query("size", size, optional)
      when "fastapi_pagination.LimitOffsetPage", "fastapi_pagination.limit_offset.LimitOffsetPage", "fastapi_pagination.links.LimitOffsetPage"
        fields << pagination_query("limit", "50", optional) << pagination_query("offset", "0", optional)
      when "fastapi_pagination.cursor.CursorPage"
        fields << pagination_query("cursor", "", optional, "string") << pagination_query("size", size, optional)
      end
    end

    # UseOptionalParams replaces even page 1 and offset 0 with None.
    private def pagination_query(name, value, optional, type = "integer") : Param
      field = Param.new(name, optional ? "" : value, "query")
      field.schema = ParamSchema.new(type, nullable: optional ? true : nil)
      field.required = false
      field
    end

    # The library replaces the dependency signature with the Pydantic
    # fields of the page's __params_type__. FastAPI markers keep their
    # location, including Body and Header on custom parameter classes.
    private def custom_pagination_fields(fields, syntax, name, scope, row) : Nil
      page = syntax.visible_binding(name, scope, row).as?(Noir::PythonSourceIndex::Declaration) || return
      return unless page.bases.any? { |base| syntax.import_target(base.partition('[').first, page.scope, page.row) == "fastapi_pagination.bases.AbstractPage" }
      ref = syntax.visible_binding("__params_type__", page.row, page.end_row + 1).as?(Noir::PythonSourceIndex::Assignment) || return
      return if ref.scope != page.row || ref.conditional
      model = syntax.visible_binding(ref.value, page.scope, ref.row).as?(Noir::PythonSourceIndex::Declaration) || return
      return unless model.bases.any? { |base| syntax.import_target(base, model.scope, model.row) == "pydantic.BaseModel" }
      syntax.fields.each do |field|
        next unless field.scope == model.row
        schema = fastapi_scalar_schema(field.type) || next
        location = "query"
        unless field.default.empty? || field.default.in?("...", "None", "True", "False") || field.default.to_f?
          case syntax.import_target(field.default.partition('(').first, model.row, field.row)
          when "fastapi.Body"   then location = "json"
          when "fastapi.Header" then location = "header"
          when "fastapi.Cookie" then location = "cookie"
          when "fastapi.Query", "pydantic.Field"
          else next
          end
        end
        param = FunctionParameter.new(field.name, field.type, field.default)
        wire = fastapi_wire_name(param, location, syntax, field.row)
        result = Param.new(wire, return_literal_value(field.default), location)
        result.schema = schema
        result.required = python_input_required(field.default)
        fields << result
      end
    end
  end
end
