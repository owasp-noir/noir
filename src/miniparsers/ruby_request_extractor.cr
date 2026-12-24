require "./ruby_source_index"

module Noir::RubyRequestExtractor
  extend self

  record Parameter, name : String, type : String
  COLLECTIONS = {"param" => "query", "params" => "query", "headers" => "header", "cookies" => "cookie"}

  def extract(source : String, collections : Hash(String, String) = COLLECTIONS) : Array(Parameter)
    index = Noir::RubySourceIndex.parse(source)
    parameters = [] of Parameter
    index.reads.each do |read|
      name = read.arguments.first?.try(&.value)
      next unless name
      next if name.empty?
      if type = collections[read.receiver]?
        parameters << Parameter.new(name, type)
      elsif read.receiver == "request.env" && name.starts_with?("HTTP_") && name != "HTTP_VERSION"
        parameters << Parameter.new(name.lchop("HTTP_").split('_').map(&.capitalize).join('-'), "header")
      end
    end
    index.calls.each do |call|
      next unless call.name == "fetch" && call.receiver == "params"
      name = call.arguments.first?.try(&.value)
      parameters << Parameter.new(name, "query") if name && !name.empty?
    end
    parameters.uniq
  end
end
