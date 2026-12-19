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
    indices = {} of Tuple(String, String) => Int32
    params.each_with_index do |param, index|
      key = parameter_identity(param.name, param.param_type)
      indices[key] = index unless indices.has_key?(key)
    end

    operation_params.each do |param|
      key = parameter_identity(param.name, param.param_type)
      if index = indices[key]?
        params[index] = param
      else
        indices[key] = params.size
        params << param
      end
    end
  end
end
