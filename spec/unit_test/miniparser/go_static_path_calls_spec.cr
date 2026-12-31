require "spec"
require "../../../src/miniparsers/go_route_extractor_ts"

private def static_path_value(expression : String, imports = "", preamble = "")
  source = "package app\n#{imports}\n#{preamble}\nvar result = #{expression}\n"
  Noir::TreeSitterGoRouteExtractor.extract_string_values(source)["result"]?
end

describe "Go static path calls" do
  it "round 01 resolves a renamed fmt import" do
    static_path_value(%q(f.Sprintf("/%s", "items")), %q(import f "fmt")).should eq("/items")
  end

  it "round 02 resolves a renamed strings import" do
    static_path_value(%q(s.ToLower("/ITEMS")), %q(import s "strings")).should eq("/items")
  end

  it "round 03 resolves a renamed path import" do
    static_path_value(%q(p.Join("/api", "items")), %q(import p "path")).should eq("/api/items")
  end

  it "round 04 rejects unrelated imports using a standard qualifier" do
    static_path_value(%q(path.Join("/api", "ghost")), %q(import path "example.com/custom")).should be_nil
  end

  it "round 05 rejects a package variable named fmt" do
    static_path_value(%q(fmt.Sprintf("/%s", "ghost")), "", "var fmt formatter").should be_nil
  end

  it "round 06 rejects a package variable named strings" do
    static_path_value(%q(strings.TrimPrefix("/ghost", "/")), "", "var strings trimmer").should be_nil
  end

  it "round 07 does not expose a blank imported package" do
    static_path_value(%q(fmt.Sprintf("/%s", "ghost")), %q(import _ "fmt")).should be_nil
  end

  it "round 08 does not expose the original name of a dot import" do
    static_path_value(%q(path.Join("/api", "ghost")), %q(import . "path")).should be_nil
  end

  it "round 09 folds helpers from a dot imported strings package" do
    static_path_value(%q(TrimPrefix("prefix/items", "prefix")), %q(import . "strings")).should eq("/items")
  end

  it "round 10 folds Sprint from a dot imported fmt package" do
    static_path_value(%q(Sprint("/api", "/items")), %q(import . "fmt")).should eq("/api/items")
  end
end
