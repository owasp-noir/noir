require "./csharp_decl_parser"

module Noir
  # Code-first WCF REST operations: `[WebGet]` / `[WebInvoke]` on a service
  # contract method (System.ServiceModel.Web, or CoreWCF.Web). Yields
  # declarations only; turning a UriTemplate into a URL is the analyzer's job.
  module WcfExtractor
    extend self

    # `uri_template` nil means "not declared": WCF then serves the operation
    # on its name (`name`). `params` are the operation's wire parameter names.
    record Operation,
      verb : String,
      uri_template : String?,
      name : String,
      params : Array(String),
      line : Int32

    # `[WebGet(...)]`, `[OperationContract, WebInvoke(...)]`, `[WebGet]`.
    ATTRIBUTE = /[\[,]\s*(?:[\w.]+\.)?Web(Get|Invoke)(?:Attribute)?\s*(?=[(\],])/

    def wcf_source?(content : String) : Bool
      content.includes?("OperationContract") && content.matches?(ATTRIBUTE)
    end

    def extract(content : String) : Array(Operation)
      operations = [] of Operation
      return operations unless wcf_source?(content)

      CSharpDeclParser.parse(CSharpLexer.new(content)).types.each do |type|
        type.methods.each do |method|
          contract = method.attributes.find { |attribute| attribute.name == "OperationContract" }
          name = contract.try(&.property("Name")).try(&.literal) || method.name.rchop("Async")
          method.attributes.each do |attribute|
            next unless attribute.name.in?("WebGet", "WebInvoke")
            arg = attribute.property("UriTemplate")
            template = arg.try(&.literal)
            next if arg && arg.text != "null" && !template
            verb = attribute.name == "WebGet" ? "GET" : "POST"
            if override = attribute.property("Method")
              verb = (override.literal || override.text.split('.').last).upcase
            end
            params = method.params.map do |param|
              message = param.attributes.find { |a| a.name == "MessageParameter" }
              message.try(&.property("Name")).try(&.literal) || param.name
            end
            operations << Operation.new(verb, template, name, params, attribute.line + 1)
          end
        end
      end
      operations
    end
  end
end
