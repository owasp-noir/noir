require "../../spec_helper"
require "../../../src/miniparsers/google_functions_framework"

describe Noir::GoogleFunctionsFramework do
  it "tracks namespace imports, request bodies and registration lines" do
    source = <<-TS
      import * as ff from '@google-cloud/functions-framework'
      const fn = (input: Request, res: Response) => res.send(read(input.query.key))
      ff.http('lookup', fn)
      ff.cloudEvent('event', fn)
      unrelated.http('other', fn)
      TS
    targets = Noir::GoogleFunctionsFramework.extract(source, "main.mts", callees: true)
    targets.map { |t| {t.name, t.line} }.should eq([{"lookup", 3}])
    handler = targets.first.handler.not_nil!
    handler.body_line.should eq(2)
    handler.callees.map(&.first).should contain("read")
  end

  it "ignores comments, strings, dynamic names and shadowed calls" do
    source = <<-JS
      const {http} = require('@google-cloud/functions-framework')
      // http('dead', fn)
      const example = "http('string', fn)"
      http(`task-${n}`, fn)
      function wrapper(http) { http('shadow', fn) }
      http('bad/name', fn)
      http('trailing-', fn)
      http('live', fn)
      JS
    Noir::GoogleFunctionsFramework.extract(source, "index.cjs").map(&.name).should eq(["live"])
  end

  it "rejects destructuring from a nested export" do
    source = <<-JS
      const {http} = require('@google-cloud/functions-framework').other
      http('hidden', fn)
      JS
    Noir::GoogleFunctionsFramework.extract(source, "index.js").should be_empty
  end

  it "accepts only static HTTP members on a known namespace" do
    source = <<-JS
      import * as ff from '@google-cloud/functions-framework'
      const key = 'http'
      let dynamic = 'http'
      ff[key]('first', fn)
      ff['http']('second', fn)
      ff /* note */ .http('third', fn)
      ff[dynamic]('mutable', fn)
      ff[later]('early', fn)
      const later = 'http'
      other[key]('foreign', fn)
      JS
    Noir::GoogleFunctionsFramework.extract(source, "index.js").map(&.name).should eq %w[first second third]
  end
end
