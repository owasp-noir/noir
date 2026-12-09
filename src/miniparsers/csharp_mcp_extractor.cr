require "./csharp_decl_parser"

module Noir::CSharpMcpExtractor
  extend self

  alias Decl = Noir::CSharpDecl

  KINDS          = {"Tools" => "tool", "Prompts" => "prompt", "Resources" => "resource"}
  INJECTED_TYPES = %w[CancellationToken McpServer RequestContext IServiceProvider]
  SERVICES       = %w[FromServices FromKeyedServices]
  SDK_NAMESPACE  = "ModelContextProtocol.Server"
  IMPORT         = /\busing\s+ModelContextProtocol\.Server\s*;/
  REGISTRATION   = /\.\s*With(Tools|Prompts|Resources)(?:FromAssembly\s*\(\s*\)|\s*<\s*([\w.:]+)\s*>\s*\()/

  record Registration, kind : String, owner : String?
  record Capability, kind : String, name : String, line : Int32, params : Array(String), uri : String?, resolved : Bool

  def registrations(lexer : CSharpLexer) : Array(Registration)
    lexer.masked_source.scan(REGISTRATION).map { |match| Registration.new(KINDS[match[1]], match[2]?) }
  end

  def extract(lexer : CSharpLexer, registrations : Array(Registration), sdk_imported : Bool) : Array(Capability)
    capabilities = [] of Capability
    unit = CSharpDeclParser.parse(lexer)
    unit.types.each do |type|
      qualified_name = [type.namespace, type.name].reject(&.empty?).join('.')
      registrations.each do |registration|
        attribute = "McpServer#{registration.kind.capitalize}"
        owner = registration.owner
        if owner
          next unless owner.lchop("global::").in?(type.name, qualified_name)
        else
          next unless type.attributes.any? { |item| sdk_attribute?(item, "#{attribute}Type", sdk_imported) }
        end
        type.methods.each do |method|
          next unless declaration = method.attributes.find { |item| sdk_attribute?(item, attribute, sdk_imported) }
          name = declaration.property("Name")
          uri = declaration.property("UriTemplate").try(&.literal)
          params = registration.kind == "resource" ? [] of String : client_params(method)
          capabilities << Capability.new(registration.kind, name.try(&.literal) || name.try(&.text) || snake_name(method),
            declaration.line + 1, params, uri, name.nil? || !name.literal.nil?)
        end
      end
    end
    capabilities.uniq
  end

  private def sdk_attribute?(item : Decl::Attribute, name : String, sdk_imported : Bool) : Bool
    return false unless item.name == name
    qualified = item.qualified.lchop("global::").rchop("Attribute")
    qualified == "#{SDK_NAMESPACE}.#{name}" || (sdk_imported && qualified == name)
  end

  private def client_params(method : Decl::Member) : Array(String)
    method.params.reject do |param|
      type = Decl.simple_name(param.type.rchop('?'))
      INJECTED_TYPES.includes?(type) || (type == "IProgress" && param.type.includes?("ProgressNotificationValue")) ||
        param.attributes.any? { |attribute| SERVICES.includes?(attribute.name) }
    end.map(&.name)
  end

  private def snake_name(method : Decl::Member) : String
    name = method.name
    if Decl.simple_name(method.return_type).in?("Task", "ValueTask") && name.size > 5
      name = name.rchop("Async")
    end
    name.gsub(/([A-Z]+)([A-Z][a-z])/, "\\1_\\2").gsub(/([a-z0-9])([A-Z])/, "\\1_\\2").downcase
  end
end
