require "./ruby_input_extractor"

module Noir::RubyRequestExtractor
  extend self

  alias Parameter = RubyInputExtractor::Parameter
  ACCESSORS   = RubyInputExtractor::ACCESSORS
  COLLECTIONS = {"param" => "query", "params" => "query", "headers" => "header", "cookies" => "cookie"}

  RACK_HELPERS     = %w[param params headers cookies request]
  RACK_COLLECTIONS = COLLECTIONS.merge({"request.params" => "query", "request.cookies" => "cookie"})
  RACK_INPUT_ROOTS = (RACK_COLLECTIONS.keys.map(&.partition('.').first) + ["request", "HTTP_"]).uniq!

  RACK_BINDINGS = RACK_COLLECTIONS.merge({"request.env" => "rack_env", "request.body" => "raw_io"}).transform_keys { |name| "self.#{name}" }

  @@cache = Hash({UInt64, UInt64}, Array(Parameter)).new
  @@mutex = Mutex.new

  ExtractionResultCache.register_clearer do
    @@mutex.synchronize { @@cache.clear }
  end

  # Sinatra and Padrino expose instance methods even when a local
  # shadows the implicit receiver. Roda and WEBrick use block arguments.
  def extract_rack(source : String, shadowed : Array(String)? = nil) : Array(Parameter)
    # Irrelevant handlers need no fingerprint, context hash or cache entry.
    return [] of Parameter unless RACK_INPUT_ROOTS.any? { |root| source.includes?(root) }
    extract_inputs(source, RACK_COLLECTIONS, shadowed, "request", true, RACK_HELPERS, true)
  end

  def extract(source : String, collections : Hash(String, String) = COLLECTIONS, *, shadowed : Array(String)? = nil, body_request : String? = nil, helpers : Array(String)? = nil, body_stream : Bool = false) : Array(Parameter)
    extract_inputs(source, collections, shadowed, body_request, false, helpers, body_stream)
  end

  private def extract_inputs(source : String, collections : Hash(String, String), shadowed : Array(String)?, body_request : String?, rack_helpers : Bool, helpers : Array(String)?, body_stream : Bool) : Array(Parameter)
    context = {collections, shadowed, body_request, rack_helpers}.hash
    context = {context, helpers}.hash if helpers && !rack_helpers
    context = {context, body_stream}.hash if body_stream && !rack_helpers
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
      bindings = rack_helpers ? RACK_BINDINGS.dup : collections.dup
      unless rack_helpers
        bindings["request.env"] ||= "rack_env"
        bindings["#{body_request}.body"] = body_stream ? "raw_io" : "raw" if body_request
        if helpers
          bindings = bindings.transform_keys do |receiver|
            root = receiver.includes?('.') ? receiver.partition('.').first : receiver
            helpers.includes?(root) ? "self.#{receiver}" : receiver
          end
        end
      end
      shadowed.try do |names|
        bindings.reject! { |receiver, _| names.any? { |name| receiver == name || receiver.starts_with?("#{name}.") } }
        names.each { |name| bindings[name] = RubyInputExtractor::UNKNOWN }
      end
      result = RubyInputExtractor.new(bindings, body: !body_request.nil?, separate_calls: true, helpers: helpers).extract(source)
    else
      result = [] of Parameter
    end
    @@mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, result) }.dup
  end

  def each_accessor_key(node : LibTreeSitter::TSNode, method : String, & : LibTreeSitter::TSNode ->)
    RubyInputExtractor.each_accessor_key(node, method) { |key| yield key }
  end
end
