require "../../func_spec.cr"

expected_endpoints = [
  # #3087: DTO declared in a file not named after it (dto/Requests.kt).
  Endpoint.new("/zoo/feed", "POST", [
    Param.new("animalName", "", "json"),
    Param.new("grams", "", "json"),
  ]),
  # #3088: method-less @RequestMapping maps every verb.
  Endpoint.new("/zoo/proxy/**", "ANY"),
  # #3089: constants after / inside a nested object, positional bare constants.
  Endpoint.new("/zoo/lang", "GET", [Param.new("x-widget-lang", "", "header")]),
  Endpoint.new("/zoo/after-nested", "GET", [Param.new("x-inner", "", "header")]),
  Endpoint.new("/zoo/x", "GET"),
  # Several declarations on one line; an unresolvable constant keeps the argument name.
  Endpoint.new("/zoo/one-a", "GET", [Param.new("x-top-one", "", "header")]),
  Endpoint.new("/zoo/one-b", "GET", [Param.new("x-deep-one", "", "header")]),
  Endpoint.new("/zoo/unresolved", "GET", [Param.new("m", "", "header")]),
  Endpoint.new("/zoo/cb", "POST", [
    Param.new("X-Widget-Token", "", "header"),
    Param.new("q", "", "query"),
  ]),
  # #3090: overloads, params= conditions, collection bodies, nullable id, by lazy.
  Endpoint.new("/zoo/{sid}/hints", "GET", [Param.new("x-a", "", "header"), Param.new("sid", "", "path")]),
  Endpoint.new("/zoo/hints", "POST", [
    Param.new("x-a", "", "header"),
    Param.new("items", "", "json"),
    Param.new("note", "", "json"),
  ]),
  Endpoint.new("/zoo/owners", "DELETE", [
    Param.new("ownerKey", "", "query"),
    Param.new("label", "", "query"),
  ]),
  Endpoint.new("/zoo/ids", "POST", [Param.new("ids", "", "json")]),
  Endpoint.new("/zoo/blob", "PUT", [Param.new("data", "", "json")]),
  Endpoint.new("/zoo/search", "GET", [
    Param.new("id", "", "query"),
    Param.new("species", "", "query"),
  ]),
  Endpoint.new("/zoo/ping", "POST", [Param.new("who", "", "json")]),
  # #3254: opaque request bodies and request-param maps have no single wire name;
  # explicit urlencoded form requests bind RequestParam values from the body.
  Endpoint.new("/zoo/items", "POST"),
  Endpoint.new("/zoo/events", "POST"),
  Endpoint.new("/zoo/token", "POST"),
  Endpoint.new("/zoo/revoke", "POST", [
    Param.new("token", "", "form"),
    Param.new("token_type_hint", "", "form"),
  ]),
  # #3267: positional bare constant from another file's companion; Java
  # constants read from Kotlin, imported (a Kotlin `Decoy.GROUP_MAPPING`
  # shares the simple name) and qualified.
  Endpoint.new("/admin/items/list", "GET"),
  Endpoint.new("/admin/items/{id}/notice", "POST", [Param.new("id", "", "path")]),
  Endpoint.new("/groups/{id}/members", "GET", [Param.new("id", "", "path")]),
  Endpoint.new("/squads/{id}", "GET", [Param.new("id", "", "path")]),
  # Simple names in scope without qualification: a same-package top-level
  # const, an imported top-level const (two packages declare `TOP_A`), a
  # star import and a named companion's const.
  Endpoint.new("/zoo-samepkg/a", "GET"),
  Endpoint.new("/zoo-top-other/b", "GET"),
  Endpoint.new("/zoo-wild/c", "GET"),
  Endpoint.new("/zoo-named/d", "GET"),
  Endpoint.new("/zoo-top-web/e", "GET"),
  Endpoint.new("/zoo-nest-admin/f", "GET"),
  Endpoint.new("/zoo-star/g", "GET"),
  # Commented Java imports cannot supply a Spring mapping prefix.
  Endpoint.new("/commented-import", "GET"),
]

FunctionalTester.new("fixtures/kotlin/spring_param_gaps/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints).perform_tests

describe "Kotlin Spring param gaps: no extra params", tags: "functional" do
  it "emits exactly the expected non-path params per endpoint" do
    CodeLocator.instance.clear_all
    options = ConfigInitializer.new.default_options
    options["base"] = YAML::Any.new([YAML::Any.new("./spec/functional_test/fixtures/kotlin/spring_param_gaps/")])
    options["nolog"] = YAML::Any.new(true)
    app = NoirRunner.new(options)
    app.detect
    app.analyze

    expected_endpoints.each do |expected|
      actual = app.endpoints.find! { |ep| ep.method == expected.method && ep.url == expected.url }
      expected_params = expected.params.reject { |p| p.param_type == "path" }
      actual.params.reject { |p| p.param_type == "path" }.map { |p| {p.name, p.param_type} }
        .should eq(expected_params.map { |p| {p.name, p.param_type} })
    end
  end
end
