require "../../spec_helper"
require "../../../src/models/noir"
require "file_utils"

private def scan_xml_files(files : Hash(String, String), *, base : String = "", exclude_path : String = "") : NoirRunner
  root = File.tempname("noir-xml-skip", nil, dir: "tmp")
  files.each do |relative, content|
    path = File.join(root, relative)
    Dir.mkdir_p(File.dirname(path))
    File.write(path, content)
  end
  options = create_test_options
  options["base"] = YAML::Any.new([YAML::Any.new(base.empty? ? root : File.join(root, base))])
  options["exclude_path"] = YAML::Any.new(exclude_path)
  runner = NoirRunner.new(options)
  runner.detect
  runner.analyze
  runner
ensure
  CodeLocator.instance.reset_files
  Noir::SkippedFiles.clear
  FileUtils.rm_rf(root) if root
end

describe "XML skip reporting" do
  it "keeps a sibling JSP mapping and reports the failed descriptor for both Java analyzers" do
    xml = <<-XML
      <web-app>
        <servlet><servlet-name>page</servlet-name><jsp-file>index.jsp</jsp-file></servlet>
        <servlet-mapping><servlet-name>page</servlet-name><url-pattern>/ok</url-pattern></servlet-mapping>
      </web-app>
      XML
    runner = scan_xml_files({
      "good/web.xml"  => xml,
      "bad/web.xml"   => xml.sub("<web-app>", %(<web-app id="1" id="2">)).sub("/ok", "/bad"),
      "Resource.java" => "import jakarta.ws.rs.Path;",
    })

    runner.endpoints.map(&.url).should eq(["/ok"])
    failures = runner.analyzer_failures
    failures.map(&.tech).sort!.should eq(["java_jaxrs", "java_jsp"])
    failures.each(&.message.should(contain("bad/web.xml")))
  end

  it "reports malformed Struts and mobile configuration files" do
    runner = scan_xml_files({
      "struts.xml"                   => %(<struts><package name="a" name="b"/></struts>),
      "Info.plist"                   => %(<plist><dict><key>CFBundleURLTypes</key></dict>),
      "broken/AndroidManifest.xml"   => %(<manifest package="a" package="b"/>),
      "app/AndroidManifest.xml"      => "<manifest><application/></manifest>",
      "app/res/navigation/graph.xml" => "<navigation>",
      "app/res/values/strings.xml"   => "<resources>",
    })

    errors = runner.analyzer_failures.to_h { |failure| {failure.tech, failure.message} }
    errors["java_struts2"].should contain("struts.xml")
    errors["ios"].should contain("Info.plist")
    errors["android"].should contain("skipped 3 files")
    {"AndroidManifest.xml", "graph.xml", "strings.xml"}.each do |name|
      errors["android"].should contain(name)
    end
  end

  it "reports each malformed WSDL once using the scanned path even for imports" do
    root = %(<definitions xmlns="http://schemas.xmlsoap.org/wsdl/">)
    service = root + %(<import location="shared.wsdl"/><import location="partial.xml"/></definitions>)
    runner = scan_xml_files({
      "first.wsdl"  => service,
      "second.wsdl" => service,
      "shared.wsdl" => root,
      "partial.xml" => "<definitions>",
    })

    failure = runner.analyzer_failures.find! { |error| error.tech == "wsdl" }
    base = runner.options["base"].as_a.first.as_s
    failure.message.should start_with("skipped 2 files: #{base}/partial.xml, #{base}/shared.wsdl;")
  end

  it "ignores out-of-scope and excluded Struts includes without substituting a namesake" do
    runner = scan_xml_files({
      "outside/extra.xml" => "<struts/>",
      "app/struts.xml"    => <<-XML,
        <struts>
          <include file="../outside/extra.xml"/>
          <include file="excluded/hidden.xml"/>
          <include file="routes/valid.xml"/>
          <package name="main"><action name="ok"/></package>
        </struts>
        XML
      "app/other/extra.xml"            => "<struts>",
      "app/excluded/hidden.xml"        => "<struts>",
      "app/resources/routes/valid.xml" => %(<struts><package name="child"><action name="included"/></package></struts>),
    }, base: "app", exclude_path: "excluded/hidden.xml")

    runner.analyzer_failures.should be_empty
    runner.endpoints.map(&.url).sort!.should eq(["/included", "/ok"])
  end

  it "does not replace an excluded Struts include with another module's file" do
    files = {
      "src/main/resources/struts.xml"       => %(<struts><include file="routes.xml"/><package name="app"><action name="ok"/></package></struts>),
      "src/main/resources/routes.xml"       => %(<struts><package name="live"><action name="live"/></package></struts>),
      "other/src/main/resources/routes.xml" => %(<struts><package name="other"><action name="other"/></package></struts>),
    }
    scan_xml_files(files).endpoints.map(&.url).sort!.should eq(["/live", "/ok"])

    runner = scan_xml_files(files, exclude_path: "src/main/resources/routes.xml")
    runner.analyzer_failures.should be_empty
    runner.endpoints.map(&.url).should eq(["/ok"])
  end

  it "skips test-source Struts includes in both direct and classpath lookups" do
    runner = scan_xml_files({
      "struts.xml" => <<-XML,
        <struts>
          <include file="src/test/resources/direct.xml"/>
          <include file="routes.xml"/>
          <package name="main"><action name="ok"/></package>
        </struts>
        XML
      "src/test/resources/direct.xml" => "<struts>",
      "src/test/resources/routes.xml" => %(<struts><package name="test"><action name="test-only"/></package></struts>),
    })
    runner.analyzer_failures.should be_empty
    runner.endpoints.map(&.url).should eq(["/ok"])
  end

  it "reports a shared broken main manifest once even when detection missed it" do
    variant = %(<manifest package="demo"><application/></manifest>)
    {"", "<manif", %(<?xml version="1.0"?>), %(<manifest package="a" package="b"/>)}.each do |main|
      runner = scan_xml_files({
        "src/debug/AndroidManifest.xml" => variant,
        "src/beta/AndroidManifest.xml"  => variant,
        "src/main/AndroidManifest.xml"  => main,
      })
      errors = runner.analyzer_failures
      errors.map(&.tech).should eq(["android"])
      base = runner.options["base"].as_a.first.as_s
      errors.first.message.should start_with("skipped 1 file: #{base}/src/main/AndroidManifest.xml;")
    end
  end

  it "does not infer filter-less IPC from a variant when main fails to parse" do
    variant = <<-XML
      <manifest xmlns:android="http://schemas.android.com/apk/res/android"
                xmlns:tools="http://schemas.android.com/tools" package="com.example">
        <application>
          <activity android:name=".Main" android:exported="true"/>
          <activity android:name=".Replacement" android:exported="true" tools:node="replace"/>
          <activity android:name=".Link" android:exported="true">
            <intent-filter><data android:scheme="debugscheme"/></intent-filter>
          </activity>
        </application>
      </manifest>
      XML
    files = {"src/debug/AndroidManifest.xml" => variant}
    standalone = scan_xml_files(files)
    standalone.analyzer_failures.should be_empty
    standalone.endpoints.map(&.url).should contain("intent://com.example/.Main")

    files["src/main/AndroidManifest.xml"] = %(<manifest package="a" package="b"/>)
    runner = scan_xml_files(files)
    runner.analyzer_failures.map(&.tech).should eq(["android"])
    runner.analyzer_failures.first.message.should contain("skipped 1 file:")
    runner.analyzer_failures.first.message.should contain("src/main/AndroidManifest.xml")
    runner.endpoints.map(&.url).sort!.should eq(["debugscheme://", "intent://com.example/.Replacement"])

    excluded = scan_xml_files(files, exclude_path: "src/main/AndroidManifest.xml")
    excluded.analyzer_failures.should be_empty
    excluded.endpoints.map(&.url).sort!.should eq(standalone.endpoints.map(&.url).sort!)
  end
end
