require "../../func_spec.cr"

# A mount whose prefix is not certain keeps its children visible, marked
# `prefix: unresolved`, and never reports an old, default or decoy value.
certain = %w[
  / /known/certain /known/twice /twice /shadowed
  /known/a/same-a /known/b/same-b
  /oa/known/owner-a /oa/known/leaf-a /ob/known/owner-b
  /known/one/leaf-a /known/two/leaf-b /table/known/in-class
]
unread = %w[
  /argument /loop /environ /patched /rebound /extended /dynamic /field /global
  /branch /tried /ambiguous /class /instance /comprehension /lambda
  /known/either-a /known/either-b /known/paired /known/target
  /known/helper /known/helper-leaf /known/attached /known/attaching
  /known/loop/known/looped /known/loop/looped-bare
]
nested = Endpoint.new("/known/literal/{item}", "GET", [Param.new("item", "", "path")])

tester = FunctionalTester.new("fixtures/python/starlette_unread_mounts/", {
  :techs     => 1,
  :endpoints => certain.size + unread.size + 1,
}, (certain + unread).map { |url| Endpoint.new(url, "GET") } + [nested])
tester.perform_tests

describe "starlette_unread_mounts prefix resolution", tags: "functional" do
  it "marks only the routes below an unread prefix" do
    marks = tester.endpoints.to_h { |endpoint| {endpoint.url, endpoint.resolution} }
    certain.each { |url| marks[url].should be_nil }
    (unread + [nested.url]).each { |url| marks[url].should eq({"prefix" => "unresolved"}) }
    {"/known/one/leaf-b", "/known/two/leaf-a", "/leaf-a", "/leaf-b"}.each { |url| marks.has_key?(url).should be_false }
  end
end
