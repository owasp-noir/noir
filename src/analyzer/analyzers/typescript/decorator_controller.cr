require "../javascript/nestjs"

module Analyzer::Typescript
  # Decorator-controller frameworks that are not NestJS — tsoa,
  # routing-controllers, Ts.ED, inversify-express-utils. They share Nest's
  # model (a class decorator carries the prefix, method decorators carry the
  # verb and path, argument decorators carry the params), so they ride the
  # Nest parser and differ only in names. Each claims just the files that
  # import its package, which is what keeps them off each other's and Nest's
  # `@Controller` / `@Get`.
  #
  # Each subclass defines two constants:
  # - `IMPORT_RE`: `from 'pkg'` / `require('pkg')` for its package(s).
  # - `PARAMS`: argument decorator => {param type, name when the decorator
  #   has no string argument}. A nil name falls back to the argument's
  #   identifier: tsoa's `@Query() name?: string` is the query param `name`.
  abstract class DecoratorController < Analyzer::Javascript::Nestjs
    # `@Get('/')` under `@JsonController('/users')` registers `/users/`,
    # which Express (non-strict routing) also serves as `/users`; report
    # the bare form, as Midway does.
    def analyze
      strip_trailing_slashes(analyze_with_extensions(TYPESCRIPT_EXTENSIONS))
    end

    # Nest's `app.setGlobalPrefix` belongs to a Nest app, never to these;
    # each subclass reads its own framework's prefix, if it has one.
    private def extract_global_prefix_config(content : String, _path : String) : GlobalPrefixConfig?
      nil
    end

    # `{{ "#{@type}::X".id }}` is the concrete subclass's constant `X`: the
    # method body is expanded once per subclass.
    protected def owns_source?(content : String) : Bool
      content.matches?({{ "#{@type}::IMPORT_RE".id }})
    end

    # Most decorator analyzers do not have a source-level global prefix.
    # Frameworks that read one from a bootstrap file opt in explicitly.
    protected def global_prefix_source?(_content : String, _path : String) : Bool
      false
    end

    # Nest's DTO fields are not read here: each framework names its own
    # whole-object decorators (`@QueryParams`, `@BodyParams`).
    protected def reads_dto? : Bool
      false
    end

    private def extract_decorator_parameters(params : Array(Noir::TsDecoratorExtractor::Parameter), endpoint : Endpoint,
                                             dto_fields : DtoFields, uploaded_fields : Set(String))
      params.each_with_index do |param, index|
        param.decorators.each do |decorator|
          next unless param_decorator?(decorator)
          type, fallback = {{ "#{@type}::PARAMS".id }}[decorator.name]? || next
          next if {"UploadedFile", "UploadedFiles"}.includes?(decorator.name) && !uploaded_fields.empty?
          if fields = dto_fields[{index, decorator.name}]?
            fields.each do |field|
              field.param_type = type
              endpoint.push_param(field)
            end
            next
          end
          name = string_arg(decorator.args.first?) || fallback || param.name
          endpoint.push_param(Param.new(name, "", type)) if name
        end
      end
    end

    # First `key: 'value'` in a bootstrap file that `gate` matches — the
    # framework's server-wide route prefix.
    private def prefix_from_bootstrap(content : String, gate : Regex, key : Regex) : GlobalPrefixConfig?
      return unless content.matches?(gate)
      if match = content.match(key)
        GlobalPrefixConfig.new(match[2], [] of GlobalPrefixExclude)
      end
    end
  end
end
