require "spec"
require "../../../src/miniparsers/keystone"

describe Noir::Keystone do
  it "uses the defaults only for omitted options and ignores unrelated factories" do
    source = <<-JS
      const { config: make } = require('@keystone-6/core')
      config({ graphql: { path: '/other' } })
      module.exports = make({ lists })
      JS
    configs = Noir::Keystone.extract(source, "keystone.js")
    configs.map(&.graphql).should eq ["/api/graphql"]
    configs.map(&.ui).should eq ["/"]
  end

  it "honors disabled UI and avoids fallback routes for dynamic configuration" do
    source = <<-TS
      import * as ks from '@keystone-6/core'
      ks.config({ graphql: { path: process.env.PATH }, ui: { isDisabled: true } })
      ks.config({ graphql: { path: '/ignored' }, ...options })
      TS
    configs = Noir::Keystone.extract(source, "keystone.ts")
    configs.size.should eq 2
    configs.each do |config|
      config.graphql.should be_nil
      config.ui.should be_nil
    end
  end

  it "checks each destructured import against the same literal mask and module boundary" do
    source = <<-JS
      const doc = "const { config: fake } = require('@keystone-6/core')"
      const {config: nested} = require('@keystone-6/core')['other']
      const {config: real} = require('@keystone-6/core')
      fake({})
      nested({})
      real({})
      JS
    Noir::Keystone.extract(source, "keystone.js").map(&.line).should eq [6]
  end

  it "resolves computed section and path keys and preserves unknown overrides" do
    configs = Noir::Keystone.extract(<<-JS, "keystone.js")
      import { config } from '@keystone-6/core'
      const key = 'basePath'
      config({ ['ui']: { [key]: '/desk' } })
      config({ ui: { basePath: '' } })
      config({ ui: { [key]: '/unknown', [other]: value } })
      JS
    configs.map(&.ui).should eq ["/desk", "/", nil]
    configs.map(&.graphql).uniq!.should eq ["/api/graphql"]
  end

  it "follows static namespace config calls without guessing computed factories" do
    source = <<-JS
      import * as ks from '@keystone-6/core'
      ks['config']({ui:{basePath:'/portal'}})
      ks /* admin */ .config({ui:{basePath:'/editor'}})
      const key = 'config' as const
      ks[key]({ui:{basePath:'/typed'}})
      ks[choose()]({})
      ks.local.config({})
      JS
    Noir::Keystone.extract(source, "keystone.ts").map(&.ui).should eq %w[/portal /editor /typed]
  end
end
