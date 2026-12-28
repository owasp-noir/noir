require "spec"
require "../../../src/miniparsers/go_request_param_extractor"

# Keep the opaque body marker separate from concrete keys. A map can have
# additional keys that are only known at runtime.
private def json_keys(code, verb = "POST", helpers = "", setup = "var data map[string]any; json.NewDecoder(r.Body).Decode(&data)")
  source = <<-GO
    package app
    import "net/http"
    import "encoding/json"
    #{helpers}
    func handle(w http.ResponseWriter, r *http.Request) {
      #{setup}
      #{code}
    }
    GO
  files = {"/app/input.go" => source}
  bodies = Noir::GoCalleeExtractor::LazyPackageBodies.new(files)
  resolver = Noir::GoRequestParamExtractor::Resolver.new(bodies, files, {} of String => String)
  Noir::GoRequestParamExtractor.params_for_body(bodies.functions_for("/app")["handle"], verb, resolver)
    .select { |p| p.param_type == "json" && p.tags.none?(&.name.==("unresolved")) }.map(&.name).sort!
end

describe "Go decoded JSON map reads" do
  it "reads every right hand value of a parallel assignment" do
    json_keys(%(a, b := data["first"], data["second"])).should eq(%w[first second])
  end

  it "preserves the matching slot in an alias declaration" do
    json_keys(%(n, alias := 1, data; _ = alias["slot"])).should eq(["slot"])
  end

  it "uses pre-assignment values when swapping maps" do
    json_keys(%(local := map[string]any{}; local, data = data, local; _ = data["ghost"]; _ = local["real"])).should eq(["real"])
  end

  it "retains an alias declared with var" do
    json_keys(%(var alias = data; _ = alias["var"])).should eq(["var"])
  end

  it "stops at a nested var shadow and restores the outer binding" do
    json_keys(%({ var data map[string]any; _ = data["ghost"] }; _ = data["real"])).should eq(["real"])
  end

  it "ends the scope of an if initializer after its branches" do
    json_keys(%(if data := other; ok { _ = data["ghost"] }; _ = data["real"])).should eq(["real"])
  end

  it "does not transfer the input to a range variable over unrelated rows" do
    json_keys(%(for _, data := range others { _ = data["ghost"] }; _ = data["real"])).should eq(["real"])
  end

  it "keeps a map read used to compute a write index" do
    json_keys(%(out[data["key"].(string)] = data["value"])).should eq(%w[key value])
  end

  it "ignores a write to the input even in a parallel assignment" do
    json_keys(%(data["output"], n = data["input"], 1)).should eq(["input"])
  end

  it "reads a map inside another index" do
    json_keys(%(_ = table[data["lookup"].(string)])).should eq(["lookup"])
  end

  it "reads a parenthesized map expression" do
    json_keys(%(_ = (data)["wrapped"])).should eq(["wrapped"])
  end

  it "includes map reads in method receivers" do
    json_keys(%(data["object"].(Item).Print())).should eq(["object"])
  end

  it "visits every element in a composite literal" do
    json_keys(%(_ = []any{data, data["item"]})).should eq(["item"])
  end

  it "keeps an outer object key without flattening a nested key" do
    json_keys(%(_ = data["user"].(map[string]any)["name"])).should eq(["user"])
  end

  it "ignores an index after a return" do
    json_keys(%(_ = data["real"]; return; _ = data["ghost"])).should eq(["real"])
  end

  it "selects the serving method for direct indexes" do
    json_keys(%(if r.Method == "PUT" { _ = data["put"] } else { _ = data["post"] })).should eq(["post"])
  end

  it "does not let an unreachable assignment replace the map" do
    json_keys(%(if r.Method == "GET" { data = other }; _ = data["post"])).should eq(["post"])
  end

  it "respects short circuit evaluation" do
    json_keys(%(_ = r.Method == "GET" && data["ghost"] != nil)).should be_empty
  end

  it "keeps the selected switch case" do
    json_keys(%(switch r.Method { case "POST": _ = data["post"]; default: _ = data["ghost"] })).should eq(["post"])
  end

  it "skips a stored callback while following an immediate invocation" do
    json_keys(%(f := func(){ _ = data["ghost"] }; func(){ _ = data["now"] }())).should eq(["now"])
  end

  it "decodes interpreted keys with Go escapes" do
    json_keys(%q(_ = data["na\x6de"])).should eq(["name"])
  end

  it "keeps quotes and backslashes inside raw keys" do
    json_keys(%q(_ = data[`a"b\c`])).should eq([%q(a"b\c)])
  end

  it "resolves a local constant key" do
    json_keys(%(const key = "code"; _ = data[key])).should eq(["code"])
  end

  it "resolves a package key" do
    json_keys(%(_ = data[field]), helpers: %(const field = "city")).should eq(["city"])
  end

  it "resolves the key at each use" do
    json_keys(%(k := "a"; _ = data[k]; k = "b"; _ = data[k])).should eq(%w[a b])
  end

  it "resolves concatenated keys" do
    json_keys(%(const prefix = "user"; _ = data[(prefix + "_id")])).should eq(["user_id"])
  end

  it "skips a partial key when a suffix is unknown" do
    json_keys(%(_ = data["prefix" + suffix])).should be_empty
  end

  it "respects shadowing of a forwarded key" do
    helper = %(func read(m map[string]any, k string) { { k := "inner"; _ = m[k] }; _ = m[k] })
    json_keys(%(read(data, "outer")), helpers: helper).should eq(%w[inner outer])
  end

  it "forwards a composed key across a helper boundary" do
    helper = %(func read(m map[string]any, k string) { _ = m[k] })
    json_keys(%(const name = "name"; read(data, "last_" + name)), helpers: helper).should eq(["last_name"])
  end

  it "checks secondary return values in a helper" do
    helper = %(func pair(m map[string]any) (int, any) { return 0, m["second"] })
    json_keys(%(pair(data)), helpers: helper).should eq(["second"])
  end

  it "follows rows of a decoded batch by index" do
    setup = %(var rows []map[string]any; json.NewDecoder(r.Body).Decode(&rows))
    json_keys(%(_ = rows[0]["index"]), setup: setup).should eq(["index"])
  end

  it "keeps row reads inside a batch loop" do
    setup = %(var rows []map[string]any; json.NewDecoder(r.Body).Decode(&rows))
    json_keys(%(for _, row := range rows { _ = row["total"] }), setup: setup).should eq(["total"])
  end

  it "does not promote a nested map value to the root object" do
    setup = %(var objects map[string]map[string]any; json.NewDecoder(r.Body).Decode(&objects))
    json_keys(%(for _, row := range objects { _ = row["nested"] }), setup: setup).should be_empty
  end

  it "follows a helper returning a map without a local map type" do
    helper = %(func parse(r *http.Request) map[string]any { var m map[string]any; json.NewDecoder(r.Body).Decode(&m); return m })
    json_keys(%(m := parse(r); _ = m["direct"]), helpers: helper, setup: "").should eq(["direct"])
  end

  it "ignores a map from a decoder on another stream" do
    json_keys(%(_ = data["ghost"]), setup: %(var data map[string]any; json.NewDecoder(file).Decode(&data))).should be_empty
  end

  it "keeps unrelated maps out of the result" do
    json_keys(%(m := map[string]any{}; _ = m["ghost"]; _ = data["real"])).should eq(["real"])
  end
end

describe "Go JSON map flow boundaries" do
  it "keeps a map decoded by an if initializer" do
    setup = %(var data map[string]any; if err := json.NewDecoder(r.Body).Decode(&data); err != nil { return })
    json_keys(%(_ = data["after"]), setup: setup).should eq(["after"])
  end

  it "keeps a map decoded in an if condition" do
    setup = %(var data map[string]any; if json.NewDecoder(r.Body).Decode(&data) != nil { return })
    json_keys(%(_ = data["after"]), setup: setup).should eq(["after"])
  end

  it "retains a read on the right side of an if initializer" do
    json_keys(%(if data, ok := data["nested"].(map[string]any); ok { _ = data["inner"] }; _ = data["after"])).should eq(%w[after nested])
  end

  it "recognizes a read-modify-write" do
    setup = %(var data map[string]int; json.NewDecoder(r.Body).Decode(&data))
    json_keys(%(data["count"] += 1), setup: setup).should eq(["count"])
  end

  it "keeps a callback parameter separate from the captured map" do
    json_keys(%(func(data map[string]any){ _ = data["ghost"] }(other); _ = data["outer"])).should eq(["outer"])
  end

  it "does not return a callback result from its enclosing helper" do
    helper = %(func makeLocal(m map[string]any) map[string]any { func() map[string]any { return m }(); return map[string]any{} })
    json_keys(%(_ = makeLocal(data)["ghost"]), helpers: helper).should be_empty
  end

  it "keeps a decoded batch separate from its index" do
    setup = %(rows := make([]map[string]any, 0); json.NewDecoder(r.Body).Decode(&rows))
    json_keys(%(for _, row := range rows { _ = row["id"] }), setup: setup).should eq(["id"])
  end

  it "does not infer a batch from a slice of scalar values" do
    setup = %(var words []string; json.NewDecoder(r.Body).Decode(&words))
    json_keys(%(for _, word := range words { _ = word }), setup: setup).should be_empty
  end

  it "preserves a first result alongside an error" do
    helper = %(func parse(r *http.Request) (map[string]any, error) { var m map[string]any; err := json.NewDecoder(r.Body).Decode(&m); return m, err })
    json_keys(%(m, err := parse(r); _ = m["id"]), helpers: helper, setup: "").should eq(["id"])
  end

  it "ignores a local function shadowing a package helper" do
    helper = %(func read(m map[string]any) { _ = m["ghost"] })
    json_keys(%(read := func(m map[string]any) {}; read(data)), helpers: helper).should be_empty
  end

  it "ignores a key overwritten by a nonliteral" do
    json_keys(%(key := "ghost"; key = dynamic(); _ = data[key])).should be_empty
  end

  it "keeps a second read when a forwarded parameter is rebound" do
    helper = %(func read(m map[string]any, key string) { _ = m[key]; key = "new"; _ = m[key] })
    json_keys(%(read(data, "old")), helpers: helper).should eq(%w[new old])
  end

  it "tracks a request alias as the decoded stream" do
    setup = %(req := r; var data map[string]any; json.NewDecoder(req.Body).Decode(&data))
    json_keys(%(_ = data["name"]), setup: setup).should eq(["name"])
  end

  it "reads a map produced by Unmarshal" do
    setup = %(buf, _ := io.ReadAll(r.Body); var data map[string]any; json.Unmarshal(buf, &data))
    json_keys(%(key := "name"; _ = data[key]), setup: setup).should eq(["name"])
  end
end

describe "Go decoded JSON keys in switch conditions" do
  it "reads evaluated tests even if the selected branch is later" do
    json_keys(<<-GO).should eq(%w[actual checked])
      switch {
      case data["checked"] != nil && r.Method == "GET":
        _ = data["wrong"]
      case r.Method == "POST":
        _ = data["actual"]
      case data["later"] != nil:
        _ = data["unreachable"]
      }
      GO
  end

  it "keeps a fallthrough body without reading its condition" do
    json_keys(%(switch { case r.Method == "POST": fallthrough; case data["test"] != nil: _ = data["actual"] })).should eq(["actual"])
  end
end

describe "Go decoded JSON body field" do
  it "distinguishes a concrete key from an opaque body marker" do
    json_keys(%(_ = data["body"])).should eq(["body"])
  end
end
