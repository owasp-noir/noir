require "spec"
require "../../../src/miniparsers/webrick_extractor"

describe Noir::WebrickExtractor do
  it "projects case guards onto a renamed request and ignores unrelated strings" do
    source = <<-RUBY
      server.mount_proc(
        '/example'
      ) do |input, out|
        out.body = 'DELETE'
        case input.request_method
        when 'GET'
          input.query['page']
        when 'POST'
          input.cookies.find { |cookie| cookie.name.eql?('key') }
          JSON.parse(input.body.to_s)['x']
        end
      end
      RUBY
    handlers = Noir::WebrickExtractor.handlers(Noir::RubySourceIndex.parse(source).calls.first)
    handlers.map(&.verb).should eq(["GET", "POST"])
    Noir::WebrickExtractor.parameters(handlers.first).map(&.name).should eq(["page"])
    Noir::WebrickExtractor.parameters(handlers.last).map(&.name).should eq(["key", "x"])
  end
end
