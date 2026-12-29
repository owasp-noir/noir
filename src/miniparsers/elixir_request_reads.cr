require "./elixir_source_index"

# Read request keys from the file index. A block's spans include nested
# expressions, but exclude the function head or route macro arguments.
module Noir::ElixirRequestReads
  alias Call = ElixirSourceIndex::Call

  def self.each(syntax : ElixirSourceIndex, block : Call, params_var : String? = nil, & : String, String ->) : Nil
    syntax.each_body_read(block) do |read|
      if kind = source_kind(read.target, params_var)
        yield read.key, kind
      end
    end

    syntax.each_body_call(block) do |call|
      case call.target
      when "get_req_header", "Plug.Conn.get_req_header", "Conn.get_req_header"
        next unless call.first_input == "conn" && call.arity == 2
        kind = "header"
      when "Map.get", "Map.get_lazy", "Map.fetch", "Map.fetch!", "Map.has_key?",
           "Access.get", "Access.fetch", "Access.fetch!"
        kind = source_kind(call.first_input, params_var) || next
      else
        next
      end
      key = call.literal(call.pipe_input ? 0 : 1) || next
      yield key, kind
    end
  end

  # The adapter resolves merged params according to the HTTP method.
  private def self.source_kind(target : String?, params_var : String?) : String?
    return unless target
    return "params" if target == params_var
    case target
    when "conn.params"                      then "params"
    when "conn.query_params"                then "query"
    when "conn.body_params"                 then "form"
    when "conn.cookies", "conn.req_cookies" then "cookie"
    end
  end
end
