require "spec"
require "../../../src/miniparsers/symfony_route_imports"

private def symfony_imports(sources : Hash(String, String))
  imports = Noir::SymfonyRouteImports.new
  imports.collect(sources.keys) { |path| sources[path] }
  imports
end

describe Noir::SymfonyRouteImports do
  it "expands a later YAML import in place and ignores a cycle back to the root" do
    imports = symfony_imports({
      "config/routes.yaml" => <<-YAML,
        early: {resource: ../src/, prefix: /old}
        nested: {resource: parts/pages.yaml, prefix: /pages}
        YAML
      "config/parts/pages.yaml" => <<-YAML,
        cycle: {resource: ../routes.yaml, name_prefix: recursive_}
        current: {resource: ../../src/, prefix: /new, methods: POST}
        YAML
    })
    mounts = imports.mounts_for("src/Page.php")
    mounts.size.should eq(1)
    mounts.first.chain.map(&.prefix).should eq(["/pages", "/new"])
    mounts.first.methods_for(["GET"]).should eq(["POST"])
  end

  it "replaces a repeated import by name while preserving a differently named copy" do
    imports = symfony_imports({
      "config/routes.yaml" => <<-YAML,
        first: {resource: parts/pages.yaml, prefix: /old}
        second: {resource: parts/pages.yaml, prefix: /current, methods: []}
        other: {resource: parts/pages.yaml, prefix: /other, name_prefix: other_}
        YAML
      "config/parts/pages.yaml" => "page: {path: /page, methods: [GET]}",
    })
    mounts = imports.mounts_for("config/parts/pages.yaml")
    mounts.to_h { |mount| {mount.chain.first.prefix, mount.methods_for(["GET"])} }.should eq({
      "/current" => ["ANY"],
      "/other"   => ["GET"],
    })
  end
end
