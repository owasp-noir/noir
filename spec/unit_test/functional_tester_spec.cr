require "../functional_test/func_spec"

private class FixtureResults < FunctionalTester
  getter endpoints : Array(Endpoint)

  def initialize(expected, @endpoints)
    super("example", nil, expected)
  end

  def extras(expected)
    unasserted_params(expected)
  end
end

describe FunctionalTester do
  it "defers runner setup and keeps the options supplied at registration" do
    overrides = {"color" => YAML::Any.new(false)}
    tester = FunctionalTester.new("example", nil, nil, overrides)
    overrides.clear
    tester.@runner.should be_nil

    tester.url = "https://example.com"
    options = tester.@runner.try(&.options)
    options.should_not be_nil
    if options
      options["color"].as_bool.should be_false
      options["url"].as_s.should eq("https://example.com")
      options["base"].as_a.first.as_s.should eq("./spec/functional_test/example")
    end
    tester.@scanned.should be_false
  end

  it "unions duplicate addresses and reports unique extras in sorted order" do
    one = Endpoint.new("/a", "GET", [Param.new("a", "", "query")])
    two = Endpoint.new("/a", "GET", [Param.new("b", "", "query")])
    extra = Endpoint.new("/a", "GET", [Param.new("z", "", "query"), Param.new("a", "", "header")])
    other = Endpoint.new("/a", "POST", [Param.new("other", "", "query")])
    tester = FixtureResults.new([one, two], [one, two, extra, extra, other])
    tester.extras(one).should eq(["a (header)", "z (query)"])
    tester.extras(two).should eq(tester.extras(one))
  end
end
