require "./python_source_index"

class Noir::PythonDash
  record App, row : Int32, prefix : String?, health : String?, pages : Bool
  record Page, row : Int32, path : String

  getter apps = [] of App
  getter pages = [] of Page

  def initialize(@index : PythonSourceIndex, path : String)
    @index.calls.each do |call|
      next if call.branch.inactive?
      case @index.import_target(call.callee, call.scope, call.row)
      when "dash.Dash", "dash.dash.Dash"
        next if call.keyword("server") == "False"
        prefix = option(call, "routes_pathname_prefix") || option(call, "url_base_pathname")
        base = prefix ? literal(prefix, call) : "/"
        health = option(call, "health_endpoint").try { |arg| literal(arg, call) }
        enabled = call.keyword("use_pages") == "True" || (call.keyword("use_pages").nil? && option(call, "pages_folder") != nil)
        @apps << App.new(call.row, base, health, enabled)
      when "dash.register_page"
        if route = page_path(call, path)
          @pages << Page.new(call.row, route)
        end
      end
    end
  end

  private def option(call, name)
    call.args.find { |arg| arg.keyword == name && arg.value != "None" }
  end

  private def literal(arg, call) : String?
    return arg.literal if arg.literal
    name = arg.reference || return
    value = @index.visible_binding(name, call.scope, call.row)
    value.literal if value.is_a?(PythonSourceIndex::Assignment) && !value.conditional
  end

  private def page_path(call, path) : String?
    if (template = call.argument(2, "path_template")) && template.value != "None"
      return literal(template, call).try &.gsub(/<(\w+)>/, "{\\1}")
    end
    if (route = call.argument(1, "path")) && route.value != "None"
      return literal(route, call)
    end
    mod = call.argument(0, "module") || return
    name = if mod.value == "__name__"
             path.gsub('\\', '/').rpartition("/pages/")[2].chomp(".py")
           else
             literal(mod, call).try &.rpartition("pages.")[2]
           end
    name.try &.tr("_.", "-/").downcase
  end
end
