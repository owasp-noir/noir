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

describe "Go static string operations" do
  [
    {11, "trims Go Unicode whitespace", %q(strings.TrimSpace("\u0085\u00a0/api\u3000")), "/api"},
    {12, "trims a Unicode cutset", %q(strings.Trim("é/apié", "é")), "/api"},
    {13, "trims only the left cutset", %q(strings.TrimLeft("--/api--", "-")), "/api--"},
    {14, "trims only the right cutset", %q(strings.TrimRight("/api--", "-")), "/api"},
    {15, "folds ASCII title case", %q(strings.ToTitle("/api")), "/API"},
    {16, "repeats static segments", %q(strings.Repeat("/api", 2)), "/api/api"},
    {17, "keeps zero repetitions empty", %q(strings.Repeat("/api", 0)), ""},
    {18, "rejects negative repetition counts", %q(strings.Repeat("/api", -1)), nil},
    {19, "bounds repetition allocations", %q(strings.Repeat("x", 1000000000)), nil},
    {20, "does not allocate an empty repeated string", %q(strings.Repeat("", 9223372036854775807)), ""},
    {21, "replaces every literal match", %q(strings.ReplaceAll("/old/old", "old", "new")), "/new/new"},
    {22, "limits literal replacements", %q(strings.Replace("/a/a/a", "a", "b", 2)), "/b/b/a"},
    {23, "keeps zero replacement counts", %q(strings.Replace("/a/a", "a", "b", 0)), "/a/a"},
    {24, "treats negative replacement counts as unlimited", %q(strings.Replace("/a/a", "a", "b", -2)), "/b/b"},
    {25, "inserts empty matches at Unicode boundaries", %q(strings.ReplaceAll("é", "", "/")), "/é/"},
    {26, "bounds replacement growth", %q(strings.ReplaceAll(strings.Repeat("a", 32768), "a", "bbbb")), nil},
    {27, "keeps replacements without a match", %q(strings.ReplaceAll("/api", "missing", "new")), "/api"},
    {28, "rejects a replacement with missing arguments", %q(strings.ReplaceAll("/api", "a")), nil},
    {29, "joins an empty string slice", %q(strings.Join([]string{}, "/")), ""},
    {30, "recognizes a commented slice element type", %q(strings.Join([] /* segments */ string{"", "api"}, "/")), "/api"},
  ].each do |round, description, expression, expected|
    it "round #{round} #{description}" do
      static_path_value(expression).should eq(expected)
    end
  end
end

describe "Go static path and scalar helpers" do
  [
    {31, "reads a basename after trailing slashes", %q(path.Base("/api/items///")), "items"},
    {32, "cleans a directory name", %q(path.Dir("/api/../v1/items")), "/v1"},
    {33, "reads only the last extension", %q(path.Ext("/v1/items.tar.gz")), ".gz"},
    {34, "retains the root basename", %q(path.Base("///")), "/"},
    {35, "treats a dotfile as an extension", %q(path.Ext("/api/.env")), ".env"},
    {36, "escapes path segments using Go reserved characters", %q(url.PathEscape("a/b c+@:&=$,;?")), "a%2Fb%20c+@:&=$%2C%3B%3F"},
    {37, "escapes query components including plus signs", %q(url.QueryEscape("a b+c/é")), "a+b%2Bc%2F%C3%A9"},
    {38, "formats integer versions", %q(strconv.Itoa(42)), "42"},
    {39, "formats integers in an explicit base", %q(strconv.FormatInt(255, 16)), "ff"},
    {40, "keeps the full unsigned range", %q(strconv.FormatUint(18446744073709551615, 16)), "ffffffffffffffff"},
    {41, "formats signed integer versions", %q(strconv.Itoa(-42)), "-42"},
    {42, "unwraps a builtin string conversion", %q(string("/api")), "/api"},
    {43, "converts an integer code point to a string", %q(string(0x754c)), "界"},
    {44, "converts a literal byte slice", %q(string([]byte{47, 97, 112, 105})), "/api"},
    {45, "rejects invalid numeric formatting bases", %q(strconv.FormatInt(42, 1)), nil},
  ].each do |round, description, expression, expected|
    it "round #{round} #{description}" do
      static_path_value(expression).should eq(expected)
    end
  end
end
