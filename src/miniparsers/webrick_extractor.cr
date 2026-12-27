require "./ruby_body_extractor"
require "./ruby_case_branches"

module Noir::WebrickExtractor
  extend self

  alias TS = TreeSitter
  alias AST = EntryPointSyntax
  alias Parameter = RubyRequestExtractor::Parameter
  VERBS = %w[GET POST PUT PATCH DELETE HEAD OPTIONS]

  record Handler, verb : String, body : String, line : Int32, request : String

  def handlers(call : RubySourceIndex::Call) : Array(Handler)
    body = call.body.to_s
    request = call.parameters.first? || "req"
    verbs = choices(body, "#{request}.request_method").map(&.upcase).uniq!.select { |verb| VERBS.includes?(verb) }
    verbs << "GET" if verbs.empty?
    branches = RubyCaseBranches.bodies(body, request, "request_method", verbs)
    verbs.map { |verb| Handler.new(verb, branches[verb]? || body, call.body_line, request) }
  end

  def servlet_methods(type : RubySourceIndex::Type) : Array(Handler)
    type.methods.compact_map do |method|
      next unless method.name.downcase.starts_with?("do_")
      verb = method.name[3..].upcase
      next unless VERBS.includes?(verb)
      Handler.new(verb, method.body, method.body_line, method.parameters.first? || "req")
    end
  end

  def parameters(handler : Handler) : Array(Parameter)
    request = handler.request
    source = handler.body
    fields = RubyRequestExtractor.extract(source, {
      request => "header", "#{request}.header" => "header", "#{request}.query" => "query",
    }, body_request: (request if handler.verb.in?("POST", "PUT", "PATCH")))
    # Preserve collection/cookie/body ordering while sharing the body parse.
    body_fields = nil.as(Array(Parameter)?)
    fields.reject! do |field|
      next false unless field.type.in?("json", "form")
      (body_fields ||= [] of Parameter) << field
      true
    end
    if source.includes?("cookies")
      RubySourceIndex.parse(source).calls.each do |call|
        next unless call.receiver == "#{request}.cookies"
        next unless (binding = call.parameters.first?) && (body = call.body)
        choices(body, "#{binding}.name").each { |key| fields << Parameter.new(key, "cookie") }
      end
    end
    if parsed = body_fields
      fields.concat(parsed)
    end
    fields.uniq
  end

  # Associate literal choices only with the expression being tested.
  private def choices(source : String, expression : String) : Array(String)
    values = [] of String
    TS.parse_ruby(source) do |root|
      TS.walk(root) do |node|
        case TS.node_type(node)
        when "case"
          subject = TS.field(node, "value") || next
          next unless RubySourceIndex.receiver_name(subject, source) == expression
          TS.each_named_child(node) do |arm|
            next unless TS.node_type(arm) == "when"
            TS.each_named_child(arm) do |item|
              next unless TS.node_type(item) == "pattern"
              TS.each_named_arg(item) { |child| RubySourceIndex.literal(child, source).try { |value| values << value } }
            end
          end
        when "binary"
          next unless AST.field_text(node, "operator", source).in?("==", "===")
          left = TS.field(node, "left") || next
          right = TS.field(node, "right") || next
          if RubySourceIndex.receiver_name(left, source) == expression
            RubySourceIndex.literal(right, source).try { |value| values << value }
          elsif RubySourceIndex.receiver_name(right, source) == expression
            RubySourceIndex.literal(left, source).try { |value| values << value }
          end
        when "call"
          next unless AST.field_text(node, "method", source) == "eql?"
          receiver = TS.field(node, "receiver") || next
          next unless RubySourceIndex.receiver_name(receiver, source) == expression
          arg = AST.arguments(node).first? || next
          RubySourceIndex.literal(arg, source).try { |value| values << value }
        end
      end
    end
    values
  end
end
