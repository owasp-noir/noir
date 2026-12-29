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

  it "visits only the server arm of a client guard" do
    routes = Noir::Meteor.new(<<-JS).extract("app.js")
      import {Meteor as M} from 'meteor/meteor'
      if (M.isClient) M.methods({stub(){}}); else M.methods({live(){}})
      if (!M.isServer) { M.methods({bad(){}}) } else { M.methods({ok(){}}) }
      if (unrelated) {} else M.methods({unknown(){}})
      JS
    routes.map(&.path).should eq ["ws://meteor/method/live", "ws://meteor/method/ok"]
  end

  it "resolves static computed names without guessing runtime keys" do
    routes = Noir::Meteor.new(<<-JS).extract("server.js")
      const name = 'preview'
      Meteor.methods({['save.item'](id){}, [name]: function(page){}, [getName()](){} })
      JS
    routes.map(&.path).should eq ["ws://meteor/method/save.item", "ws://meteor/method/preview"]
    routes.map(&.arguments).should eq [["id"], ["page"]]
  end

  it "keeps computed WebApp properties separate and resolves constant publication keys" do
    routes = Noir::Meteor.new(<<-JS).extract("server.js")
      import { Meteor as Hub } from "meteor/meteor"
      import { WebApp } from "meteor/webapp"
      const key = "publish"
      Hub['methods']({ sync() {} })
      Hub[key]("items", function(limit) {})
      Hub.startup(() => { const key = "other"; Hub[key]("shadow", function() {}) })
      WebApp['handlers']['get']('/ok', (req,res)=>{})
      WebApp['handlers.get']('/bad', (req,res)=>{})
      WebApp[choose()].get('/dynamic', (req,res)=>{})
      JS
    routes.map(&.path).should eq %w[ws://meteor/method/sync ws://meteor/publication/items /ok]
  end
end
