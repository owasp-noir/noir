require "../../../spec_helper"
require "../../../../src/detector/detectors/java/*"

describe "Detect Java Apache Camel" do
  options = create_test_options
  instance = Detector::Java::Camel.new options

  it "RouteBuilder import" do
    instance.detect("RestRoutes.java", "import org.apache.camel.builder.RouteBuilder;").should be_true
  end
  it "camel dependency in pom.xml" do
    instance.detect("pom.xml", "<dependency><groupId>org.apache.camel</groupId></dependency>").should be_true
  end
  it "camel dependency in build.gradle.kts" do
    instance.detect("build.gradle.kts", "implementation(\"org.apache.camel:camel-core:4.4.0\")").should be_true
  end
  it "XML DSL with the camel namespace" do
    instance.detect("routes.xml", "<routes xmlns=\"http://camel.apache.org/schema/spring\"><rest path=\"/x\"/></routes>").should be_true
  end
  it "YAML DSL rest definition" do
    instance.detect("routes.camel.yaml", "- rest:\n    path: /x\n").should be_true
  end
  it "YAML DSL after a leading comment" do
    instance.detect("routes.camel.yaml", "# camel-k: language=yaml\n- from:\n    uri: platform-http:/x\n").should be_true
  end
  it "unrelated Java file" do
    instance.detect("App.java", "import org.springframework.web.bind.annotation.RestController;").should be_false
  end
  it "unrelated XML file" do
    instance.detect("web.xml", "<web-app><servlet-mapping/></web-app>").should be_false
  end
  it "unrelated YAML mapping" do
    instance.detect("application.yml", "server:\n  port: 8080\nrest:\n  path: /x\n").should be_false
  end
  it "does not match generic YAML lists with scalar from/route keys" do
    instance.detect("redirects.yml", "- from: /old\n  to: /new\n").should be_false
    instance.detect("routes.yml", "- route: /api/v1\n  target: backend\n").should be_false
    instance.detect("gateway.yml", "- route:\n    path: /api\n    service: users\n").should be_false
  end
  it "matches uppercase Java and XML extensions" do
    instance.detect("RestRoutes.JAVA", "import org.apache.camel.builder.RouteBuilder;").should be_true
    instance.detect("ROUTES.XML", "<routes xmlns=\"http://camel.apache.org/schema/spring\"/>").should be_true
  end
end
