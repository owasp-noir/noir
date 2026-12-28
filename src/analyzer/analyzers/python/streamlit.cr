require "../../engines/python_engine"
require "../../../miniparsers/python_streamlit"

module Analyzer::Python
  class Streamlit < PythonEngine
    analyzer_for "python_streamlit"

    def analyze
      scripts = {} of String => Noir::PythonStreamlit
      files = {} of String => String
      legacy = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
      each_python_source do |path, _|
        expanded = Noir::PathScope.expand(path)
        files[expanded] = path
        dir = File.dirname(expanded)
        legacy[File.dirname(dir)] << path if File.basename(dir) == "pages"
        source = read_file_content(path)
        next unless source.includes?("streamlit")
        scripts[path] = Noir::PythonStreamlit.new(Noir::PythonSourceIndex.parse(source))
      end

      # Resolve page scripts only against scanned files. A registered script
      # may render UI itself without being a second app entry point.
      mounted = Set(String).new
      scripts.each do |path, app|
        next unless app.navigation
        dir = File.dirname(Noir::PathScope.expand(path))
        app.page_scripts.each do |script|
          target = files[File.expand_path(script, dir)]?
          mounted << target if target
        end
        shared = app.query_keys
        app.pages.each do |page|
          target = page.script.try { |script| files[File.expand_path(script, dir)]? }
          mounted << target if target
          name = page.path || next
          next if name.empty? && !page.default
          keys = shared.dup
          if scope = page.scope
            keys.concat(app.query_keys(scope))
          elsif target && (child = scripts[target]?)
            keys.concat(child.query_keys)
          end
          add_page(name, path, page.row, keys)
        end
      end

      scripts.each do |path, app|
        next if app.navigation || mounted.includes?(path)
        dir = File.dirname(Noir::PathScope.expand(path))
        next if File.basename(dir) == "pages"
        row = app.entry_row || next
        add_page("", path, row, app.query_keys)
        legacy[dir]?.try &.each do |file|
          name = Noir::PythonStreamlit.script_name(file) || next
          keys = scripts[file]?.try(&.query_keys) || [] of String
          add_page(name, file, 0, keys)
        end
      end
      @result
    end

    private def add_page(name, path, row, keys)
      params = keys.uniq.map { |key| Param.new(key, "", "query") }
      @result << Endpoint.new("/#{name}", "GET", params, Details.new(PathInfo.new(path, row + 1)))
    end
  end
end
