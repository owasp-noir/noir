require "./js_route_imports"
require "./js_serverless_function_extractor"

module Noir::GoogleFunctionsFramework
  extend self

  PACKAGE = "@google-cloud/functions-framework"

  # Node's function registry accepts a letter followed by up to 62
  # letters, digits, underscores or dashes and ends on an alphanumeric.
  TARGET = /\A[A-Za-z](?:[-_A-Za-z0-9]{0,61}[A-Za-z0-9])?\z/

  record Registration, name : String, line : Int32, handler : JSServerlessFunctionExtractor::Handler?

  # http(name, handler) is the only HTTP registration. cloudEvent and
  # generic event functions can live in the very same source file.
  def extract(source : String, path : String, callees : Bool = false) : Array(Registration)
    registrations = [] of Registration
    return registrations unless source.includes?(PACKAGE)
    names = http_bindings(JSRouteExtractor.strip_js_comments(source))
    return registrations if names.empty?

    JSHandlerTable.each_module_call(source, path, callees) do |call, bindings|
      func = TreeSitter.field(call, "function") || next
      callee = bindings.static_callee(func) || next
      next unless names.includes?(callee)
      args = TreeSitter.field(call, "arguments") || next
      parts = [] of LibTreeSitter::TSNode
      TreeSitter.each_named_arg(args) { |arg| parts << arg }
      next unless parts.size == 2
      name = bindings.literal(parts.first) || next
      next unless TARGET.matches?(name)
      line = TreeSitter.node_start_row(call) + 1
      handler = bindings.handler(parts.last, line).try { |fn| JSServerlessFunctionExtractor.handler(name, fn, line) }
      registrations << Registration.new(name, line, handler)
    end
    registrations
  end

  private def http_bindings(source : String) : Set(String)
    names = Set(String).new
    code = JSLiteralScanner.blank_literals(source)
    JSRouteImports.each(source, code) do |local, package, member|
      next unless package == PACKAGE
      case member
      when nil    then names << "#{local}.http"
      when "http" then names << local
      end
    end
    # CommonJS destructuring, including { http: register }.
    source.scan(JSHandlerResolver::REQUIRE_NAMED_RE) do |match|
      next unless match[2] == PACKAGE && code.byte_at(match.byte_begin(0)) != ' '.ord
      next if JSRouteImports::UNKNOWN_MEMBER.match_at_byte_index(source, match.byte_end(0))
      match[1].split(',').each do |entry|
        if item = entry.match(/\A\s*http(?:\s*:\s*([\w$]+))?\s*\z/)
          names << (item[1]? || "http")
        end
      end
    end
    names
  end
end
