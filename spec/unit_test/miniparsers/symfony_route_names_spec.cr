require "spec"
require "../../../src/miniparsers/symfony_route_names"

private alias Names = Noir::SymfonyRouteNames

private def claim(*ranks : Int32, php : Bool = true, declared : Bool = php, certain : Bool = true, environment : String? = nil, group : UInt64 = 0_u64, app : String = "/app/")
  Names::Claim.new(app, "home", ranks.to_a.map { |rank| Names::Step.new(rank, group) }, environment, php, declared, certain)
end

private def replaced(*claims : Names::Claim) : Array(Bool)
  names = Names.new
  claims.each { |own| names.add(own) }
  claims.to_a.map { |own| names.replaced?(own) }
end

describe Noir::SymfonyRouteNames do
  it "keeps the route added last, however deep its file is imported" do
    replaced(claim(0, 1), claim(1, 0), claim(0, 1, 5)).should eq([true, false, true])
    replaced(claim(0, app: "/a/"), claim(1, app: "/b/")).should eq([false, false])
  end

  it "drops a route of YAML or an attribute only for a certain PHP one" do
    replaced(claim(0, php: false), claim(1)).should eq([true, false])
    replaced(claim(0, php: false), claim(1, php: false)).should eq([false, false])
    replaced(claim(0, php: false), claim(1, certain: false)).should eq([false, false])
    replaced(claim(0), claim(1, php: false)).should eq([true, false])
    # An attribute route that a PHP import mounts.
    replaced(claim(0, declared: false), claim(1, php: false)).should eq([true, false])
    replaced(claim(0, declared: false), claim(1, declared: false, group: 7_u64)).should eq([false, false])
  end

  it "drops a PHP route whose place is not known when its name is taken" do
    replaced(claim(0), claim(1, group: 7_u64)).should eq([true, true])
    replaced(claim(0, group: 7_u64), claim(1, group: 7_u64)).should eq([true, false])
    replaced(claim(0, php: false), claim(1, group: 7_u64)).should eq([false, true])
  end

  it "drops a PHP route that a name which is not known may be" do
    named = ->(rank : Int32, name : String) { claim(rank).copy_with(name: name) }
    replaced(named.call(0, "home"), named.call(1, "\0")).should eq([true, false])
    replaced(named.call(0, "\0"), named.call(1, "home")).should eq([true, false])
    replaced(named.call(0, "app_home"), named.call(1, "app_\0"), named.call(2, "page\0"), named.call(3, "pa\0")).should eq([true, false, true, false])
    replaced(named.call(0, "home"), named.call(1, "app_\0"), named.call(2, "\0.en")).should eq([false, true, false])
    replaced(claim(0, php: false), named.call(1, "\0")).should eq([false, false])
    # Only the names that end with a locale.
    unread = named.call(1, "home.\0").copy_with(of_locale: true)
    replaced(named.call(0, "home.en").copy_with(localized: true), unread).first.should be_true
    replaced(named.call(0, "home.show"), unread).first.should be_false
  end

  it "keeps the shared route next to an environment's" do
    replaced(claim(0), claim(1, environment: "prod")).should eq([false, false])
    replaced(claim(0, environment: "prod"), claim(1)).should eq([true, false])
  end
end
