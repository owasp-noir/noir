require "file_utils"
require "../../spec_helper"
require "../../../src/analyzer/analyzers/php/yii"

describe "Yii complete request receivers" do
  it "reads application request chains without accepting unrelated containers" do
    root = File.tempname("yii_request_receivers")
    path = File.join(root, "controllers", "ExampleController.php")
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, <<-'PHP')
      <?php
      class ExampleController extends \yii\web\Controller {
        public function actionIndex() {
          Yii::$app->request->get('page');
          \yii::$app->request->headers->get('X-Token');
          Yii::$app->request->cookies->get('session');
          Container::$app->request->get('decoy');
        }
      }
      PHP
    endpoints = Analyzer::Php::Yii.new(create_test_options).analyze_file(path)
    endpoint = endpoints.find { |item| item.url == "/example/index" }.not_nil!
    endpoint.params.map { |param| {param.name, param.param_type} }.should eq([
      {"page", "query"}, {"X-Token", "header"}, {"session", "cookie"},
    ])
  ensure
    FileUtils.rm_rf(root) if root && Dir.exists?(root)
  end
end
