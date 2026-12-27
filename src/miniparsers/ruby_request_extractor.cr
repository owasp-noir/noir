require "./ruby_input_extractor"

module Noir::RubyRequestExtractor
  extend self

  alias Parameter = RubyInputExtractor::Parameter
  ACCESSORS   = RubyInputExtractor::ACCESSORS
  COLLECTIONS = {"param" => "query", "params" => "query", "headers" => "header", "cookies" => "cookie"}

  @@cache = Hash({UInt64, UInt64}, Array(Parameter)).new
  @@mutex = Mutex.new

  ExtractionResultCache.register_clearer do
    @@mutex.synchronize { @@cache.clear }
  end

  def extract(source : String, collections : Hash(String, String) = COLLECTIONS, *, shadowed : Array(String)? = nil, body_request : String? = nil) : Array(Parameter)
    context = {collections, shadowed, body_request}.hash
    key = {ExtractionResultCache.source_fingerprint(source), context.to_u64!}
    if cached = @@mutex.synchronize { @@cache[key]? }
      return cached.dup
    end

    candidate = collections.any? do |receiver, _|
      root = receiver.includes?('.') ? receiver.partition('.').first : receiver
      source.includes?(root)
    end
    candidate ||= body_request.try do |request|
      root = request.includes?('.') ? request.partition('.').first : request
      source.includes?(root)
    end || false
    if candidate || source.includes?("HTTP_")
      bindings = collections.dup
      bindings["request.env"] ||= "rack_env"
      bindings["#{body_request}.body"] = "raw" if body_request
      shadowed.try do |names|
        bindings.reject! { |receiver, _| names.any? { |name| receiver == name || receiver.starts_with?("#{name}.") } }
        names.each { |name| bindings[name] = RubyInputExtractor::UNKNOWN }
      end
      result = RubyInputExtractor.new(bindings, body: !body_request.nil?, separate_calls: true).extract(source)
    else
      result = [] of Parameter
    end
    @@mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, result) }.dup
  end

  def each_accessor_key(node : LibTreeSitter::TSNode, method : String, & : LibTreeSitter::TSNode ->)
    RubyInputExtractor.each_accessor_key(node, method) { |key| yield key }
  end
end
