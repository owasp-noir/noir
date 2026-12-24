require "../../func_spec.cr"

# Indentation does not determine which scope owns a route.
FunctionalTester.new("fixtures/elixir/phoenix_lexical_scope/", {
  :techs     => 1,
  :endpoints => 3,
}, [
  Endpoint.new("/api/inside", "GET"),
  Endpoint.new("/outside", "GET"),
  Endpoint.new("/save", "POST"),
]).perform_tests
