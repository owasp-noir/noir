require "../../../spec_helper"
require "../../../../src/detector/detectors/javascript/sveltekit"

describe "Detect JS SvelteKit" do
  options = create_test_options
  instance = Detector::Javascript::Sveltekit.new options

  it "detects every svelte.config.* name with SvelteKit config" do
    %w[svelte.config.js svelte.config.ts svelte.config.mjs svelte.config.cjs].each do |name|
      instance.detect(name, "export default { kit: {} };").should be_true
      instance.detect("apps/web/#{name}", "import adapter from '@sveltejs/adapter-auto';").should be_true
    end
  end

  it "ignores plain Vite+Svelte svelte.config.* without kit" do
    content = "import { vitePreprocess } from '@sveltejs/vite-plugin-svelte';\nexport default { preprocess: vitePreprocess() };"
    instance.detect("svelte.config.js", content).should be_false
    instance.detect("svelte.config.mjs", "").should be_false
  end

  it "detects a package.json with the kit dependency" do
    instance.applicable?("package.json").should be_true
    instance.detect("package.json", %({"devDependencies":{"@sveltejs/kit":"^2"}})).should be_true
    instance.detect("package.json", %({"dependencies":{"svelte-kit":"1.0.0-next.1"}})).should be_true
  end

  it "detects +server and +page files under routes/" do
    instance.detect("src/routes/api/+server.ts", "").should be_true
    instance.detect("src/routes/+server.js", "").should be_true
    instance.detect("routes/+server.ts", "").should be_true
    instance.detect("src/routes/blog/[slug]/+page.server.ts", "").should be_true
  end

  it "ignores plain Svelte, non-dependency mentions, colocated tests, and ancestor routes/ dirs" do
    instance.detect("package.json", %({"dependencies":{"svelte":"^4"}})).should be_false
    instance.detect("package.json", %({"keywords":["@sveltejs/kit"],"dependencies":{"svelte":"^4"}})).should be_false
    instance.detect("package.json", %({"devDependencies":{"svelte-kit-adapter-x":"^1"}})).should be_false
    instance.detect("src/routes/api/+server.test.ts", "").should be_false
    instance.detect("src/routes/+page.spec.ts", "").should be_false

    locator = CodeLocator.instance
    previous_bases = locator.scan_base_paths
    begin
      locator.scan_base_paths = ["/home/ci/routes/other-proj"]
      instance.detect("/home/ci/routes/other-proj/src/lib/+server.ts", "").should be_false
    ensure
      locator.scan_base_paths = previous_bases
    end
  end

  it "ignores +server files outside routes/" do
    instance.detect("src/lib/+server.ts", "").should be_false
  end

  it "ignores unrelated files" do
    instance.detect("vite.config.ts", "").should be_false
    instance.detect("src/lib/server.ts", "").should be_false
    instance.detect("svelte.config.json", "").should be_false
  end
end
