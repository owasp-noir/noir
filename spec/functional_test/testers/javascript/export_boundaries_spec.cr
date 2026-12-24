require "../../func_spec"

astro = FunctionalTester.new("fixtures/javascript/astro_export_boundaries/", nil, nil)
kit = FunctionalTester.new("fixtures/javascript/sveltekit_export_boundaries/", nil, nil)

describe "JavaScript API export source attribution", tags: "functional" do
  it "attributes typed and aliased Astro handlers to their declarations" do
    typed = astro.endpoints.find! { |endpoint| endpoint.url == "/typed" && endpoint.method == "GET" }
    typed.details.code_paths.first.line.should eq(3)
    aliased = astro.endpoints.find! { |endpoint| endpoint.url == "/aliases" && endpoint.method == "POST" }
    aliased.details.code_paths.first.line.should eq(2)
  end

  it "attributes fallback verbs and explicit SvelteKit overrides separately" do
    fallback = kit.endpoints.find! { |endpoint| endpoint.url == "/fallback" && endpoint.method == "HEAD" }
    fallback.details.code_paths.first.line.should eq(2)
    explicit = kit.endpoints.find! { |endpoint| endpoint.url == "/fallback" && endpoint.method == "POST" }
    explicit.details.code_paths.first.line.should eq(1)
  end
end
