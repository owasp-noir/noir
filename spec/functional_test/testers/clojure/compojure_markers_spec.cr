require "../../func_spec.cr"

FunctionalTester.new("fixtures/clojure/compojure_markers_fp/", {
  :techs     => 0,
  :endpoints => 0,
}, [] of Endpoint).perform_tests
