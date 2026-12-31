require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/javascript/elysia"

describe "Elysia projects with many files" do
  after_each { CodeLocator.instance.clear_all }

  it "finds the callers of thousands of plugin modules" do
    root = File.tempname("noir-elysia-many")
    Dir.mkdir_p(root)
    locator = CodeLocator.instance
    locator.clear_all
    # Names this long and many are too much for one regular expression.
    names = (0...3000).map { |i| "customer-orders-and-invoices-#{i}" }
    names.each { |name| File.write(File.join(root, "#{name}.ts"), "import { Elysia } from 'elysia'\nexport const make = (prefix: string) => new Elysia({ prefix }).get('/#{name}', () => 1)\n") }
    File.write(File.join(root, "start.ts"), "import { make } from './#{names.last}.ts'\nmake('/api').listen(3000)\n")
    (names + ["start"]).each { |name| locator.register_path(File.join(root, "#{name}.ts")) }
    locator.build_extension_index
    options = create_test_options
    options["base"] = YAML::Any.new([YAML::Any.new(root)])

    urls = Analyzer::Javascript::Elysia.new(options).analyze.map(&.url)
    urls.size.should eq(3000)
    urls.should contain("/api/#{names.last}")
  ensure
    FileUtils.rm_rf(root) if root
  end
end
