require "../../func_spec.cr"

expected_endpoints = [
  Endpoint.new("/users", "GET", [
    Param.new("Authorization", "Bearer token123", "header"),
    Param.new("page", "1", "query"),
    Param.new("limit", "10", "query"),
  ]),
  Endpoint.new("/users", "POST", [
    Param.new("name", %q(John "JD" } Doe), "json"),
    Param.new("email", "john@example.com", "json"),
  ]),
  Endpoint.new("/users/:userId", "PUT", [
    Param.new("userId", "123", "path"),
    Param.new("name", "Jane Doe", "form"),
    Param.new("email", "jane@example.com", "form"),
  ]),
]

FunctionalTester.new("fixtures/specification/bruno/common/", {
  :techs     => 1,
  :endpoints => expected_endpoints.size,
}, expected_endpoints).perform_tests

FunctionalTester.new("fixtures/specification/bruno/folders/", {
  :techs     => 1,
  :endpoints => 2,
}, nil).perform_tests

FunctionalTester.new("fixtures/specification/bruno/forms/", {
  :techs     => 1,
  :endpoints => 1,
}, [
  Endpoint.new("/upload", "POST", [
    Param.new("file", "@file(./image.png)", "form"),
    Param.new("title", "My File", "form"),
  ]),
]).perform_tests
