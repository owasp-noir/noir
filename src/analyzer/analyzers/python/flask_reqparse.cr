require "../../../miniparsers/python_source_index"

module Analyzer::Python
  # Flask-RESTful and Flask-RESTX RequestParser registrations. Follow
  # assignments and calls in source order: aliases share their arguments,
  # copy() snapshots them, and parse_args() reads only the current set.
  module FlaskReqparse
    private alias ParserArgument = Tuple(::String, Array(::String))
    private alias ParserBindings = Hash(::String, Array(ParserArgument)?)

    REQPARSE_LOCATIONS = {"args" => "query", "form" => "form", "files" => "form", "json" => "json",
                          "headers" => "header", "cookies" => "cookie"}

    @reqparse_modules = Hash(::String, ParserBindings).new

    private def reqparse_params(syntax : Noir::PythonSourceIndex, path : ::String, method : ::String, params : Array(Param)) : Nil
      return unless syntax.calls.any?(&.name.==("parse_args"))
      bindings = ParserBindings.new
      handler = syntax.functions.first?
      handler.try &.params.each { |param| bindings[param.name] = nil }
      track_parsers(syntax, bindings, handler.try(&.row), path) do |arguments|
        arguments.each do |name, locations|
          if locations.empty?
            params << Param.new(name, "", method == "GET" ? "query" : "json")
          else
            locations.each do |location|
              type = location == "values" ? (method == "GET" ? "query" : "form") : REQPARSE_LOCATIONS[location]?
              params << Param.new(name, "", type) if type
            end
          end
        end
      end
    end

    # Handler-local changes must never mutate the module's cached parsers.
    # A nil entry records a local shadow, including an unrelated constructor.
    private def parser_for(bindings : ParserBindings, receiver : ::String, path : ::String?) : Array(ParserArgument)?
      bindings.fetch(receiver) do
        return unless path
        file, name = imported_declaration(path, receiver) || {path, receiver}
        parsers = @reqparse_modules[file] ||= begin
          definitions = ParserBindings.new
          track_parsers(python_syntax(fetch_file_lines(file)), definitions, nil, nil) { }
          definitions
        end
        bindings[receiver] = parsers[name]?.try(&.dup)
      end
    end

    private def track_parsers(syntax : Noir::PythonSourceIndex, bindings : ParserBindings, scope : Int32?, path : ::String?,
                              & : Array(ParserArgument) ->) : Nil
      constructor = nil.as(Noir::PythonSourceIndex::Call?)
      syntax.events.each do |event|
        case event.kind
        when .call?
          call = syntax.calls[event.index]
          # In __init__, the binding may be self.parser even though
          # the constructor's receiver is the reqparse module.
          if (target = call.binding) && parser_scope?(syntax, call.scope, scope, target, path)
            constructor = call
          end
          next if call.receiver.empty?
          next unless call.name.in?("add_argument", "parse_args") && parser_scope?(syntax, call.scope, scope, call.receiver, path)
          arguments = parser_for(bindings, call.receiver, path) || next
          if call.name == "parse_args"
            yield arguments if path
          elsif name = call.argument(0, "name").try(&.literal)
            location = call.args.find(&.keyword.==("location"))
            if location
              locations = location.literal.try { |value| [value] } || location.strings
              next if !locations || locations.empty?
            else
              locations = [] of ::String
            end
            arguments << {name, locations}
          end
        when .assignment?
          item = syntax.assignments[event.index]
          next unless parser_scope?(syntax, item.scope, scope, item.name, path)
          binding = if item.kind == "call" && (factory = constructor) && factory.binding == item.name
                      case factory.name
                      when "RequestParser"
                        [] of ParserArgument
                      when "parser"
                        [] of ParserArgument unless factory.receiver.empty?
                      when "copy"
                        parser_for(bindings, factory.receiver, path).try(&.dup)
                      end
                    elsif item.kind.in?("identifier", "attribute")
                      parser_for(bindings, item.receiver, path)
                    end
          constructor = nil
          if path || binding
            bindings[item.name] = binding
          else
            bindings.delete(item.name)
          end
        end
      end
    end

    private def parser_scope?(syntax : Noir::PythonSourceIndex, actual : Int32?, scope : Int32?, name : ::String, path : ::String?) : Bool
      return true if actual == scope
      return false if path || !actual || !name.starts_with?("self.")
      syntax.function_rows[actual]?.try(&.name) == "__init__"
    end
  end
end
