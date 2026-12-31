require "./ruby_request_extractor"

module Noir::HanamiActionExtractor
  extend self

  record Body, source : String, line : Int32
  record Action, declared : Array(String), reads : Array(RubyRequestExtractor::Parameter), bodies : Array(Body)
  COLLECTIONS = {"params" => "query", "request.params" => "query", "request.headers" => "header", "request.cookies" => "cookie"}
  HELPERS     = %w[params]

  def extract(source : String) : Action
    index = RubySourceIndex.parse(source)
    declared = [] of String
    index.calls.each do |call|
      next unless call.receiver.empty? && call.name.in?("required", "optional")
      next unless call.ancestors.any? { |parent| index.calls[parent].name == "params" }
      name = call.arguments.first?.try(&.value)
      declared << name if name
    end
    methods = index.types.flat_map(&.methods)
    bodies = [] of Body
    if handler = methods.find(&.name.in?("handle", "call"))
      bodies << Body.new(handler.body, handler.body_line)
    end
    index.calls.each do |call|
      next unless call.receiver.empty? && call.name == "plug"
      name = call.arguments.first?.try(&.value)
      if method = methods.find { |candidate| candidate.name == name }
        bodies << Body.new(method.body, method.body_line)
      end
    end
    # RequestExtractor consumes handler fragments. Keep Hanami's existing
    # whole-action coverage, including helper methods, by passing each body.
    reads = methods.flat_map { |method| RubyRequestExtractor.extract(method.body, COLLECTIONS, helpers: HELPERS) }.uniq!
    Action.new(declared.uniq!, reads, bodies)
  end
end
