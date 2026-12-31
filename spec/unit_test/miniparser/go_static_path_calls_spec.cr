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

describe "Go static format operations" do
  [
    {46, "formats a segment without requiring a slash", %q(fmt.Sprintf("v%02d", 3)), "v03"},
    {47, "keeps Sprint without arguments empty", %q(fmt.Sprint()), ""},
    {48, "prints mixed strings and integers", %q(fmt.Sprint("/v", 2, "/items")), "/v2/items"},
    {49, "prints boolean segments", %q(fmt.Sprint("/enabled/", true)), "/enabled/true"},
    {50, "separates consecutive non-string Sprint arguments", %q(fmt.Sprint(1, 2, "/v", 3, 4)), "1 2/v3 4"},
    {51, "formats a negative decimal", %q(fmt.Sprintf("/v%d", -42)), "/v-42"},
    {52, "pads after the negative sign", %q(fmt.Sprintf("/v%05d", -42)), "/v-0042"},
    {53, "quotes ASCII strings with Go escapes", %q(fmt.Sprintf("/%q", "a\n\"b")), "/\"a\\n\\\"b\""},
    {54, "hex encodes string bytes", %q(fmt.Sprintf("/%x", "é")), "/c3a9"},
    {55, "hex encodes string bytes in uppercase", %q(fmt.Sprintf("/%X", "é")), "/C3A9"},
    {56, "spaces hexadecimal byte pairs", %q(fmt.Sprintf("/% x", "ab")), "/61 62"},
    {57, "left aligns format fields", %q(fmt.Sprintf("/%-4s/", "x")), "/x   /"},
    {58, "includes a requested positive sign", %q(fmt.Sprintf("/%+d", 2)), "/+2"},
    {59, "includes a requested sign space", %q(fmt.Sprintf("/% d", 2)), "/ 2"},
    {60, "counts string precision in Unicode code points", %q(fmt.Sprintf("/%.2s", "é界x")), "/é界"},
    {61, "pads integer precision with zeroes", %q(fmt.Sprintf("/%.4d", 12)), "/0012"},
    {62, "keeps alternate hexadecimal prefixes", %q(fmt.Sprintf("/%#x", 255)), "/0xff"},
    {63, "formats a Unicode code point", %q(fmt.Sprintf("/%c", 0x754c)), "/界"},
    {64, "keeps an escaped percent without value slots", %q(fmt.Sprintf("/100%%")), "/100%"},
    {65, "rejects unsupported format verbs", %q(fmt.Sprintf("/%z", "ghost")), nil},
  ].each do |round, description, expression, expected|
    it "round #{round} #{description}" do
      static_path_value(expression).should eq(expected)
    end
  end
end

describe "Go static expression budgets and byte slices" do
  it "round 66 bounds concatenation before allocating the result" do
    static_path_value(%q(strings.Repeat("a", 40000) + strings.Repeat("b", 40000))).should be_nil
  end

  it "round 67 bounds seeded wrapper expansion" do
    source = %(package app\nfunc setup() { r.GET(wrap("#{"a" * 40000}"), h) })
    seed = {"wrap()" => "/#{"b" * 40000}\u0000"}
    Noir::TreeSitterGoRouteExtractor.extract_routes(source, string_seed: seed).should be_empty
  end

  it "round 68 bounds Sprint before concatenating static arguments" do
    static_path_value(%q(fmt.Sprint(strings.Repeat("a", 40000), strings.Repeat("b", 40000)))).should be_nil
  end

  it "round 69 bounds single-element joins" do
    static_path_value(%(strings.Join([]string{"#{"a" * 70000}"}, "/"))).should be_nil
  end

  it "round 70 bounds path joins before cleaning" do
    static_path_value(%q(path.Join(strings.Repeat("a", 40000), strings.Repeat("b", 40000)))).should be_nil
  end

  [
    {71, "supports omitted slice bounds", %q("/api/items"[:4]), "/api"},
    {72, "uses byte offsets in Unicode slices", %q("/é/items"[3:]), "/items"},
    {73, "rejects negative string slice bounds", %q("/api"[-1:]), nil},
    {74, "rejects string slices past the end", %q("/api"[:8]), nil},
    {75, "rejects reversed string slice bounds", %q("/api"[3:1]), nil},
  ].each do |round, description, expression, expected|
    it "round #{round} #{description}" do
      static_path_value(expression).should eq(expected)
    end
  end
end

private def static_path_allocations(size)
  source = String.build do |io|
    io << "package app\nimport \"path\"\nimport \"strings\"\nfunc setup() {\n"
    size.times { |i| io << "r.GET(path.Join(\"/api\", strings.ToLower(\"ITEMS#{i}\")), h)\n" }
    io << "}\n"
  end
  Noir::TreeSitterGoRouteExtractor.extract_routes(source)
  3.times.min_of do
    GC.collect
    before = GC.stats.total_bytes
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).size.should eq(size)
    GC.stats.total_bytes - before
  end
