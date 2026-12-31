require "./ruby_request_extractor"

module Noir
  class RubyBodyExtractor
    alias Parameter = RubyRequestExtractor::Parameter

    @@cache = Hash({UInt64, String}, Array(Parameter)).new
    @@cache_mutex = Mutex.new

    ExtractionResultCache.register_clearer do
      @@cache_mutex.synchronize { @@cache.clear }
    end

    def self.extract(source : String, request : String = "request") : Array(Parameter)
      root = request.includes?('.') ? request.partition('.').first : request
      return [] of Parameter unless source.includes?(root) && (source.includes?("parse") || source.includes?("load"))
      key = {ExtractionResultCache.source_fingerprint(source), request}
      if cached = @@cache_mutex.synchronize { @@cache[key]? }
        return cached.dup
      end
      result = new(request).extract(source)
      @@cache_mutex.synchronize { ExtractionResultCache.store_capped(@@cache, key, result) }.dup
    end

    def initialize(@request : String)
    end

    def extract(source : String) : Array(Parameter)
      RubyInputExtractor.new({"#{@request}.body" => "raw_io"}, body: true).extract(source)
    end
  end
end
