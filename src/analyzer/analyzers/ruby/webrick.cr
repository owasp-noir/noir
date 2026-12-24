require "../../engines/ruby_engine"
require "../../../miniparsers/webrick_extractor"

module Analyzer::Ruby
  class Webrick < RubyEngine
    analyzer_for "ruby_webrick"

    alias Handler = Noir::WebrickExtractor::Handler
    alias Servlet = Tuple(String, Array(Handler))

    def analyze
      include_callee = callees_needed?
      servlets = servlet_index
      parallel_file_scan do |path|
        next if ruby_non_production_path?(path)
        source = read_file_content(path)
        next unless source.includes?("mount")
        Noir::RubySourceIndex.parse(source).calls.each do |call|
          next if call.receiver.empty? || !call.name.in?("mount", "mount_proc")
          literal = call.arguments.first? || next
          next unless literal.kind == "string" && (raw = literal.string_template)
          url = Noir::URLPath.normalize(Noir::URLPath.brace_interpolation(raw), trim: true)
          if call.name == "mount_proc"
            file = path
            handlers = Noir::WebrickExtractor.handlers(call)
          else
            target = call.arguments[1]? || next
            next unless target.kind.in?("constant", "scope_resolution")
            name = target.text.lchop("::")
            servlet = servlets[name]? || servlets["#{call.owner}::#{name}"]? || next
            file, handlers = servlet
          end
          handlers.each do |handler|
            endpoint = Endpoint.new(url, handler.verb, Details.new(PathInfo.new(path, call.line)))
            Noir::WebrickExtractor.parameters(handler).each do |param|
              endpoint.push_param(Param.new(param.name, "", param.type))
            end
            if include_callee
              callees = Noir::RubyCalleeExtractor.callees_for_body(handler.body, file, handler.line)
              attach_ruby_callees(endpoint, callees)
            end
            @result << endpoint
          end
        end
      end
      @result
    end

    private def servlet_index : Hash(String, Servlet)
      result = {} of String => Servlet
      get_files_by_extensions(RUBY_SOURCE_EXTENSIONS).each do |path|
        next if ruby_non_production_path?(path)
        source = read_file_content(path)
        next unless source.includes?("AbstractServlet")
        Noir::RubySourceIndex.parse(source).types.each do |type|
          next unless type.superclass.in?("AbstractServlet", "HTTPServlet::AbstractServlet", "WEBrick::HTTPServlet::AbstractServlet")
          result[type.name] = {path, Noir::WebrickExtractor.servlet_methods(type)}
        end
      end
      result
    end
  end
end
