require "../../func_spec.cr"
require "../../../../src/cli/inspect"

expected = [Endpoint.new("/status", "GET"), Endpoint.new("/status", "HEAD")]
tester = FunctionalTester.new("fixtures/go/http_merged_handlers/", {
  :techs     => 1,
  :endpoints => expected.size,
}, expected)
tester.perform_tests

it "reaches each handler of merged ServeMux registrations in live and saved scans", tags: "functional" do
  scanned = tester.app.endpoints
  saved = Array(Endpoint).from_json(scanned.to_json)

  [scanned, saved].each do |endpoints|
    route = endpoints.first
    route.handler.not_nil!.name.should eq("primaryStatus")
    route.details.code_paths.map(&.line).should eq([7, 13, 19])

    %w[primary secondary].each do |name|
      rows = Noir::CLI::Inspect.reach(endpoints, "http_merged_handlers/#{name}.go", 5, false)
      rows.map(&.url).uniq!.should eq(["/status"])
      rows.first.nearest_line.should eq(5)
      rows.first.via.map { |via| {via.kind, via.name} }.should eq([{"handler", "#{name}Status"}])
    end
  end
end
