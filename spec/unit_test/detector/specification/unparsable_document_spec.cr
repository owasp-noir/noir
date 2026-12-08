require "../../../spec_helper"
require "../../../../src/detector/detectors/specification/*"
require "../../../../src/models/skipped_files"

describe "Specification detectors record unparsable documents" do
  options = create_test_options

  before_each { Noir::SkippedFiles.clear }
  after_each { Noir::SkippedFiles.clear }

  it "records malformed CloudFormation, Serverless, Vercel, Appwrite, Directus, Strapi, Envoy, Kamal, Azure Functions, and Thunder Client files" do
    cases = [
      {Detector::Specification::AwsCloudformation.new(options), "template.yaml", "AWSTemplateFormatVersion: '2010-09-09'\nResources: [broken"},
      {Detector::Specification::ServerlessFramework.new(options), "serverless.yml", "service: [broken"},
      {Detector::Specification::Vercel.new(options), "vercel.json", "{broken"},
      {Detector::Specification::Appwrite.new(options), "appwrite.json", %({"projectId": [broken)},
      {Detector::Specification::Directus.new(options), "directus/snapshot.yaml", "directus: [broken"},
      {Detector::Specification::Strapi.new(options), "src/api/post/content-types/post/schema.json", %({"kind": "collectionType", broken})},
      {Detector::Specification::Envoy.new(options), "envoy.yaml", "virtual_hosts:\n  - domains: [broken"},
      {Detector::Specification::Kamal.new(options), "config/deploy.yml", "service: app\nimage: acme/app\nservers: [broken"},
      {Detector::Specification::AzureFunctions.new(options), "MyFunc/function.json", %({"bindings":[{"type":"httpTrigger", broken})},
      {Detector::Specification::ThunderClient.new(options), "thunder-tests/thunderclient.json", %([{"url": [broken])},
    ]

    cases.each do |(detector, path, content)|
      Noir::SkippedFiles.clear
      detector.detect(path, content).should be_false
      Noir::SkippedFiles.failures(Noir::SkippedFiles::Phase::Scan).map(&.message).join.should contain(File.basename(path))
    end
  end
end
