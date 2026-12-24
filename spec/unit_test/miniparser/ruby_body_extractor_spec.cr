require "spec"
require "../../../src/miniparsers/ruby_body_extractor"

describe Noir::RubyBodyExtractor do
  it "tracks body reads in execution order and invalidates bindings" do
    source = <<-RUBY
      raw = request.body.read()
      data = JSON.parse(
        raw, symbolize_names: true
      )
      data.fetch(:one); data = data[:nested]; data[:ignored]
      JSON.parse(request.body.read).dig('two', 'child')
      raw = File.read("example"); JSON.parse(raw)[:ignored]
      RUBY
    Noir::RubyBodyExtractor.extract(source).map(&.name).should eq(%w[one nested two])
  end
end
