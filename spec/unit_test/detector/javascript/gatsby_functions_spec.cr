require "../../../spec_helper"
require "file_utils"
require "../../../../src/detector/detectors/javascript/gatsby_functions"

describe Detector::Javascript::GatsbyFunctions do
  instance = Detector::Javascript::GatsbyFunctions.new(create_test_options)

  it "requires a Gatsby project and a default function under its src/api directory" do
    root = File.tempname("noir-gatsby")
    Dir.mkdir_p(File.join(root, "src", "api"))
    begin
      path = File.join(root, "src", "api", "hello.ts")
      content = "export default function handler(req, res) { res.end() }"
      File.write(File.join(root, "package.json"), %({"name":"gatsby"}))
      instance.detect(path, content).should be_false
      File.write(File.join(root, "gatsby-config.ts"), "export default {}")
      instance.detect(path, content).should be_true
      instance.detect(path, "module.exports = (req, res) => res.end()").should be_true
      instance.detect(path, "export function GET(req) {}").should be_false
      instance.detect(path, "// " + content).should be_false
      instance.detect(path, "export default 42").should be_false
      %w[api/index.js src/pages/api/users.js src/api/demo.jsx src/api/.private.js src/api/example.test.ts src/api/example.spec.js src/api/types.d.ts src/api/__tests__/demo.js].each do |name|
        instance.detect(File.join(root, name), content).should be_false
      end
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
