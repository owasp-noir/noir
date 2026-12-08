require "../../../spec_helper"
require "../../../../src/detector/detectors/mobile/*"
require "../../../../src/models/code_locator"

describe "Detect Mobile Well-Known App Links" do
  options = create_test_options
  instance = Detector::Mobile::WellKnown.new options

  it "detects Android assetlinks.json with handle_all_urls" do
    content = <<-JSON
      [
        {
          "relation": ["delegate_permission/common.handle_all_urls"],
          "target": {"namespace": "android_app", "package_name": "com.example.app"}
        }
      ]
      JSON
    instance.detect(".well-known/assetlinks.json", content).should be_true
  end

  it "rejects passkey-only assetlinks.json without handle_all_urls" do
    content = <<-JSON
      [
        {
          "relation": ["delegate_permission/common.get_login_creds"],
          "target": {"namespace": "web", "site": "https://example.com"}
        }
      ]
      JSON
    instance.detect(".well-known/assetlinks.json", content).should be_false
  end

  it "detects iOS apple-app-site-association with applinks" do
    content = %({"applinks":{"details":[{"appID":"TEAM.com.example","paths":["/buy/*"]}]}})
    instance.detect(".well-known/apple-app-site-association", content).should be_true
    instance.detect(".well-known/apple-app-site-association.json", content).should be_true
  end

  it "rejects apple-app-site-association with only webcredentials" do
    content = %({"webcredentials":{"apps":["TEAM.com.example"]}})
    instance.detect(".well-known/apple-app-site-association", content).should be_false
  end
end
