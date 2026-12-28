require "../../spec_helper"
require "../../../src/miniparsers/meteor"

describe Noir::Meteor do
  it "separates method and publication names and skips dynamic registrations" do
    routes = Noir::Meteor.new(<<-JS).extract("server.js")
      import { Meteor } from "meteor/meteor"
      const name = "work"
      Meteor.methods({ work(id) {}, [getKey()]() {}, invalid: 5 })
      Meteor.publish(name, function (limit) {})
      Meteor.publish(null, function () {})
      Meteor.publish(other, function () {})
      JS
    routes.map(&.path).should eq ["ws://meteor/method/work", "ws://meteor/publication/work"]
    routes.map(&.arguments).should eq [["id"], ["limit"]]
  end

  it "excludes other imports, nested declarations and client calls" do
    Noir::Meteor.new(<<-JS).extract("app.js").should be_empty
      import { WebApp } from "other"
      WebApp.handlers.use("/unrelated", (req, res) => {})
      function stub(Meteor) { Meteor.methods({ local() {} }) }
      Meteor.call("job")
      Meteor.subscribe("feed")
      JS
  end
end
