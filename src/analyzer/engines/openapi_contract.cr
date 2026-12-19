# Shared by the two OpenAPI readers. Normal scans derive path fields in
# the optimizer. A selected document also needs the declared path schemas.
module Analyzer::Specification::OpenAPIContract
  @request_contract = false

  def analyze_contract(path : String, content : String, root : JSON::Any | YAML::Any)
    previous = @result
    begin
      @result = [] of Endpoint
      @request_contract = true
      process_document(path, content, root)
      @result
    ensure
      @result = previous
      @request_contract = false
    end
  end

  # OpenAPI identifies a parameter by its name and location. An operation's
  # declaration replaces the matching path-level one, including its schema
  # and required flag; add_param's normal dedupe retains the first value.
  private def override_inherited_params(params : Array(Param), operation_params : Array(Param))
    operation_params.each do |param|
      if index = params.index(param)
        params[index] = param
      else
        params << param
      end
    end
  end
end
