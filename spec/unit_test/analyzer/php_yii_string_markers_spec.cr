require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/yii"

private def yii_controller_endpoints(source : String, filename : String = "StatusController.php") : Array(Endpoint)
  root = File.tempname("yii_string_marker")
  path = File.join(root, "controllers", filename)
  FileUtils.mkdir_p(File.dirname(path))
  File.write(path, source)
  Analyzer::Php::Yii.new(create_test_options).analyze_file(path)
ensure
  FileUtils.rm_rf(root) if root && Dir.exists?(root)
end

describe Analyzer::Php::Yii do
  it "does not treat strings as console controller declarations" do
    endpoints = yii_controller_endpoints(<<-PHP)
      <?php
      class StatusController extends \\yii\\web\\Controller {
          public function actionPing() {
              $message = 'extends \\yii\\console\\Controller';
          }
      }
      PHP

    endpoints.map { |endpoint| "#{endpoint.method} #{endpoint.url}" }.should eq(["GET /status/ping"])
  end

  it "does not infer REST routes from class text inside strings" do
    yii_controller_endpoints(<<-PHP).should be_empty
      <?php
      $example = 'class FakeController extends \\yii\\rest\\Controller {}';
      PHP
  end
end
