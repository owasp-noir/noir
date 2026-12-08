require "../../../spec_helper"
require "../../../../src/detector/detectors/java/*"
require "file_utils"

describe "Detect Java JAX-RS" do
  options = create_test_options

  it "a .java resource" do
    instance = Detector::Java::JaxRs.new options
    instance.detect("/nowhere/UserResource.java", "import jakarta.ws.rs.Path;").should be_true
  end

  it "a .kt resource (#2856)" do
    instance = Detector::Java::JaxRs.new options
    instance.detect("/nowhere/UserResource.kt", "import jakarta.ws.rs.GET").should be_true
  end

  it "not a build manifest" do
    instance = Detector::Java::JaxRs.new options
    instance.detect("pom.xml", "<artifactId>jakarta.ws.rs-api</artifactId>").should be_false
  end

  # #3319: `io.dropwizard.metrics` is the Metrics library, not Dropwizard.
  it "a resource that uses Dropwizard Metrics" do
    instance = Detector::Java::JaxRs.new options
    instance.detect("/nowhere/R.java", "import jakarta.ws.rs.GET;\nimport io.dropwizard.metrics5.Timer;").should be_true
    instance.detect("/nowhere/S.java", "import jakarta.ws.rs.GET;\nimport io.dropwizard.core.Application;").should be_false
  end

  it "not a file that names a derivative framework" do
    instance = Detector::Java::JaxRs.new options
    instance.detect("/nowhere/R.kt", "import jakarta.ws.rs.GET\nimport io.quarkus.runtime.Startup").should be_false
  end

  it "not a Kotlin module whose sibling source pulls in Quarkus" do
    root = File.tempname("noir_jaxrs_kotlin_derivative")
    source_dir = File.join(root, "src/main/kotlin/org/acme")
    Dir.mkdir_p(source_dir)
    File.write(File.join(source_dir, "Routes.kt"), "import io.quarkus.vertx.web.Route\n")
    resource = File.join(source_dir, "GreetingResource.kt")
    File.write(resource, "import jakarta.ws.rs.GET\n")

    begin
      instance = Detector::Java::JaxRs.new options
      instance.detect(resource, File.read(resource)).should be_false
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "does not match a JAX-RS client-only file" do
    instance = Detector::Java::JaxRs.new options
    client_src = <<-JAVA
      import jakarta.ws.rs.client.Client;
      import jakarta.ws.rs.client.ClientBuilder;
      import jakarta.ws.rs.core.MediaType;
      public class ApiClient {}
      JAVA
    instance.detect("/nowhere/ApiClient.java", client_src).should be_false
  end

  it "matches a resource that uses both JAX-RS server annotations and client" do
    instance = Detector::Java::JaxRs.new options
    hybrid_src = <<-JAVA
      import jakarta.ws.rs.GET;
      import jakarta.ws.rs.Path;
      import jakarta.ws.rs.client.Client;
      @Path("/proxy")
      public class ProxyResource {}
      JAVA
    instance.detect("/nowhere/ProxyResource.java", hybrid_src).should be_true
  end

  it "keeps a Jersey module independent of the Maven aggregator's managed dependencies" do
    root = File.tempname("noir_jaxrs_multimodule")
    sub_src = File.join(root, "api/src/main/java/org/acme")
    Dir.mkdir_p(sub_src)
    File.write(File.join(root, "pom.xml"), <<-XML)
      <project>
        <packaging>pom</packaging>
        <modules><module>api</module></modules>
        <dependencyManagement><dependencies>
          <dependency><groupId>io.quarkus</groupId><artifactId>quarkus-bom</artifactId></dependency>
        </dependencies></dependencyManagement>
      </project>
      XML
    File.write(File.join(root, "api/pom.xml"), <<-XML)
      <project><dependencies>
        <dependency><groupId>org.glassfish.jersey.core</groupId><artifactId>jersey-server</artifactId></dependency>
      </dependencies></project>
      XML
    resource = File.join(sub_src, "GreetingResource.java")
    File.write(resource, "import jakarta.ws.rs.Path;\n")

    begin
      opts = create_test_options
      opts["base"] = YAML::Any.new([YAML::Any.new(root)])
      instance = Detector::Java::JaxRs.new opts
      instance.detect(resource, File.read(resource)).should be_true
    ensure
      FileUtils.rm_rf(root)
    end
  end
end
