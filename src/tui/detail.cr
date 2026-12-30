require "../cli/inspect"

# Present only the declared request contract. A field's recorded value
# may be sensitive and is not evidence of its type or requiredness.
module Noir::TUI::Detail
  extend self

  def lines(endpoint : Endpoint) : Array(String)
    rows = ["#{endpoint.method} #{endpoint.url}"]
    tech = Noir::CLI::Inspect.technologies(endpoint)
    rows << "Tech: #{tech.join(", ")}" unless tech.empty?
    tags = endpoint.tags.map(&.name).uniq!
    rows << "Tags: #{tags.join(", ")}" unless tags.empty?

    rows << "" << "Request fields"
    rows << "  No parameters recorded." if endpoint.params.empty?
    endpoint.params.each { |param| field(rows, param, param.name) }

    rows << "" << "Source locations"
    sources = locations(endpoint)
    rows << "  No source locations recorded." if sources.empty?
    rows.concat(sources)
  end

  private def field(rows : Array(String), param : Param, name : String) : Nil
    required = case param.required
               when true  then "required"
               when false then "optional"
               else            "requiredness unknown"
               end
    rows << "  #{param.param_type} #{name}  |  #{type_name(param.schema)}  |  #{required}"
    nested(rows, param.schema, name)
  end

  private def type_name(schema : ParamSchema?) : String
    return "type unknown" unless schema
    type = schema.types.try(&.join(" | ")).presence || schema.data_type.presence || "type unknown"
    schema.nullable ? "#{type} | null" : type
  end

  private def nested(rows : Array(String), schema : ParamSchema?, name : String) : Nil
    return unless schema
    if (values = schema.enum_values) && !values.empty?
      rows << "    enum: #{values.join(", ", &.to_json)}"
    end
    schema.properties.try &.each { |child| field(rows, child, "#{name}.#{child.name}") }
    if item = schema.items
      rows << "    #{name}[]  |  #{type_name(item)}"
      nested(rows, item, "#{name}[]")
    end
  end

  private def locations(endpoint : Endpoint) : Array(String)
    rows = [] of String
    endpoint.details.code_paths.each do |source|
      next if source.path.empty?
      rows << "  #{location(source.path, source.line)}"
    end
    if handler = endpoint.handler
      add_handler(rows, handler.location)
      handler.other_locations.try &.each { |other| add_handler(rows, other) }
    end
    rows.uniq!
  end

  private def add_handler(rows : Array(String), handler : Handler::Location) : Nil
    if path = handler.path.presence
      rows << "  #{handler.name}  #{location(path, handler.line)}"
    end
    if path = handler.dispatch_path.presence
      rows << "  Dispatch  #{path}"
    end
  end

  private def location(path : String, line : Int32?) : String
    line && line > 0 ? "#{path}:#{line}" : path
  end
end
