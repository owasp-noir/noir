require "../../engines/java_engine"
require "../../../miniparsers/jsf"

module Analyzer::Java
  class Jsf < Analyzer
    analyzer_for "java_jsf"

    WEB_ROOTS = ["/src/main/webapp/", "/WebContent/", "/webapp/"]

    def analyze
      mappings = {} of String => Array(String)
      get_files_by_basename("web.xml").each do |file|
        path = Noir::PathScope.expand(file)
        next unless File.basename(File.dirname(path)) == "WEB-INF"
        next if JavaEngine.test_path?(base_relative_path(file))
        patterns = Noir::Jsf.mappings(read_file_content(file))
        mappings[File.dirname(File.dirname(path))] = patterns unless patterns.empty?
      end
      scan_files(get_files_by_extension(".xhtml")) do |path|
        relative = base_relative_path(path)
        next if JavaEngine.test_path?(relative)
        next if relative.split('/').any?(&.in?("WEB-INF", "META-INF"))
        source = read_file_content(path)
        view = Noir::Jsf.view(source) || next
        full = Noir::PathScope.expand(path)
        dir = File.dirname(full)
        until mappings.has_key?(dir) || File.dirname(dir) == dir
          dir = File.dirname(dir)
        end
        patterns = mappings[dir]?
        file = patterns ? full.lchop(dir) : web_root_path(path, WEB_ROOTS)
        Noir::Jsf.urls(file, patterns).each do |url|
          query = view.query.map { |key| Param.new(key, "", "query") }
          @result << Endpoint.new(url, "GET", query, Details.new(PathInfo.new(path, 1)))
          if line = view.form_line
            fields = view.fields.map { |key| Param.new(key, "", "form") }
            @result << Endpoint.new(url, "POST", fields, Details.new(PathInfo.new(path, line)))
          end
        end
      end
      @result
    end
  end
end
