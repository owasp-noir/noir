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

  it "registers assetlinks.json under ANDROID_ASSETLINKS only" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::ANDROID_ASSETLINKS
    locator.clear Noir::LocatorKeys::IOS_AASA

    content = %([{"relation":["delegate_permission/common.handle_all_urls"],"target":{"namespace":"android_app"}}])
    instance.detect(".well-known/assetlinks.json", content)
    locator.all(Noir::LocatorKeys::ANDROID_ASSETLINKS).should eq([".well-known/assetlinks.json"])
    locator.all(Noir::LocatorKeys::IOS_AASA).should be_empty
  end

  it "registers apple-app-site-association under IOS_AASA only" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::ANDROID_ASSETLINKS
    locator.clear Noir::LocatorKeys::IOS_AASA

    content = %({"applinks":{"details":[]}})
    instance.detect("apple-app-site-association", content)
    instance.detect(".well-known/apple-app-site-association.json", content)
    locator.all(Noir::LocatorKeys::IOS_AASA).should eq(["apple-app-site-association", ".well-known/apple-app-site-association.json"])
    locator.all(Noir::LocatorKeys::ANDROID_ASSETLINKS).should be_empty
  end

  it "registers nothing for rejected files" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::ANDROID_ASSETLINKS
    locator.clear Noir::LocatorKeys::IOS_AASA

    instance.detect("assetlinks.json", "[]").should be_false
    instance.detect("apple-app-site-association", %({"webcredentials":{}})).should be_false
    # An AASA marker in an assetlinks.json (and the reverse) is not enough:
    # the basename decides which locator key a file may land in.
    instance.detect("assetlinks.json", %({"applinks":{}})).should be_false
    instance.detect("apple-app-site-association", %(["delegate_permission/common.handle_all_urls"])).should be_false
    locator.all(Noir::LocatorKeys::ANDROID_ASSETLINKS).should be_empty
    locator.all(Noir::LocatorKeys::IOS_AASA).should be_empty
  end
end
