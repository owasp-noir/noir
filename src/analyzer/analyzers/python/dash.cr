require "../../engines/python_engine"
require "../../../miniparsers/python_dash"

module Analyzer::Python
  class Dash < PythonEngine
    analyzer_for "python_dash"

    def analyze
      apps = Hash(String, Array(Noir::PythonDash::App)).new { |h, k| h[k] = [] of Noir::PythonDash::App }
      pages = [] of Tuple(String, Noir::PythonDash::Page)
      each_python_source do |path, _|
        source = read_file_content(path)
        next unless source.includes?("dash")
        parsed = Noir::PythonDash.new(Noir::PythonSourceIndex.parse(source), path)
        parsed.apps.each do |app|
          apps[File.dirname(path)] << app
          prefix = app.prefix || next
          %w[/ _dash-layout _dash-dependencies _reload-hash _favicon.ico].each do |route|
            add_get(path, app.row, prefix, route)
          end
          if health = app.health
            add_get(path, app.row, prefix, health)
          end
          # All callbacks share one POST endpoint.
          params = %w[output outputs inputs state changedPropIds].map { |key| Param.new(key, "", "json") }
          url = Noir::URLPath.absolute_join(prefix, "_dash-update-component")
          @result << Endpoint.new(url, "POST", params, Details.new(PathInfo.new(path, app.row + 1)))
        end
        parsed.pages.each { |page| pages << {path, page} }
      end
      pages.each do |path, page|
        dir = File.dirname(path)
        until apps.has_key?(dir) || File.dirname(dir) == dir
          dir = File.dirname(dir)
        end
        parents = apps[dir]? || next
        prefixes = parents.select(&.pages).map(&.prefix).uniq!
        next unless prefixes.size == 1
        prefix = prefixes.first || next
        add_get(path, page.row, prefix, page.path)
      end
      @result
    end

    private def add_get(path, row, prefix, route)
      url = Noir::URLPath.absolute_join(prefix, route)
      params = Noir::URLPath.params(url, Noir::URLPath::BRACE_WORD, unique: true)
      @result << Endpoint.new(url, "GET", params, Details.new(PathInfo.new(path, row + 1)))
    end
  end
end
