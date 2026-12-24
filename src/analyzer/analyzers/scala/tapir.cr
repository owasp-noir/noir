require "../../engines/scala_engine"

module Analyzer::Scala
  class Tapir < ScalaEngine
    analyzer_for "scala_tapir"

    HTTP_METHODS = %w[get post put delete patch head options connect trace]

    alias Syntax = Noir::ScalaSyntax
    BASE   = /\A(?:[A-Za-z_]\w*[Ee]ndpoint|endpoint|infallibleEndpoint)\z/
    BODIES = %w[jsonBody xmlBody stringBody plainBody binaryBody byteArrayBody byteBufferBody formBody multipartBody rawBinaryBody fileBody]

    def analyze_file(path : String) : Array(Endpoint)
      content = read_file_content(path)
      endpoints = [] of Endpoint
      return endpoints unless content.includes?("endpoint") || content.includes?("Endpoint")

      Syntax.parse(content) do |root|
        defs = {} of String => Syntax
        root.each("val_definition") do |decl|
          name = decl.field("pattern").try(&.text) || next
          value = decl.field("value") || next
          defs[name] = value
        end

        root.each("field_expression") do |field|
          verb = field.field("field").try(&.text) || next
          next unless HTTP_METHODS.includes?(verb)
          chain = field.chain
          inputs = [] of Syntax
          next unless collect_inputs(chain, defs, inputs)
          segments = [] of String
          params = [] of Param
          inputs.reverse_each { |input| process_input(input, params, segments, defs) }
          endpoint = create_endpoint("/" + segments.join("/"), verb.upcase, path, chain.row + 1)
          params.each { |param| endpoint.push_param(param) }
          endpoints << endpoint
        end
      end
      endpoints
    end

    # Follow the receiver spine only. Examples, output codecs and server
    # logic have their own subtrees and never contribute inputs.
    private def collect_inputs(node : Syntax, defs : Hash(String, Syntax), inputs : Array(Syntax)) : Bool
      seen = Set(String).new
      loop do
        function = node.function
        if function.kind == "field_expression"
          if function.name.in?("in", "securityIn")
            node.args.reverse_each { |arg| inputs << arg }
          end
          node = function.field("value") || return false
        elsif function.kind == "identifier"
          name = function.text
          return true if name.in?("endpoint", "infallibleEndpoint")
          return false unless seen.add?(name)
          node = defs[name]? || return name.matches?(BASE)
        else
          return false
        end
      end
    end

    private def process_input(node : Syntax, params : Array(Param), segments : Array(String),
                              defs : Hash(String, Syntax), depth : Int32 = 0)
      return if depth > 64
      case node.kind
      when "parenthesized_expression", "tuple_expression"
        node.children.each { |part| process_input(part, params, segments, defs, depth + 1) }
      when "infix_expression"
        if node.operator.in?("/", "&", "and")
          node.field("left").try { |part| process_input(part, params, segments, defs, depth + 1) }
          node.field("right").try { |part| process_input(part, params, segments, defs, depth + 1) }
        end
      when "string"
        segments.concat(node.text[1...-1].split('/').reject(&.empty?))
      else
        fn = node.function
        name = fn.name
        if receiver = fn.field("value")
          process_input(receiver, params, segments, defs, depth + 1)
          if name.in?("and", "or")
            node.args.each { |part| process_input(part, params, segments, defs, depth + 1) }
          end
        elsif node.kind == "identifier" && (value = defs[name]?)
          process_input(value, params, segments, defs, depth + 1)
        elsif name == "path"
          key = node.args.first?.try(&.string_value) || default_path_name(segments)
          segments << "{#{key}}"
          collect_param(params, key, "path")
        elsif name.in?("header", "cookie", "query", "queries")
          if key = node.args.first?.try(&.string_value)
            collect_param(params, key, name == "queries" ? "query" : name)
          end
        elsif BODIES.includes?(name)
          type = case name
                 when "jsonBody"                  then "json"
                 when "xmlBody"                   then "xml"
                 when "formBody", "multipartBody" then "form"
                 else                                  "body"
                 end
          type_arg = node.field("type_arguments").try(&.text) || "[]"
          collect_param(params, "body", type, type_arg[1...-1])
        end
      end
    end

    private def collect_param(params : Array(Param), name : String, param_type : String, value : String = "")
      return if params.any? { |p| p.name == name && p.param_type == param_type }
      params << Param.new(name, value, param_type)
    end

    private def default_path_name(segments : Array(String)) : String
      anon_count = segments.count(&.starts_with?("{anon"))
      anon_count == 0 ? "anon" : "anon#{anon_count + 1}"
    end

    private def create_endpoint(url : String, method : String, source : String, line_number : Int32)
      details = Details.new(PathInfo.new(source, line_number))
      params = [] of Param
      Endpoint.new(url, method, params, details)
    end
  end
end
