require "../../../spec_helper"
require "../../../../src/detector/detectors/javascript/sveltekit"

describe "Detect JS SvelteKit" do
  options = create_test_options
  instance = Detector::Javascript::Sveltekit.new options

  it "detects every svelte.config.* name" do
    %w[svelte.config.js svelte.config.ts svelte.config.mjs svelte.config.cjs].each do |name|
      instance.detect(name, "").should be_true
      instance.detect("apps/web/#{name}", "").should be_true
    end
  end

  it "detects a package.json with the kit dependency" do
    instance.applicable?("package.json").should be_true
    instance.detect("package.json", %({"devDependencies":{"@sveltejs/kit":"^2"}})).should be_true
    instance.detect("package.json", %({"dependencies":{"svelte-kit":"1.0.0-next.1"}})).should be_true
  end

  it "detects +server and +page files under routes/" do
    instance.detect("src/routes/api/+server.ts", "").should be_true
    instance.detect("src/routes/+server.js", "").should be_true
    instance.detect("src/routes/blog/[slug]/+page.server.ts", "").should be_true
  end

  it "ignores plain Svelte without kit" do
    instance.detect("package.json", %({"dependencies":{"svelte":"^4"}})).should be_false
    instance.detect("package.json", %({"devDependencies":{"svelte-kit-adapter-x":"^1"}})).should be_false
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
