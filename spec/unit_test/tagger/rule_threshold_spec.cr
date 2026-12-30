require "../../spec_helper"
require "../../../src/tagger/rule_tagger"

private def threshold_matcher(condition : String)
  NoirTagRules.compile(YAML.parse(condition), "threshold spec")
end

describe "Tag rule thresholds" do
  it "counts matching parameters at the beginning, middle and end" do
    matcher = threshold_matcher("{ param: { name: match, type: query, min: 2 } }")
    [0, 15, 30].each do |start|
      params = Array.new(32) { |i| Param.new(i == start || i == start + 1 ? "match" : "other", "", "query") }
      matcher.call(Endpoint.new("/items", "GET", params)).should be_true
      params[start + 1] = Param.new("match", "", "header")
      matcher.call(Endpoint.new("/items", "GET", params)).should be_false
    end
  end

  it "rejects too few parameters and counts repeated matching names separately" do
    matcher = threshold_matcher("{ param: { name: match, min: 3 } }")
    params = Array.new(3) { Param.new("match", "", "query") }
    matcher.call(Endpoint.new("/items", "GET", params)).should be_true
    matcher.call(Endpoint.new("/items", "GET", params.first(2))).should be_false
    matcher.call(Endpoint.new("/items", "GET")).should be_false
  end

  it "restarts each threshold for every endpoint and repeated call" do
    matcher = threshold_matcher("{ param: { name: match, min: 2 } }")
    hit = Endpoint.new("/items", "GET", Array.new(2) { Param.new("match", "", "query") })
    miss = Endpoint.new("/items", "GET", [Param.new("match", "", "query")])
    3.times do
      matcher.call(hit).should be_true
      matcher.call(miss).should be_false
    end
  end

  it "retains nested all, not and at_least results across calls" do
    matcher = threshold_matcher(<<-YAML)
      all:
        - at_least:
            count: 2
            of:
              - method: POST
              - param: { name: match, min: 2 }
              - path_segment: items
        - not: { at_least: { count: 2, of: [{ method: GET }, { protocol: http }] } }
      YAML
    params = Array.new(2) { Param.new("match", "", "query") }
    ["POST", "GET", "POST"].each do |method|
      matcher.call(Endpoint.new("/items", method, params)).should eq(method == "POST")
    end
    matcher.call(Endpoint.new("/other", "POST")).should be_false
  end
end
