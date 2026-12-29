require "./python_source_index"
require "../utils/url_path"

class Noir::PythonBentoML
  record API, path : String, handler : PythonSourceIndex::Declaration, keys : Array(String), task : Bool

  @index : PythonSourceIndex

  def initialize(source : String)
    @lines = source.lines
    @index = PythonSourceIndex.parse(source)
  end

  def apis : Array(API)
    result = [] of API
    services = {} of Int32 => String
    legacy = Set(Int32).new
    decorators = {} of Int32 => PythonSourceIndex::Call
    @index.calls.each do |call|
      next if call.branch.inactive?
      target = @index.import_target(call.callee, call.scope, call.row)
      if target == "bentoml.Service"
        legacy << call.start_byte
      elsif row = call.definition_row
        if target == "bentoml.service"
          services[row] = option(call, "path_prefix", "") || next
        elsif target.in?("bentoml.api", "bentoml.task")
          decorators[row] = call
        elsif call.name == "api" && !call.scope
          value = @index.visible_binding(call.receiver, nil, call.row)
          next unless value.is_a?(PythonSourceIndex::Assignment) && legacy.includes?(value.start_byte)
          next if value.conditional
          fn = @index.function_rows[row]? || next
          route = option(call, "route", fn.name) || next
          result << API.new(URLPath.absolute_join(route), fn, [] of String, false)
        end
      end
    end

    @index.classes.each do |cls|
      services[cls.row] = "" if bare(cls, "bentoml.service")
    end
    @index.functions.each do |fn|
      scope = fn.scope || next
      prefix = services[scope]? || next
      call = decorators[fn.row]?
      task = call ? @index.import_target(call.callee, scope, call.row) == "bentoml.task" : bare(fn, "bentoml.task")
      next unless task || call || bare(fn, "bentoml.api")
      fallback = fn.name == "__call__" ? "/" : fn.name
      route = option(call, "route", fallback) || next
      keys = call.try(&.keyword("input_spec")) ? [] of String : input_keys(fn)
      result << API.new(URLPath.absolute_join(prefix, route), fn, keys, task)
    end
    result
  end

  private def bare(decl, name) : Bool
    refs = @index.bare_decorators[decl.row]? || return false
    refs.any? { |ref| @index.import_target(ref, decl.scope, decl.row) == name }
  end

  private def option(call, name, fallback)
    return fallback unless call
    arg = call.args.find(&.keyword.==(name))
    return fallback if !arg || arg.value == "None"
    @index.string_argument(arg, call)
  end

  # A positional-only input is the root payload, without a JSON field name.
  private def input_keys(fn)
    header = @lines[fn.row..fn.body_row].join("\n")
    return [] of String if header.matches?(/,\s*\/\s*[,)]/)
    fn.params.compact_map do |param|
      next if param.name == "self" || param.name.starts_with?('*')
      if param.name.in?("ctx", "context")
        next if param.type.empty? || @index.import_target(param.type, fn.scope, fn.row) == "bentoml.Context"
      end
      param.name
    end
  end
end
