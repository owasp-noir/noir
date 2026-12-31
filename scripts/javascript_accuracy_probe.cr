# Compile unchanged against both revisions. These targeted cases do not
# estimate precision or recall on an arbitrary application corpus.
require "json"
require "../src/miniparsers/js_request_fields"
require "../src/miniparsers/js_object_config_extractor"
require "../src/miniparsers/js_request_method_scope"

private def request_keys(source : String) : Array(String)
  Noir::JSRequestFields.new(source).map { |field| "#{field.type}:#{field.name}" }.uniq!.sort!
end

private def config_routes(source : String) : Array(String)
  Noir::JSObjectConfigExtractor.extract(source, ["method", "path"], "routes.ts").compact_map do |config|
    if config.responds_to?(:resolved_string)
      method = config.resolved_string("method")
      path = config.resolved_string("path")
    else
      method = config.string("method")
      path = config.string("path")
    end
    "#{method} #{path}" if method && path
  end.sort!
end

private def method_keys(body : String) : Array(String)
  source = "export default function handler(req) { #{body} }"
  Noir::JSRequestMethodScope.new(source, ["GET", "POST"]).sources("handler.ts").flat_map do |method, text|
    request_keys(text).map { |key| "#{method}:#{key}" }
  end.sort!
end

cases = {
  "numeric_keys"       => {request_keys("req.query[0]; req.body[(12 as const)];"), ["json:12", "query:0"]},
  "identity_escapes"   => {request_keys(%q(req.query['\qterm'];)), ["query:qterm"]},
  "unicode_spaces"     => {request_keys("req\u00a0.\u00a0query\u00a0.\u00a0term;"), ["query:term"]},
  "invalid_identifier" => {request_keys("req.query.🚀;"), [] of String},
  "dynamic_config"     => {config_routes(%q(const c = { method: 'GET', path: `/dynamic/${id}` };)), [] of String},
  "surrogate_path"     => {config_routes(%q(const c = { method: 'GET', path: '/\uD83D\uDE80' };)), ["GET /🚀"]},
  "computed_keys"      => {config_routes(%q(const c = { method: 'GET', ['path']: '/items' };)), ["GET /items"]},
  "overwritten_path"   => {config_routes(%q(const c = { method: 'GET', path: '/old', ...runtime };)), [] of String},
  "reversed_method"    => {method_keys("if ('POST' === req.method) { req.query.post; } else { req.query.get; }"), ["GET:query:get", "POST:query:post"]},
  "unrelated_method"   => {method_keys("other.method = 'PUT'; if (req.method === 'POST') { req.query.post; } else { req.query.get; }"), ["GET:query:get", "POST:query:post"]},
  "method_conjunction" => {method_keys("if (req.method === 'POST' && req.query.enabled) { req.query.post; } else { req.query.other; }"), ["GET:query:other", "POST:query:enabled", "POST:query:other", "POST:query:post"]},
}
cases.each do |name, (actual, expected)|
  puts({name: name, actual: actual, expected: expected, extra: actual - expected, missing: expected - actual}.to_json)
end
