require "./python_source_index"
require "../utils/url_path"
require "../utils/url_path/route_patterns"

class Noir::PythonNiceGUI
  record Route, path : String, method : String, row : Int32, query : Array(String), handler : PythonSourceIndex::Declaration?
  METHODS  = %w[get post put patch delete options head]
  ELEMENTS = %w[label button input markdown html image row column card table select checkbox link]

  def initialize(@index : PythonSourceIndex)
  end

  def routes : Array(Route)
    result = [] of Route
    mounts = router_mounts
    element = false
    run = nil
    @index.calls.each do |call|
      next if call.branch.inactive?
      target = @index.import_target(call.callee, call.scope, call.row)
      if target == "nicegui.ui.run"
        run = call
      elsif !call.scope && (widget = target.try(&.lchop?("nicegui.ui."))) && ELEMENTS.includes?(widget)
        element = true
      end
      row = call.definition_row || next
      fn = @index.function_rows[row]? || next
      arg = call.argument(0, "path") || next
      page = target == "nicegui.ui.page" || call.name == "page"
      next unless page || METHODS.includes?(call.name)
      prefixes = if page ? target == "nicegui.ui.page" : target == "nicegui.app.#{call.name}"
                   [""]
                 else
                   router = binding(call.receiver, call) || next
                   mounts[router]? || next
                 end
      route = @index.string_argument(arg, call) || next
      prefixes.each do |prefix|
        path = URLPath.absolute_join(prefix, route).gsub(URLPath::BRACE_WORD_CONSTRAINT, "{\\1}")
        result << Route.new(path, page ? "GET" : call.name.upcase, call.row, query_keys(fn, path), fn)
      end
    end
    if start = run
      root = start.argument(0, "root")
      if (root && root.value != "None") || (element && result.empty?)
        result << Route.new("/", "GET", start.row, [] of String, nil)
      end
    end
    result
  end

  private def query_keys(fn, path)
    slots = URLPath.names(path, URLPath::BRACE_WORD)
    fn.params.compact_map do |param|
      next if slots.includes?(param.name) || %w[self cls request client].includes?(param.name)
      next if param.default.includes?('(')
      next unless param.type.empty? || param.type.matches?(/\A(?:str|bool|int|float)(?:\s*\|\s*None)?\z/)
      param.name
    end
  end

  private def binding(name, call)
    value = @index.visible_binding(name, call.scope, call.row)
    value.start_byte if value.is_a?(PythonSourceIndex::Assignment) && !value.conditional
  end

  # Bind each include to the specific constructor so a reassigned router
  # cannot inherit the old prefix or expose unmounted pages.
  private def router_mounts
    routers = {} of Int32 => String
    mounts = Hash(Int32, Array(String)).new { |h, k| h[k] = [] of String }
    @index.calls.each do |call|
      next if call.branch.inactive?
      prefix = call.args.find(&.keyword.==("prefix"))
      base = prefix ? (@index.string_argument(prefix, call) || next) : ""
      case @index.import_target(call.callee, call.scope, call.row)
      when "nicegui.APIRouter", "nicegui.api_router.APIRouter"
        routers[call.start_byte] = base
      when "nicegui.app.include_router"
        ref = call.argument(0, "router").try(&.reference) || next
        key = binding(ref, call) || next
        local = routers[key]? || next
        mounts[key] << URLPath.absolute_join(base, local)
      end
    end
    mounts
  end
end
