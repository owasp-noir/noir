require "../../func_spec.cr"

# The endpoints of fixtures/go/gin_accessor_chain/ are asserted by the YAML
# tester of the same name (#4305). This checks which of them are marked
# unresolved: `newServer().V1()` (which V1 is not known), a receiver that
# embeds a group whose prefix is set elsewhere, a local `g` reassigned
# before it is returned (not another function's `g`), a package-level
# group variable a helper call sets, and a group held in a receiver's
# struct field. None is reported without the prefix
# it is served under while looking confirmed.
describe "gin accessor chains", tags: "functional" do
  it "marks only the routes whose accessor prefix was not read" do
    tester = FunctionalTester.new("fixtures/go/gin_accessor_chain/", nil, nil)
    endpoints = tester.endpoints
    endpoints.select(&.resolution).map(&.url).sort!.should eq(["/3", "/items/r", "/mv/y", "/q", "/w", "/x/2"])
    endpoints.select(&.resolution).map(&.resolution).uniq!.should eq([{"prefix" => "unresolved"}])
    urls = endpoints.map(&.url)
    %w[/login /a /sv5/a /b /c /ping /e /f /h /s /t /u /rc/w /rb/w /ra/w /x /y /2 /oapi/x/2 /oapi/3].each { |url| urls.should_not contain(url) }
  end
end