end

describe "Go static helper scope and scaling" do
  it "round 76 rejects grouped package variables with library names" do
    static_path_value(%q(fmt.Sprintf("/%s", "ghost")), "", "var ( fmt formatter )").should be_nil
  end

  it "round 77 preserves parameter shadows of library imports" do
    source = %q(package app; import "path"; func setup(path custom) { r.GET(path.Join("/api", "ghost"), h) })
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).should be_empty
  end

  it "round 78 rejects a shadowed builtin string conversion" do
    static_path_value(%q(string("/ghost")), "", "func string(v interface{}) interface{} { return v }").should be_nil
  end

  it "round 79 resolves forward dependencies inside commented string slices" do
    source = %q(package app; var result = strings.Join([] /* segments */ string{base, "items"}, "/"); const base = "/v1")
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source)["result"]?.should eq("/v1/items")
  end

  it "round 80 keeps helper metadata allocations linear in route count" do
    small = static_path_allocations(100)
    large = static_path_allocations(800)
    large.should be < small * 18
  end
end

describe "Go static format review regressions" do
  [
    {81, "keeps string zero padding with precision", %q(fmt.Sprintf("/%05.2s", "x")), "/0000x"},
    {82, "suppresses signs and prefixes for zero integer precision", %q(fmt.Sprintf("/%+.0d/%#.0x", 0, 0)), "//"},
    {83, "pads base digits before adding alternate prefixes", %q(fmt.Sprintf("/%#05x", 1)), "/0x00001"},
    {84, "uses general formatting flags for integers", %q(fmt.Sprintf("/%+v", 42)), "/42"},
    {85, "combines octal O and alternate form", %q(fmt.Sprintf("/%#O", 42)), "/0o052"},
    {86, "declines unsupported raw quoting flags", %q(fmt.Sprintf("/%#q", "ghost")), nil},
  ].each do |round, description, expression, expected|
    it "round #{round} #{description}" do
      static_path_value(expression).should eq(expected)
    end
  end

  it "round 87 leaves unresolved non-path format messages out of routes" do
    source = %q(package app; func setup(name string) { msg := fmt.Sprintf("title:%s", name); r.GET(msg, h) })
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).should be_empty
  end

  it "round 88 rejects local type aliases with library names" do
    source = %q(package app; func setup() { type path = segment; r.GET(path.Join("/api", "ghost"), h) })
    Noir::TreeSitterGoRouteExtractor.extract_routes(source).should be_empty
  end

  it "round 89 does not assume the origin of an unrelated dot imported helper" do
    static_path_value(%q(Sprintf("/%s", "ghost")), %q(import . "example.com/custom")).should be_nil
  end

  it "round 90 decodes escaped import paths" do
    static_path_value(%q(f.Sprintf("/%s", "items")), %q(import f "\x66mt")).should eq("/items")
  end
end

describe "Go static expansion review" do
  it "round 91 bounds constant wrapper templates" do
    source = %q(package app; func setup() { r.GET(wrap("/api"), h) })
    seed = {"wrap()" => "/#{"a" * 70000}"}
    Noir::TreeSitterGoRouteExtractor.extract_routes(source, string_seed: seed).should be_empty
  end

  it "round 92 stops materializing rejected variadic arguments" do
    parts = Array.new(500, %q(strings.Repeat("a", 65536))).join(',')
    source = "package app\nvar result = path.Join(#{parts})\n"
    GC.collect
    before = GC.stats.total_bytes
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source)["result"]?.should be_nil
    (GC.stats.total_bytes - before).should be < 8 * 1024 * 1024
  end
end

private def top_level_helper_allocations(noise)
  source = String.build do |io|
    io << "package app\nimport \"path\"\nvar result = path.Join(\"/api\", \"items\")\nfunc unused() {\n"
    noise.times { |i| io << "noise#{i} := 0; _ = noise#{i}\n" }
    io << "}\n"
  end
  Noir::TreeSitterGoRouteExtractor.extract_string_values(source, top_level_only: true)
  3.times.min_of do
    GC.collect
    before = GC.stats.total_bytes
    Noir::TreeSitterGoRouteExtractor.extract_string_values(source, top_level_only: true)["result"]?.should eq("/api/items")
    GC.stats.total_bytes - before
  end
end

describe "Go package helper scaling" do
  it "round 93 avoids indexing locals for package-only string facts" do
    small = top_level_helper_allocations(0)
    large = top_level_helper_allocations(3000)
    large.should be < small + 96 * 1024
  end
end
