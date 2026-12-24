require "spec"
require "../../../src/miniparsers/swift_source_index"

describe Noir::SwiftSourceIndex do
  it "keeps trailing closures separate from nested calls and siblings" do
    syntax = Noir::SwiftSourceIndex.new(<<-SWIFT)
      let router = Router()
      router.group("api") { group in
        group.get(
          "café,menu", handler: menu
        ); group.post("submit") { req in save(req) }
      }
      SWIFT
    group, get, post = syntax.calls[1..3]
    get.args.map(&.text).should eq([%("café,menu"), "menu"])
    get.argument("handler").should eq("menu")
    get.scope.should eq(group.body)
    post.scope.should eq(group.body)
    syntax.body(post.body.not_nil!)[0].strip.should eq("req in save(req)")
  end

  it "links a receiver across newlines, comments and trailing closures" do
    syntax = Noir::SwiftSourceIndex.new(<<-SWIFT)
      let api = app.grouped("v1")
        .grouped("users")
      api.get("a") { req in "}" }
        .post(/* comment */ "b", use: save)
      SWIFT
    syntax.calls[1].previous.should eq(0)
    syntax.calls.last.previous.should eq(2)
    syntax.calls.last.args.first.literal.should eq("b")
  end
end
