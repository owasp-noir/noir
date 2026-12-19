require "../../func_spec.cr"

endpoint = Endpoint.new("/good", "GET")
FunctionalTester.new("fixtures/clojure/compojure_qualified_calls/", {
  :techs     => 1,
  :endpoints => 1,
}, [endpoint]).perform_tests
