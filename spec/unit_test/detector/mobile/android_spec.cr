require "../../../spec_helper"
require "../../../../src/detector/detectors/mobile/*"
require "../../../../src/models/code_locator"

describe "Detect Mobile Android" do
  options = create_test_options
  instance = Detector::Mobile::Android.new options

  it "detects an AndroidManifest.xml with a <manifest> root" do
    instance.detect("app/src/main/AndroidManifest.xml", %(<manifest package="a"/>)).should be_true
  end

  it "detects a manifest that starts with an XML declaration" do
    content = <<-XML
      <?xml version="1.0" encoding="utf-8"?>
      <manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.example.app">
        <application android:label="Example"/>
      </manifest>
      XML
    instance.detect("AndroidManifest.xml", content).should be_true
  end

  it "rejects an AndroidManifest.xml without a <manifest> element" do
    instance.detect("AndroidManifest.xml", "<application/>").should be_false
  end

  it "rejects a <manifest> document under another file name" do
    instance.detect("app/src/main/res/xml/manifest.xml", %(<manifest package="a"/>)).should be_false
    instance.detect("app/src/main/AndroidManifest.xml.bak", %(<manifest package="a"/>)).should be_false
  end

  it "registers the manifest path under ANDROID_MANIFEST" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::ANDROID_MANIFEST

    instance.detect("app/src/main/AndroidManifest.xml", %(<manifest package="a"/>))
    locator.all(Noir::LocatorKeys::ANDROID_MANIFEST).should eq(["app/src/main/AndroidManifest.xml"])
  end

  it "registers nothing for a rejected file" do
    locator = CodeLocator.instance
    locator.clear Noir::LocatorKeys::ANDROID_MANIFEST

    instance.detect("AndroidManifest.xml", "<application/>")
    instance.detect("app/src/main/res/xml/manifest.xml", %(<manifest package="a"/>))
    locator.all(Noir::LocatorKeys::ANDROID_MANIFEST).should be_empty
  end

  it "is applicable only to AndroidManifest.xml" do
    instance.applicable?("app/src/main/AndroidManifest.xml").should be_true
    instance.applicable?("AndroidManifest.xml").should be_true
    instance.applicable?("app/src/main/res/xml/manifest.xml").should be_false
    instance.applicable?("app/build.gradle").should be_false
  end
end
