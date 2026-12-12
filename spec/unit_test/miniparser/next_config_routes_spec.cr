require "../../spec_helper"
require "../../../src/miniparsers/next_config_routes"

private def rules(source : String, path : String = "next.config.js")
  Noir::NextConfigRoutes.extract(source, path).map { |rule| {rule.table, rule.phase, rule.source, rule.destination} }
end

describe Noir::NextConfigRoutes do
  describe ".extract" do
    it "reads a rewrites() array off module.exports" do
      source = <<-JS
        module.exports = {
          async rewrites() {
            return [{ source: '/legacy', destination: '/api/hello' }]
          },
        }
        JS
      found = Noir::NextConfigRoutes.extract(source, "next.config.js")
      found.map { |rule| {rule.table, rule.phase, rule.source, rule.destination, rule.line} }.should eq([{"rewrites", "afterFiles", "/legacy", "/api/hello", 3}])
    end

    it "reads the phases of an object return and a redirects arrow" do
      source = <<-JS
        module.exports = {
          redirects: async () => [{ source: '/go', destination: '/x', permanent: false }],
          async rewrites() {
            return {
              beforeFiles: [{ source: '/b', destination: '/x' }],
              fallback: [{ source: '/f', destination: '/x' }],
            }
          },
        }
        JS
      rules(source).should eq([
        {"redirects", "", "/go", "/x"},
        {"rewrites", "beforeFiles", "/b", "/x"},
        {"rewrites", "fallback", "/f", "/x"},
      ])
    end

    it "follows export default through a same-file binding wrapped in one plugin call" do
      source = <<-TS
        import type { NextConfig } from 'next'
        const nextConfig: NextConfig = {
          async rewrites() {
            return [{ source: '/a', destination: '/b', basePath: false, has: [{ type: 'query', key: 'x' }] }]
          },
        }
        export default withPlugin(nextConfig)
        TS
      found = Noir::NextConfigRoutes.extract(source, "next.config.ts")
      found.size.should eq(1)
      found[0].base_path.should be_false
      found[0].conditional.should be_true
    end

    it "keeps literal rules and stops at the first spread, env, interpolated or shorthand one" do
      ["...extra", "{ source: process.env.P, destination: '/x' }", "{ source: `/t/${name}`, destination: '/x' }",
       "{ source, destination: '/x' }", "{ source: '/s', destination: process.env.D }"].each do |unknown|
        source = <<-JS
          module.exports = {
            async rewrites() {
              return {
                fallback: [{ source: '/late', destination: '/x' }],
                beforeFiles: [{ source: `/plain`, destination: '/x' }, { source: '/kept', destination: '/x' }, #{unknown}],
                afterFiles: [{ source: '/after', destination: '/x' }],
              }
            },
          }
          JS
        rules(source).map(&.[2]).should eq(["/plain", "/kept"])
      end
    end

    it "reads no rewrite phase when the phase object has a spread" do
      rules(<<-JS).should be_empty
        module.exports = {
          async rewrites() { return { ...shared, afterFiles: [{ source: '/a', destination: '/b' }] } },
        }
        JS
    end

    it "leaves out a conditional body, a returned call and a table a later spread may replace" do
      rules(<<-JS).should be_empty
        module.exports = {
          async rewrites() {
            if (process.env.P) return [{ source: '/a', destination: '/b' }]
            return []
          },
          redirects: async () => build(),
        }
        JS
      rules(<<-JS).should be_empty
        module.exports = {
          async rewrites() { return [{ source: '/a', destination: '/b' }] },
          ...shared,
        }
        JS
    end

    it "leaves out a config that is exported twice, reassigned or built by a function" do
      rules(<<-JS).should be_empty
        module.exports = { async rewrites() { return [{ source: '/a', destination: '/b' }] } }
        module.exports = other
        JS
      rules(<<-JS).should be_empty
        const config = { async rewrites() { return [{ source: '/a', destination: '/b' }] } }
        config.rewrites = undefined
        module.exports = config
        JS
      rules(<<-JS).should be_empty
        module.exports = (phase) => ({ async rewrites() { return [{ source: '/a', destination: '/b' }] } })
        JS
    end
  end

  describe ".alternatives" do
    it "converts path-to-regexp params to Noir syntax" do
      Noir::NextConfigRoutes.alternatives("/a/:id").should eq([{"/a/{id}", Set{"id"}}])
      Noir::NextConfigRoutes.alternatives("/num/:id(\\d+)").should eq([{"/num/{id}", Set{"id"}}])
      Noir::NextConfigRoutes.alternatives("/x/:rest+").should eq([{"/x/{*rest}", Set{"rest"}}])
    end

    it "adds the bare route for a trailing optional or zero-or-more param" do
      Noir::NextConfigRoutes.alternatives("/old/:path*").should eq([{"/old", Set(String).new}, {"/old/{*path}", Set{"path"}}])
      Noir::NextConfigRoutes.alternatives("/:lang?").should eq([{"/", Set(String).new}, {"/{lang}", Set{"lang"}}])
    end

    it "returns nil for patterns it cannot write as Noir routes" do
      ["/(.*)", "/x/:p(.*)", "/:a?/b", "/foo-:id", "https://example.com/x", "/x/:p([^/]+)"].each do |pattern|
        Noir::NextConfigRoutes.alternatives(pattern).should be_nil
      end
    end
  end

  describe ".sample_path" do
    it "fills the params the source binds and drops absent optional ones" do
      sample = Noir::NextConfigRoutes::SAMPLE_VALUE
      Noir::NextConfigRoutes.sample_path("/api/post/:pid", Set{"pid"}).should eq("/api/post/#{sample}")
      Noir::NextConfigRoutes.sample_path("/api/files/:path*", Set(String).new).should eq("/api/files")
    end

    it "returns nil for an unbound param or an external destination" do
      Noir::NextConfigRoutes.sample_path("/api/:other", Set{"pid"}).should be_nil
      Noir::NextConfigRoutes.sample_path("https://example.com/:pid", Set{"pid"}).should be_nil
    end
  end
end
