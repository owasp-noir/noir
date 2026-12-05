require "../../spec_helper"
require "../../../src/analyzer/engines/java_engine"
require "../../../src/analyzer/analyzers/java/spring"

describe "Analyzer::Java::Spring.pattern_less_predicate?" do
  it "accepts RequestPredicates factories that check no path" do
    ["accept(APPLICATION_JSON)", "RequestPredicates.contentType(JSON)", %(param("v", "1")),
     %(queryParam("mode", "x")), "headers(hs -> hs.firstHeader(\"X\") != null)", "method(HttpMethod.GET)",
     "(accept(JSON))"].each do |predicate|
      Analyzer::Java::Spring.pattern_less_predicate?(predicate).should be_true
    end
  end

  it "accepts .and, .or and .negate chains of them" do
    Analyzer::Java::Spring.pattern_less_predicate?("contentType(JSON).and(accept(JSON))").should be_true
    Analyzer::Java::Spring.pattern_less_predicate?("accept(JSON).or(accept(XML)).negate()").should be_true
    Analyzer::Java::Spring.pattern_less_predicate?("accept(JSON).and(req -> true)").should be_true
  end

  it "accepts a lambda or method reference predicate" do
    Analyzer::Java::Spring.pattern_less_predicate?("req -> req.headers().accept().isEmpty()").should be_true
    Analyzer::Java::Spring.pattern_less_predicate?("Checks::isAdmin").should be_true
  end

  it "rejects predicates that may carry a path and unknown expressions" do
    [%(path("/x")), %(accept(JSON).and(path("/x"))), %(GET("/x")), "PREFIX", "custom(JSON)",
     "accept(JSON).foo()", %(accept(JSON).or(RequestPredicates.path("/y")))].each do |predicate|
      Analyzer::Java::Spring.pattern_less_predicate?(predicate).should be_false
    end
  end
end
