require "../../engines/scala_engine"

module Analyzer::Scala
  class Akka < ScalaEngine
    analyzer_for "scala_akka"

    HTTP_METHODS = %w[get post put delete patch head options]

    alias Syntax = Noir::ScalaSyntax

    DIRECTIVE_ARG_NAME_RE = /\A(?:"([^"]+)"|'(\w+)|Symbol\s*\(\s*"([^"]+)")/

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      return [] of Endpoint unless content.includes?("path")
      endpoints = [] of Endpoint
      include_callee = callees_needed?
      Syntax.parse(content) do |root|
        root.each_call do |call|
          directives = call.function.operands("&")
          method = directives.find { |node| HTTP_METHODS.includes?(node.function.text) } || next
          url = enclosing_path(call) || next
          endpoint = create_endpoint(url, method.function.text.upcase, path, method.row + 1)
          Noir::URLPath.add_params(endpoint, url, Noir::URLPath::BRACE_WORD)
          call.each("call_expression") do |inner|
            next unless inner.field("arguments").try(&.kind) == "arguments"
            add_directive_params(endpoint, inner)
          end
          if include_callee && (body = call.body)
            callees = Noir::ScalaCalleeExtractor.callees_for_body(body.text.lchop('{').rchop('}'), path, body.row + 1)
            attach_scala_callees(endpoint, callees)
          end
          endpoints << endpoint
        end
      end
      endpoints
    end

    # Lexical ancestors account for nested prefixes and for paths combined
    # with verbs using &, regardless of where a call wraps across lines.
    private def enclosing_path(call : Syntax) : String?
      parts = [] of String
      current = call.as(Syntax?)
      while node = current
        if node.kind == "call_expression"
          node.function.operands("&").each do |part|
            case part.function.text
            when "path", "pathPrefix"
              arg = (part.kind == "call_expression" ? part : node).args.first? || next
              parts << akka_path_from_args(Noir::ScalaLexer.new(arg.text).code.join, node.lambda_params)
            when "pathEnd", "pathSingleSlash", "pathEndOrSingleSlash"
              parts << "/" if parts.empty?
            end
          end
        end
        current = node.parent
      end
      return if parts.empty?
      url = parts.reverse.join.gsub(%r{/+}, "/")
      url.size > 1 ? url.rstrip('/') : url
    end

    private def add_directive_params(endpoint : Endpoint, call : Syntax)
      type = case call.function.text
             when "parameter", "parameters"                        then "query"
             when "cookie", "optionalCookie"                       then "cookie"
             when "formField", "formFields"                        then "form"
             when "headerValueByName", "optionalHeaderValueByName" then "header"
             when "entity"
               if entity = call.args.first?.try(&.text.match(/as\[([^\]]+)\]/))
                 endpoint.push_param(Param.new("body", entity[1], "json"))
               end
               return
             else
               return
             end
      call.args.each do |arg|
        if name = arg.text.match(DIRECTIVE_ARG_NAME_RE)
          endpoint.push_param(Param.new(name[1]? || name[2]? || name[3], "", type))
        end
      end
    end

    private def akka_path_from_args(args : String, param_names : Array(String)) : String
      segments = [] of String
      param_index = 0

      args.scan(/"([^"]+)"|(IntNumber|LongNumber|DoubleNumber|HexIntNumber|Segment|Segments|Remaining|RemainingPath|Rest|JavaUUID)/) do |match|
        if literal = match[1]?
          segments.concat(literal.split('/').reject(&.empty?))
        elsif match[2]?
          param_name = param_names[param_index]? || default_param_name(param_index)
          segments << "{#{param_name}}"
          param_index += 1
        end
      end

      return "/" if segments.empty?

      "/#{segments.join("/")}"
    end

    private def default_param_name(index : Int32) : String
      index == 0 ? "id" : "id#{index + 1}"
    end

    # Create an endpoint with the given path and method
    private def create_endpoint(path : String, method : String, source : String, line : Int32)
      details = Details.new(PathInfo.new(source, line))
      params = [] of Param

      Endpoint.new(path, method, params, details)
    end
  end
end
