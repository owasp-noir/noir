require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/symfony_parameters"

private def symfony_parameter_bag(yaml : String, env : Bool = false) : Analyzer::Php::SymfonyParameters::Bag
  bag = Analyzer::Php::SymfonyParameters::Bag.new("/app")
  Analyzer::Php::SymfonyParameters.load(bag, yaml, env)
  bag
end

describe Analyzer::Php::SymfonyParameters do
  it "resolves certain references, nested and embedded, and unescapes %%" do
    bag = symfony_parameter_bag(<<-YAML)
      parameters:
        base: /base
        v2: '%base%/v2'
        version: 3
        ratio: 1.5
        whole: 2.0
        tenant: acme
      YAML
    bag.resolve("%v2%/n").should eq("/base/v2/n")
    bag.resolve("/t-%tenant%/v%version%/%ratio%/%whole%").should eq("/t-acme/v3/1.5/2")
    bag.resolve("/100%%/x").should eq("/100%/x")
    bag.resolve("/plain").should eq("/plain")
  end

  it "keeps a path with any uncertain reference as written" do
    bag = symfony_parameter_bag(<<-YAML)
      parameters:
        a: '%b%'
        b: '%a%'
        flag: true
        list: [1]
        tagged: !php/const App\\Foo::BAR
        with_env: '/e-%env(X)%'
        escaped: '50%%'
        mode: /base
        ok: /ok
      when@dev:
        parameters:
          mode: /dev
          dev_only: /dev
      YAML
    %w[%a% %flag% %list% %tagged% %with_env% %escaped% %mode% %dev_only% %missing% %env(X)% %kernel.project_dir%].each do |ref|
      bag.resolve("#{ref}/x").should eq("#{ref}/x")
    end
    bag.resolve("%ok%/%missing%/%%").should eq("%ok%/%missing%/%%")
  end

  it "resolves a key defined twice with one value, not with two" do
    bag = symfony_parameter_bag("parameters: {same: /s, split: /one}")
    Analyzer::Php::SymfonyParameters.load(bag, "parameters: {same: /s, split: /two}", false)
    bag.resolve("%same%").should eq("/s")
    bag.resolve("%split%").should eq("%split%")
    symfony_parameter_bag("parameters: {p: /p}", env: true).resolve("%p%").should eq("%p%")
  end

  it "scopes parameters to the app whose config defines them" do
    repo = File.expand_path("/repo")
    elsewhere = File.expand_path("/elsewhere")
    files = {
      "#{repo}/config/services.yaml"              => "parameters: {p: /outer}",
      "#{repo}/config/packages/prod/extra.yaml"   => "parameters: {q: /q}",
      "#{repo}/config/routes.yaml"                => "parameters: {path: /route}",
      "#{repo}/apps/inner/config/services.yaml"   => "parameters: {p: /inner}",
      "#{repo}/apps/inner/config/packages/a.yaml" => "framework: {}",
    }
    bags = Analyzer::Php::SymfonyParameters.collect(files.keys) { |path| files[path] }
    bags.map(&.root).sort!.should eq([repo, "#{repo}/apps/inner"])
    resolve = ->(text : String, file : String) { Analyzer::Php::SymfonyParameters.resolve(bags, text, file) }
    resolve.call("%p%/x", "#{repo}/src/C.php").should eq("/outer/x")
    resolve.call("%p%/x", "#{repo}/apps/inner/src/C.php").should eq("/inner/x")
    resolve.call("%p%/x", "#{elsewhere}/src/C.php").should eq("%p%/x")
    resolve.call("%q%", "#{repo}/src/C.php").should eq("%q%")
    resolve.call("%path%", "#{repo}/src/C.php").should eq("%path%")
    Analyzer::Php::SymfonyParameters.env_file?("services_dev.yaml").should be_true
    Analyzer::Php::SymfonyParameters.env_file?("services.yaml").should be_false
  end
end
