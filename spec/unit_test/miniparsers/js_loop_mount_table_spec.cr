require "spec"
require "../../../src/miniparsers/js_loop_mount_table"

private def loop_mounts(source : String, routers = %w[users orders]) : Array(Tuple(String, String))
  Noir::JSLoopMountTable.expand(source, routers.to_set).values.flatten.map { |m| {m.prefix, m.router} }
end

private def routers_header : String
  "const express = require('express');\nconst app = express();\n" \
  "const users = express.Router();\nconst orders = express.Router();\n"
end

describe Noir::JSLoopMountTable do
  it "expands Object.entries over a const object table" do
    src = routers_header + "const modules = { '/users': users, '/orders': orders };\n" \
                           "for (const [prefix, router] of Object.entries(modules)) {\n  app.use(prefix, router);\n}\n"
    loop_mounts(src).should eq([{"/users", "users"}, {"/orders", "orders"}])
  end

  it "keys each expansion on the .use receiver" do
    src = routers_header + "for (const [p, r] of [['/users', users]]) app.use(p, r);\n"
    result = Noir::JSLoopMountTable.expand(src, %w[users orders].to_set)
    result.keys.map { |at| src[at, 3] }.should eq(["app"])
  end

  it "expands an array of pairs and the forEach forms" do
    loop_mounts(routers_header + "const t = [['/users', users]];\nt.forEach(([p, r]) => app.use(p, r));\n")
      .should eq([{"/users", "users"}])
    loop_mounts(routers_header + "const t = { \"/orders\": orders };\nObject.entries(t).forEach(([p, r]) => {\n  app.use(p, r);\n});\n")
      .should eq([{"/orders", "orders"}])
  end

  it "accepts a Router imported from express" do
    src = "const { Router } = require('express');\nconst app = require('express')();\nconst users = Router();\n" \
          "for (const [p, r] of Object.entries({ '/users': users })) app.use(p, r);\n"
    loop_mounts(src).should eq([{"/users", "users"}])
  end

  it "leaves uncertain loops alone" do
    body = "for (const [p, r] of Object.entries(t)) {\n  app.use(p, r);\n}\n"
    # mutated, exported, a non-router entry, a non-literal prefix
    loop_mounts(routers_header + "const t = { '/users': users };\nt['/x'] = orders;\n" + body).should be_empty
    loop_mounts(routers_header + "const t = { '/users': users };\n" + body + "module.exports = t;\n").should be_empty
    loop_mounts(routers_header + "const t = { '/users': users, '/h': handler };\n" + body).should be_empty
    loop_mounts(routers_header + "const t = { [base]: users };\n" + body).should be_empty
    # a body doing more than the mount
    loop_mounts(routers_header + "const t = { '/users': users };\nfor (const [p, r] of Object.entries(t)) {\n  log(p);\n  app.use(p, r);\n}\n").should be_empty
    # a reassigned router, a table declared inside a function, `let`
    loop_mounts(routers_header + "users = other;\nconst t = { '/users': users };\n" + body).should be_empty
    loop_mounts(routers_header + "function f() {\n  const t = { '/users': users };\n  " + body + "}\n").should be_empty
    loop_mounts(routers_header + "let t = { '/users': users };\n" + body).should be_empty
    # a repeated key keeps only its last value
    loop_mounts(routers_header + "const t = { '/users': users, '/users': orders };\n" + body).should be_empty
    # an array table walked through Object.entries yields indexes
    loop_mounts(routers_header + "const t = [['/users', users]];\n" + body).should be_empty
  end

  it "needs a router the parser built from express" do
    src = routers_header + "for (const [p, r] of Object.entries({ '/users': users })) app.use(p, r);\n"
    loop_mounts(src, [] of String).should be_empty
    loop_mounts(src.gsub("express.Router()", "makeRouter()")).should be_empty
  end
end
