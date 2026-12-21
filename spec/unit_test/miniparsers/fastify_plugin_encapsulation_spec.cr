require "spec"
require "../../../src/miniparsers/fastify_plugin_encapsulation"

private def skip(source : String) : Bool?
  Noir::FastifyPluginEncapsulation.skip_override(source)
end

private FP = "const fp = require('fastify-plugin')\n"

describe Noir::FastifyPluginEncapsulation do
  it "skips override for a fastify-plugin wrap with a version string or no options" do
    skip(FP + "module.exports = fp(async (f) => { f.get('/x', h) }, '5.x')\n").should be_true
    skip(FP + "module.exports = fp(async function (f) { f.get('/x', h) })\n").should be_true
    skip("module.exports = require('fastify-plugin')(async (f) => { f.get('/x', h) })\n").should be_true
  end

  it "follows any local name bound to the package" do
    skip("const wrap = require('fastify-plugin')\nasync function p (f) {}\nmodule.exports = wrap(p)\n").should be_true
    skip("import fastifyPlugin from 'fastify-plugin'\nexport default fastifyPlugin(async (f) => {}, { name: 'a' })\n").should be_true
    skip("import { fastifyPlugin as wrap } from 'fastify-plugin'\nexport default wrap<Opts>(async (f) => {})\n").should be_true
    skip("const { fastifyPlugin } = require('fastify-plugin')\nmodule.exports = fastifyPlugin(async (f) => {})\n").should be_true
  end

  it "reads an exported local bound to the wrap" do
    skip(FP + "const plugin = fp(async (f) => {})\nmodule.exports = plugin\n").should be_true
    skip(FP + "const plugin = fp(async (f) => {}, { encapsulate: true })\nexport default plugin;\n").should be_false
  end

  it "reads a skip-override symbol set on the export" do
    skip("async function manual (f) {}\nmanual[Symbol.for('skip-override')] = true\nmodule.exports = manual\n").should be_true
    skip("async function other (f) {}\nother[Symbol.for('skip-override')] = true\nmodule.exports = manual\n").should be_nil
  end

  it "keeps encapsulation when the options ask for it" do
    skip(FP + "module.exports = fp(async (f) => {}, { encapsulate: true, name: 'x' })\n").should be_false
    skip(FP + "module.exports = fp(async (f) => {}, { 'encapsulate': true })\n").should be_false
    skip(FP + "module.exports = fp(async (f) => {}, { encapsulate: false })\n").should be_true
  end

  it "returns nil when the options or the export cannot be read" do
    skip(FP + "module.exports = fp(async (f) => {}, opts)\n").should be_nil
    skip(FP + "module.exports = fp(async (f) => {}, { encapsulate: flag })\n").should be_nil
    skip(FP + "module.exports = fp(async (f) => {}, { ...base })\n").should be_nil
    skip(FP + "module.exports = wrap(async (f) => {})\n").should be_nil
    skip(FP + "module.exports = fp(a)\nmodule.exports = fp(b)\n").should be_nil
    skip("const fp = require('./fp')\nmodule.exports = fp(async (f) => {})\n").should be_nil
    skip("module.exports = async (f) => { f.get('/x', h) }\n").should be_nil
  end

  it "ignores bindings and exports inside comments and strings" do
    skip("// const fp = require('fastify-plugin')\nmodule.exports = fp(async (f) => {})\n").should be_nil
    skip(FP + "const s = 'module.exports = fp(a)'\nmodule.exports = async (f) => {}\n").should be_nil
  end
end
