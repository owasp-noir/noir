require "../../func_spec.cr"

endpoint = Endpoint.new("/health", "GET")
FunctionalTester.new("fixtures/clojure/ring_comment_gate/", {
  :techs     => 1,
  :endpoints => 1,
}, [endpoint]).perform_tests
