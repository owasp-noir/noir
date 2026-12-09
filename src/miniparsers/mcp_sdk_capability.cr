module Noir
  record McpSdkCapability, kind : String, name : String, resolved : Bool, line : Int32, params : Array(String),
    uri : String? = nil, server : String? = nil
end
